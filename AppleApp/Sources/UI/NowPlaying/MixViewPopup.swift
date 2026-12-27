import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The Automix mix view: both tracks' waveforms, lows in blue, mids orange and
/// highs cream, laid over each other where the blend overlaps them, with the
/// faders the blend rides drawn in yellow and the playhead moving through it.
/// Upstream `MixViewPopup.kt` — a popup card over a dimmed player, opened from
/// the "Mixing" label or the player's menu.
private enum MixViewMetrics {
    static let popupCorner = 24.0
    static let scrimOpacity = 0.6
    static let popupMaxWidth = 480.0
    static let popupColor = Color(red: 0x0D / 255, green: 0x0D / 255, blue: 0x0D / 255)
    static let decksHeight = 288.0
    static let deckHeight = 110.0
    static let deckTop = 16.0
    static let deckBottomInset = 34.0
    static let lowColor = Color(red: 0x2E / 255, green: 0x45 / 255, blue: 0xE6 / 255)
    static let midColor = Color(red: 0xE0 / 255, green: 0x8B / 255, blue: 0x35 / 255)
    static let highColor = Color(red: 0xF1 / 255, green: 0xDD / 255, blue: 0xC4 / 255)
    static let frameColor = Color(red: 0x3A / 255, green: 0x9B / 255, blue: 0xDC / 255)
    static let faderColor = Color(red: 0xF2 / 255, green: 0xC2 / 255, blue: 0x30 / 255)
    static let panelColor = Color(red: 0x1E / 255, green: 0x1E / 255, blue: 0x1E / 255)
    static let chipColor = Color(red: 0x2A / 255, green: 0x2A / 255, blue: 0x2A / 255)
    static let secondaryText = Color.white.opacity(0.55)
    /// Where the blend sits across the deck's width. Matches the controller's
    /// MIX_VIEW_CONTEXT: the waveforms cover the overlap plus 0.24 of it either side.
    static let contextFraction = 0.24
    static let boxStart = contextFraction / (1 + 2 * contextFraction)
    static let boxEnd = 1 - boxStart
    /// Opacity of audio either side of the blend that is not sounding: the
    /// incoming lead-in, the outgoing tail.
    static let silentAlpha = 0.32
    static let skeletonBase = Color.white.opacity(0.08)
    static let skeletonHighlight = Color.white.opacity(0.18)
    static let skeletonSweepSeconds = 1.4
    static let waveColorFadeSeconds = 0.9
    /// How long the popup waits on a first plan before saying there is nothing to show.
    static let previewWaitMilliseconds = 2500
    /// Below this saturation a colour reads as grey.
    static let greySaturation = 0.14
    /// The least hue gap, in degrees, that keeps the mids apart from the lows.
    static let minHueGap = 35.0
}

/// One deck's waveform layers, lows outermost. Crossfaded channel by channel
/// (see `lerp`) so the reference palette dissolves into a cover's own colours
/// over 900 ms.
private struct WaveColors: Equatable {
    var low: Color
    var mid: Color
    var high: Color

    static let `default` = WaveColors(low: MixViewMetrics.lowColor, mid: MixViewMetrics.midColor, high: MixViewMetrics.highColor)
    /// A black-and-white sleeve gets greys rather than tinted layers.
    static let greys = WaveColors(
        low: Color(red: 0x7D / 255, green: 0x7D / 255, blue: 0x86 / 255),
        mid: Color(red: 0xB9 / 255, green: 0xB9 / 255, blue: 0xC2 / 255),
        high: Color(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF5 / 255)
    )
}

/// [a] blended toward [b] by [t] 0...1, channel by channel — the same
/// crossfade upstream's animateColorAsState runs.
private func lerp(_ a: Color, _ b: Color, _ t: Double) -> Color {
    var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
    var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
    #if os(macOS)
    NSColor(a).usingColorSpace(.deviceRGB)?.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
    NSColor(b).usingColorSpace(.deviceRGB)?.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
    #else
    UIColor(a).getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
    UIColor(b).getRed(&br, green: &bg, blue: &bb, alpha: &ba)
    #endif
    let f = CGFloat(t)
    return Color(
        red: Double(ar + (br - ar) * f),
        green: Double(ag + (bg - ag) * f),
        blue: Double(ab + (bb - ab) * f),
        opacity: Double(aa + (ba - aa) * f)
    )
}

private func lerp(_ a: WaveColors, _ b: WaveColors, _ t: Double) -> WaveColors {
    WaveColors(low: lerp(a.low, b.low, t), mid: lerp(a.mid, b.mid, t), high: lerp(a.high, b.high, t))
}

/// Cover colours already worked out, by artwork URL. Two covers a blend; a
/// handful a session, so reopening the popup on the same blend is instant.
@MainActor
private enum WaveColorCache {
    private static var colors: [String: WaveColors] = [:]

    static func get(_ url: String?) -> WaveColors? {
        guard let url else { return nil }
        return colors[url]
    }

    static func put(_ waveColors: WaveColors, for url: String) {
        colors[url] = waveColors
    }
}

// MARK: - The overlay

/// Mounts the mix view over the player from one overlay line in
/// `NowPlayingView`. Upstream `MixViewOverlay`: shows the blend in flight if
/// there is one, otherwise the next transition as planned, with a skeleton
/// until the first plan lands and a said message after 2.5 s with nothing
/// planned. Stays up past the end of a blend, on its last frame, until
/// dismissed — a blend can be over in a few seconds, and the popup closing on
/// its own under a reader is worse.
struct MixViewOverlay: View {
    @Binding var isPresented: Bool

    @Environment(PlaybackController.self) private var controller
    @Environment(ToastCenter.self) private var toast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var focused: Bool

    /// The view on screen, held through the close animation; a live blend's
    /// last frame stays until dismissed rather than jumping to the plan for
    /// the pair after it.
    @State private var held: MixTransitionView?
    @State private var heldLive = false
    @State private var shown = false
    @State private var scrimAlpha = 0.0
    @State private var cardOpacity = 0.0
    @State private var cardScale = 0.92
    @State private var cardHeight = 460.0
    /// The engine's last reading of the running blend, extrapolated per frame.
    @State private var lastBeat: MixBeat?

    private var live: Bool { shown && heldLive && controller.smartMixInProgress }
    private var shownView: MixTransitionView { held ?? Self.placeholder }

    var body: some View {
        ZStack {
            if shown || scrimAlpha > 0 {
                Color.black
                    .opacity(MixViewMetrics.scrimOpacity * scrimAlpha)
                    .ignoresSafeArea()
                    .onTapGesture { isPresented = false }
                    .accessibilityHidden(true)
            }
            if shown {
                GeometryReader { geo in
                    // Scale the card down rather than let it run off a short
                    // landscape window; it is laid out at its natural size and
                    // scaled around its centre.
                    let scale = min(1, (geo.size.height - 24) / max(cardHeight, 1))
                    card
                        .scaleEffect(scale)
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                .opacity(cardOpacity)
                .scaleEffect(cardScale)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(isPresented)
        .focusable(isPresented)
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.escape) {
            guard isPresented else { return .ignored }
            isPresented = false
            return .handled
        }
        .accessibilityAction(.escape) { isPresented = false }
        .onChange(of: isPresented, initial: true) { _, open in
            if open { openPopup() } else { closePopup() }
        }
        .onDisappear { controller.setMixViewWanted(false) }
        .onChange(of: controller.mixView) { _, _ in adopt() }
        // A planned pair on screen becomes the running one without changing.
        .onChange(of: controller.smartMixInProgress) { _, _ in adopt() }
        .onPreferenceChange(CardHeightKey.self) { cardHeight = $0 }
        // Nothing to show after all: no next track, a party, a video —
        // anything that plans no transition. Said, rather than a skeleton
        // left up forever.
        .task(id: WaitKey(open: isPresented, empty: held == nil)) {
            guard isPresented, held == nil else { return }
            do {
                try await Task.sleep(for: .milliseconds(MixViewMetrics.previewWaitMilliseconds))
            } catch {
                return
            }
            guard isPresented, held == nil else { return }
            toast.show(String(localized: "No Automix transition coming up"), kind: .info)
            isPresented = false
        }
        // The engine's reading of the running blend, polled at most ~8 times
        // a second and extrapolated from its own timestamp between polls.
        .task(id: live) {
            guard live else { return }
            while live && !Task.isCancelled {
                lastBeat = controller.mixBeat()
                do {
                    try await Task.sleep(for: .milliseconds(125))
                } catch {
                    return
                }
            }
        }
    }

    private var card: some View {
        MixViewContent(view: shownView, live: live, progress: progress(at:))
            .padding(.vertical, 14)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: CardHeightKey.self, value: proxy.size.height)
                }
            }
            .background {
                // Near-black over blur; under Reduce Transparency an opaque
                // fill that keeps the same contrast.
                if reduceTransparency {
                    MixViewMetrics.popupColor
                } else {
                    ZStack {
                        Rectangle().fill(.ultraThinMaterial)
                        MixViewMetrics.popupColor.opacity(0.94)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: MixViewMetrics.popupCorner, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: MixViewMetrics.popupCorner, style: .continuous))
            // Taps on the card are the card's, not the scrim's.
            .onTapGesture {}
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .padding(.horizontal, 26)
            .frame(maxWidth: MixViewMetrics.popupMaxWidth)
    }

    /// The blend's progress 0...1 at `date`: the engine's reading
    /// extrapolated per frame; until the engine publishes one, the transport
    /// read through the outgoing track's window.
    private func progress(at date: Date) -> Double {
        if let lastBeat, lastBeat.fadeSeconds > 0 {
            let since = lastBeat.playing ? date.timeIntervalSince(lastBeat.readAt) : 0
            return min(max(lastBeat.progress + since / lastBeat.fadeSeconds, 0), 1)
        }
        if controller.current?.id == shownView.outgoing.entryId, shownView.outEnd > shownView.outStart {
            return min(max((controller.livePosition(at: date) - shownView.outStart) / (shownView.outEnd - shownView.outStart), 0), 1)
        }
        return 0
    }

    /// Takes the controller's view: the blend in flight outranks whatever was
    /// on screen, and a finished one outranks the plan after it.
    private func adopt() {
        guard isPresented, let new = controller.mixView else { return }
        if controller.smartMixInProgress, new.incoming.entryId == controller.current?.id {
            held = new
            heldLive = true
        } else if !heldLive {
            held = new
        }
    }

    private func openPopup() {
        controller.setMixViewWanted(true)
        adopt()
        shown = true
        scrimAlpha = 0
        cardOpacity = 0
        cardScale = reduceMotion ? 1 : 0.92
        focused = true
        // Let the first frame commit at the entry state before animating in.
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.2)) { scrimAlpha = 1 }
            withAnimation(.easeOut(duration: 0.18)) { cardOpacity = 1 }
            if !reduceMotion {
                withAnimation(.easeOut(duration: 0.22)) { cardScale = 1 }
            }
        }
    }

    private func closePopup() {
        controller.setMixViewWanted(false)
        focused = false
        withAnimation(.easeIn(duration: 0.2)) { scrimAlpha = 0 }
        withAnimation(.easeIn(duration: 0.15)) { cardOpacity = 0 }
        if !reduceMotion {
            withAnimation(.easeIn(duration: 0.15)) { cardScale = 0.95 }
        }
        // Kept through the close animation, then let go.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(240))
            guard !isPresented else { return }
            shown = false
            held = nil
            heldLive = false
            lastBeat = nil
        }
    }

    /// What the popup draws before its first plan lands: two decks of nothing
    /// yet, both still being worked out.
    private static let placeholder: MixTransitionView = {
        let deck = MixDeck(
            entryId: "", title: "", artist: "", artworkUrl: nil, bpm: 0,
            camelotKey: nil, durationSeconds: 0, waveStart: 0, waveEnd: 0,
            low: [], mid: [], high: [], wave: .loading
        )
        return MixTransitionView(
            id: "", outgoing: deck, incoming: deck,
            outStart: 0, outEnd: 1, inStart: 0, inEnd: 1,
            beats: 0, beatMarks: [], fadeOut: [], fadeIn: [], bassSwapAt: nil
        )
    }()
}

private struct WaitKey: Hashable {
    var open: Bool
    var empty: Bool
}

private struct CardHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 460
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Content

/// The popup's body: the outgoing track, both decks, the incoming track.
private struct MixViewContent: View {
    let view: MixTransitionView
    let live: Bool
    let progress: (Date) -> Double

    var body: some View {
        VStack(spacing: 0) {
            DeckHeader(deck: view.outgoing)
                .padding(.horizontal, 14)
            Spacer().frame(height: 12)
            MixDecks(view: view, live: live, progress: progress)
            Spacer().frame(height: 12)
            DeckHeader(deck: view.incoming)
                .padding(.horizontal, 14)
        }
    }
}

// MARK: - Deck header

private struct DeckHeader: View {
    let deck: MixDeck

    /// Only the placeholder has no title: a real track always knows its own name.
    private var unknown: Bool { deck.title.isEmpty && deck.wave == .loading }

    var body: some View {
        HStack(spacing: 12) {
            if unknown {
                MixSkeletonBlock(active: true, cornerRadius: 6)
                    .frame(width: 46, height: 46)
            } else {
                ArtworkView(url: deck.artworkUrl, data: nil, side: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 3) {
                if unknown {
                    MixSkeletonBlock(active: true)
                        .frame(height: 15)
                        .frame(maxWidth: 190)
                    MixSkeletonBlock(active: true)
                        .frame(height: 12)
                        .frame(maxWidth: 120)
                } else {
                    Text(deck.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(deck.artist)
                        .font(.system(size: 13))
                        .foregroundStyle(MixViewMetrics.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            // Still being analysed: the tempo and key it will have, as
            // skeletons, beside whatever duration is already known.
            if deck.wave == .loading {
                VStack(alignment: .trailing, spacing: 6) {
                    MixSkeletonBlock(active: true)
                        .frame(width: 48, height: 13)
                    HStack(spacing: 8) {
                        MixSkeletonBlock(active: true)
                            .frame(width: 24, height: 15)
                        if deck.durationSeconds > 0 {
                            Text(Self.formatDuration(deck.durationSeconds))
                                .font(.system(size: 13))
                                .foregroundStyle(MixViewMetrics.secondaryText)
                        }
                    }
                }
            } else {
                DeckNumbers(deck: deck)
            }
        }
        .frame(height: 46)
    }

    static func formatDuration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// A measured deck's tempo, key and length, right-aligned beside its title.
private struct DeckNumbers: View {
    let deck: MixDeck

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            if deck.bpm > 0 {
                Text(String(localized: "\(Int(deck.bpm.rounded())) BPM"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
            }
            HStack(spacing: 8) {
                if let code = deck.camelotKey, let color = Self.camelotColor(for: code) {
                    Text(code)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(red: 0x15 / 255, green: 0x15 / 255, blue: 0x15 / 255))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(color, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                Text(DeckHeader.formatDuration(deck.durationSeconds))
                    .font(.system(size: 13))
                    .foregroundStyle(MixViewMetrics.secondaryText)
            }
        }
    }

    /// The wheel's hue for each number, 1 through 12; A-ring keys (minor) are
    /// paler than B-ring keys (major), the way DJ software colours its wheel.
    private static let camelotHues = [165.0, 135, 100, 55, 30, 10, 345, 310, 280, 245, 215, 190]

    static func camelotColor(for code: String) -> Color? {
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        guard let ring = trimmed.last, ring == "A" || ring == "B" else { return nil }
        guard let number = Int(trimmed.dropLast()), (1...12).contains(number) else { return nil }
        let minor = ring == "A"
        return Color(
            hue: camelotHues[number - 1] / 360,
            saturation: minor ? 0.32 : 0.62,
            brightness: minor ? 0.93 : 0.9
        )
    }
}

// MARK: - Decks

/// The two waveform decks, the transition frame across them, and the blend's
/// length under them.
private struct MixDecks: View {
    let view: MixTransitionView
    let live: Bool
    let progress: (Date) -> Double

    // Each deck's colours crossfade from what is on screen to the cover's own
    // over 900 ms: `from`/`to` with `t` animated 0...1, since Color has no
    // Animatable conformance to lean on.
    @State private var outFrom: WaveColors
    @State private var outTo: WaveColors
    @State private var outT = 1.0
    @State private var inFrom: WaveColors
    @State private var inTo: WaveColors
    @State private var inT = 1.0

    init(view: MixTransitionView, live: Bool, progress: @escaping (Date) -> Double) {
        self.view = view
        self.live = live
        self.progress = progress
        // The reference palette holds until the cover's own colours are
        // actually known; a cached cover starts in its own colours at once.
        let out = WaveColorCache.get(view.outgoing.artworkUrl) ?? .default
        let inn = WaveColorCache.get(view.incoming.artworkUrl) ?? .default
        _outFrom = State(initialValue: out)
        _outTo = State(initialValue: out)
        _inFrom = State(initialValue: inn)
        _inTo = State(initialValue: inn)
    }

    private var outColors: WaveColors { lerp(outFrom, outTo, outT) }
    private var inColors: WaveColors { lerp(inFrom, inTo, inT) }

    private var pending: Bool { view.outgoing.wave == .loading || view.incoming.wave == .loading }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let boxStart = width * MixViewMetrics.boxStart
            let boxWidth = width * (MixViewMetrics.boxEnd - MixViewMetrics.boxStart)
            ZStack(alignment: .bottom) {
                // The grey well behind the overlap, from above the top deck to
                // under the chip.
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(MixViewMetrics.panelColor.opacity(0.85))
                    .frame(width: boxWidth, height: MixViewMetrics.decksHeight - 20)
                    .position(x: boxStart + boxWidth / 2, y: (MixViewMetrics.decksHeight - 20) / 2)
                // One canvas per deck; each redraws only when its data or
                // colours change (or its skeleton sweeps), never per frame —
                // only the playhead moves per frame.
                DeckCanvas(view: view, outgoing: true, from: outFrom, to: outTo, t: outT)
                DeckCanvas(view: view, outgoing: false, from: inFrom, to: inTo, t: inT)
                if live {
                    MixPlayhead(progress: progress)
                }
                chip
            }
            .frame(width: width, height: MixViewMetrics.decksHeight)
            // One short summary for VoiceOver, not one element per bar.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary)
        }
        .frame(height: MixViewMetrics.decksHeight)
        .task(id: view.outgoing.artworkUrl) {
            await loadColors(for: view.outgoing.artworkUrl, outgoing: true)
        }
        .task(id: view.incoming.artworkUrl) {
            await loadColors(for: view.incoming.artworkUrl, outgoing: false)
        }
    }

    private var chip: some View {
        Group {
            if pending {
                // The blend's length is the planner's guess until both tracks
                // are measured.
                MixSkeletonBlock(active: true)
                    .frame(width: 44, height: 13)
            } else {
                Text(Self.chipText(for: view))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(MixViewMetrics.chipColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .accessibilityHidden(true)
    }

    /// "N bars" / "1 bar" / "N s", as upstream's mix view chip.
    static func chipText(for view: MixTransitionView) -> String {
        let bars = max(Int((Double(view.beats) / 4).rounded()), 1)
        if view.beats <= 0 {
            return String(localized: "\(Int((view.outEnd - view.outStart).rounded())) s")
        }
        if bars == 1 {
            return String(localized: "1 bar")
        }
        return String(localized: "\(bars) bars")
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if !view.outgoing.title.isEmpty { parts.append(view.outgoing.title) }
        if !view.incoming.title.isEmpty { parts.append(view.incoming.title) }
        if !pending { parts.append(Self.chipText(for: view)) }
        let detail = parts.isEmpty ? String(localized: "loading") : parts.joined(separator: ", ")
        return String(localized: "Mix view") + ": " + detail
    }

    /// A deck's waveform colours taken from its cover, crossfading in over
    /// 900 ms; the reference palette holds until they are known, and a sleeve
    /// with no real colour in it gets greys.
    private func loadColors(for url: String?, outgoing: Bool) async {
        guard let url else { return }
        if let cached = WaveColorCache.get(url) {
            // Instant, as upstream's remember does on a warm cache.
            if outgoing {
                outFrom = cached; outTo = cached; outT = 1
            } else {
                inFrom = cached; inTo = cached; inT = 1
            }
            return
        }
        guard let mesh = await ArtworkPalette.mesh(data: nil, url: url, seed: 0) else { return }
        let colors = waveColorsOf(mesh.blobs)
        WaveColorCache.put(colors, for: url)
        if outgoing {
            outFrom = outColors; outTo = colors; outT = 0
        } else {
            inFrom = inColors; inTo = colors; inT = 0
        }
        // Let the from-state render before the fade starts.
        try? await Task.sleep(for: .milliseconds(50))
        withAnimation(.easeInOut(duration: MixViewMetrics.waveColorFadeSeconds)) {
            if outgoing { outT = 1 } else { inT = 1 }
        }
    }
}

/// The playhead, through both decks at once: they are the same moment. Gone
/// once the blend is over rather than parked at its end — composed only while
/// live, so its timeline never ticks otherwise.
private struct MixPlayhead: View {
    let progress: (Date) -> Double

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            Canvas { context, size in
                let p = min(max(progress(timeline.date), 0), 1)
                let x = size.width * (MixViewMetrics.boxStart + (MixViewMetrics.boxEnd - MixViewMetrics.boxStart) * p)
                var line = Path()
                line.move(to: CGPoint(x: x, y: MixViewMetrics.deckTop - 6))
                line.addLine(to: CGPoint(x: x, y: size.height - MixViewMetrics.deckBottomInset + 6))
                context.stroke(line, with: .color(.white.opacity(0.9)), lineWidth: 1.5)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// One deck: the waveform across the whole width, its frame over the blend,
/// the beat grid inside the frame and the fader line along it. Redraws only
/// when its data, colours or size change — or while its skeleton sweeps.
private struct DeckCanvas: View, Animatable {
    let view: MixTransitionView
    let outgoing: Bool
    let from: WaveColors
    let to: WaveColors
    /// How far the colours have faded over. Animatable, or the canvas would
    /// only ever be drawn with the end value.
    var t: Double

    var animatableData: Double {
        get { t }
        set { t = newValue }
    }

    private var deck: MixDeck { outgoing ? view.outgoing : view.incoming }
    private var loading: Bool { deck.wave == .loading }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !loading)) { timeline in
            Canvas { context, size in
                drawDeck(&context, size: size, sweep: loading ? Self.sweepPhase(at: timeline.date) : 0)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func sweepPhase(at date: Date) -> Double {
        (date.timeIntervalSinceReferenceDate / MixViewMetrics.skeletonSweepSeconds)
            .truncatingRemainder(dividingBy: 1)
    }

    private func drawDeck(_ context: inout GraphicsContext, size: CGSize, sweep: Double) {
        let colors = lerp(from, to, t)
        let boxLeft = size.width * MixViewMetrics.boxStart
        let boxRight = size.width * MixViewMetrics.boxEnd
        let boxWidth = boxRight - boxLeft
        let top = outgoing ? MixViewMetrics.deckTop : size.height - MixViewMetrics.deckBottomInset - MixViewMetrics.deckHeight
        let height = MixViewMetrics.deckHeight
        let centre = top + height / 2
        let floor = top + height
        let half = height / 2 * 0.86
        let fader = outgoing ? view.fadeOut : view.fadeIn

        // The beat grid, under everything, inside the frame; every fourth
        // line stronger.
        var grid = context
        grid.clip(to: Path(CGRect(x: boxLeft, y: top, width: boxWidth, height: height)))
        for (index, mark) in view.beatMarks.enumerated() {
            let x = boxLeft + boxWidth * mark
            var line = Path()
            line.move(to: CGPoint(x: x, y: top))
            line.addLine(to: CGPoint(x: x, y: floor))
            grid.stroke(line, with: .color(.white.opacity(index % 4 == 0 ? 0.14 : 0.06)), lineWidth: 1)
        }

        // The span of this track the popup shows: the blend plus its context
        // either side.
        let bins = deck.low.count
        let blendStart = outgoing ? view.outStart : view.inStart
        let blendEnd = outgoing ? view.outEnd : view.inEnd
        let contextSeconds = (blendEnd - blendStart) * MixViewMetrics.contextFraction
        let shownStart = blendStart - contextSeconds
        let pxPerSecond = size.width / ((blendEnd - blendStart) + 2 * contextSeconds)
        if bins > 0 && deck.waveEnd > deck.waveStart && deck.wave == .ready {
            let secondsPerBin = (deck.waveEnd - deck.waveStart) / Double(bins)
            let column = secondsPerBin * pxPerSecond
            let swap = view.bassSwapAt ?? -1
            for bin in 0..<bins {
                let x = (deck.waveStart + Double(bin) * secondsPerBin - shownStart) * pxPerSecond
                if x + column < 0 || x > size.width { continue }
                let mid = x + column / 2
                let inBlend = mid >= boxLeft && mid <= boxRight
                let blend = min(max((mid - boxLeft) / boxWidth, 0), 1)
                let silent = outgoing ? mid > boxRight : mid < boxLeft
                let alpha = silent ? MixViewMetrics.silentAlpha : inBlend ? 0.55 + 0.45 * sample(fader, at: blend) : 1.0
                // The low end belongs to one deck at a time across a bass swap.
                let lowsOn = swap < 0 || !inBlend ? true : outgoing ? blend < swap : blend >= swap
                let w = column + 0.6
                if lowsOn {
                    bar(&context, x: x, width: w, centre: centre, extent: CGFloat(deck.low[bin]) * half, color: colors.low.opacity(alpha))
                }
                bar(&context, x: x, width: w, centre: centre, extent: CGFloat(deck.mid[bin]) * half, color: colors.mid.opacity(alpha))
                bar(&context, x: x, width: w, centre: centre, extent: CGFloat(deck.high[bin]) * half, color: colors.high.opacity(alpha))
            }
        } else if loading {
            // Still being analysed or decoded: a skeleton of a waveform where
            // this one will be.
            drawWaveSkeleton(&context, size: size, centre: centre, half: half, sweep: sweep)
        } else {
            // Nothing coming — the decode failed: a flat line where the
            // waveform would be.
            var line = Path()
            line.move(to: CGPoint(x: 0, y: centre))
            line.addLine(to: CGPoint(x: size.width, y: centre))
            context.stroke(line, with: .color(colors.mid.opacity(0.35)), lineWidth: 1)
        }

        // The frame: top edge, and the side where this track starts or ends.
        // The outgoing frame is open on the left — the track was already
        // playing — and the incoming one on the right, where it plays on.
        var frame = Path()
        if outgoing {
            frame.move(to: CGPoint(x: boxLeft, y: top))
            frame.addLine(to: CGPoint(x: boxRight, y: top))
            frame.addLine(to: CGPoint(x: boxRight, y: floor))
        } else {
            frame.move(to: CGPoint(x: boxLeft, y: floor))
            frame.addLine(to: CGPoint(x: boxLeft, y: top))
            frame.addLine(to: CGPoint(x: boxRight, y: top))
        }
        context.stroke(frame, with: .color(MixViewMetrics.frameColor), style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))

        // The fader, along the frame's edge between full (the centre line)
        // and silent (its floor).
        if !fader.isEmpty {
            var line = Path()
            for (index, level) in fader.enumerated() {
                let x = boxLeft + boxWidth * CGFloat(index) / CGFloat(max(fader.count - 1, 1))
                let y = floor - (floor - centre) * CGFloat(level)
                if index == 0 {
                    line.move(to: CGPoint(x: x, y: y))
                } else {
                    line.addLine(to: CGPoint(x: x, y: y))
                }
            }
            context.stroke(line, with: .color(MixViewMetrics.faderColor), style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
        }
    }

    /// One mirrored column of a waveform layer.
    private func bar(_ context: inout GraphicsContext, x: Double, width: Double, centre: Double, extent: Double, color: Color) {
        guard extent > 0.3 else { return }
        context.fill(
            Path(CGRect(x: x, y: centre - extent, width: width, height: extent * 2)),
            with: .color(color)
        )
    }

    /// Grey mirrored columns across the deck, of a made-up but steady shape,
    /// with the skeletons' highlight sweeping through them — reads as "a
    /// waveform is coming" where a flat line read as silence.
    private func drawWaveSkeleton(_ context: inout GraphicsContext, size: CGSize, centre: Double, half: Double, sweep: Double) {
        let column = 2.0
        let step = 4.0
        var index = 0
        var x = 0.0
        while x < size.width {
            let shape = 0.22 + 0.5 * abs(sin(Double(index) * 0.37) * cos(Double(index) * 0.113))
            let extent = half * shape
            context.fill(
                Path(roundedRect: CGRect(x: x, y: centre - extent, width: column, height: extent * 2), cornerRadius: column / 2),
                with: Self.skeletonShading(size: size, sweep: sweep)
            )
            x += step
            index += 1
        }
    }

    /// The highlight band across the deck at `sweep`: from fully off one edge
    /// to fully off the other.
    private static func skeletonShading(size: CGSize, sweep: Double) -> GraphicsContext.Shading {
        let band = size.width * 0.5
        let startX = -band + sweep * (size.width + band * 2)
        return .linearGradient(
            Gradient(colors: [MixViewMetrics.skeletonBase, MixViewMetrics.skeletonHighlight, MixViewMetrics.skeletonBase]),
            startPoint: CGPoint(x: startX, y: 0),
            endPoint: CGPoint(x: startX + band, y: 0)
        )
    }
}

/// `[curve]` read at `at` 0...1, linearly between its samples.
private func sample(_ curve: [Float], at: Double) -> Double {
    guard !curve.isEmpty else { return 1 }
    let position = at * Double(curve.count - 1)
    let index = min(max(Int(position), 0), curve.count - 1)
    let next = min(index + 1, curve.count - 1)
    return Double(curve[index]) + (Double(curve[next]) - Double(curve[index])) * (position - Double(index))
}

// MARK: - Skeletons

/// A placeholder block with the skeletons' highlight sweeping across it. The
/// sweep is read in a `TimelineView` that is paused unless the block is
/// actually waiting on something, so nothing ticks when nothing loads.
private struct MixSkeletonBlock: View {
    let active: Bool
    var cornerRadius: CGFloat = 4

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !active)) { timeline in
            Canvas { context, size in
                let sweep = (timeline.date.timeIntervalSinceReferenceDate / MixViewMetrics.skeletonSweepSeconds)
                    .truncatingRemainder(dividingBy: 1)
                let band = size.width * 0.5
                let startX = -band + sweep * (size.width + band * 2)
                context.fill(
                    Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: cornerRadius),
                    with: .linearGradient(
                        Gradient(colors: [MixViewMetrics.skeletonBase, MixViewMetrics.skeletonHighlight, MixViewMetrics.skeletonBase]),
                        startPoint: CGPoint(x: startX, y: 0),
                        endPoint: CGPoint(x: startX + band, y: 0)
                    )
                )
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Wave colours from the cover

/// A deck's waveform colours taken from its cover: the most vivid colour on
/// the outside (the lows), the colour furthest from it in hue in the middle,
/// and a pale tint of the first at the core. Each is lifted so it reads on
/// the dark card whatever the sleeve; a black-and-white sleeve gets greys.
private func waveColorsOf(_ colors: [Color]) -> WaveColors {
    let hsv = colors.map { hsvOf($0) }
    guard !hsv.isEmpty else { return .default }
    var vividIndex = 0
    for index in hsv.indices where score(hsv[index]) > score(hsv[vividIndex]) {
        vividIndex = index
    }
    let vivid = hsv[vividIndex]
    // A sleeve with no real colour in it: draw it in greys rather than tint them.
    if vivid.s < MixViewMetrics.greySaturation {
        return .greys
    }
    var contrastHue: Double?
    var bestScore = 0.0
    for index in hsv.indices where index != vividIndex && hsv[index].s >= MixViewMetrics.greySaturation {
        let distance = hueDistance(hsv[index].h, vivid.h)
        let candidate = distance * hsv[index].s
        if distance >= MixViewMetrics.minHueGap && candidate > bestScore {
            bestScore = candidate
            contrastHue = hsv[index].h
        }
    }
    // Nothing far enough round the wheel: a neighbour of the main hue, so the
    // layers still part.
    let contrast = contrastHue ?? (vivid.h + 40).truncatingRemainder(dividingBy: 360)
    return WaveColors(
        low: Color(hue: vivid.h / 360, saturation: min(max(vivid.s, 0.55), 0.9), brightness: 0.88),
        mid: Color(hue: contrast / 360, saturation: 0.62, brightness: 0.95),
        high: Color(hue: vivid.h / 360, saturation: 0.16, brightness: 1.0)
    )
}

private func score(_ hsv: (h: Double, s: Double, v: Double)) -> Double {
    hsv.s * (0.4 + hsv.v)
}

private func hueDistance(_ a: Double, _ b: Double) -> Double {
    let d = abs(a - b).truncatingRemainder(dividingBy: 360)
    return d > 180 ? 360 - d : d
}

/// [color] as hue (degrees), saturation and value.
private func hsvOf(_ color: Color) -> (h: Double, s: Double, v: Double) {
    var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
    #if os(macOS)
    NSColor(color).usingColorSpace(.deviceRGB)?.getHue(&h, saturation: &s, brightness: &v, alpha: &a)
    #else
    UIColor(color).getHue(&h, saturation: &s, brightness: &v, alpha: &a)
    #endif
    return (Double(h) * 360, Double(s), Double(v))
}
