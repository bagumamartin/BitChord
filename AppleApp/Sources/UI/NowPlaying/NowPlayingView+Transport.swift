import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
import AVKit
import CoreImage
import CoreImage.CIFilterBuiltins
#if os(iOS)
import UIKit
import AVFAudio
#else
import AppKit
#endif

// Position, volume and transport controls, the More menu, and nerd stats.
extension NowPlayingView {
    var positionControls: some View { positionControls(showsStatus: true) }

    /// The scrubber with its timestamps. `showsStatus` puts the playback-source
    /// caption ("YouTube · Opus") in the timestamp row, centred between the two
    /// times, instead of on a line of its own above the deck.
    func positionControls(showsStatus: Bool) -> some View {
        // One beat clock for the bar and the "Mixing" label, so they breathe
        // on the same beat.
        MixPulseScope { pulse in
            positionControlsContent(showsStatus: showsStatus, pulse: pulse)
        }
    }

    private func positionControlsContent(showsStatus: Bool, pulse: MixPulse) -> some View {
        VStack(spacing: 6) {
            if isLiveBroadcast {
                Capsule().fill(.white.opacity(0.26)).frame(height: 2)
                    .accessibilityHidden(true)
            } else {
                ThinSlider(
                    // Whole seconds are about a point of the bar.
                    value: controller.positionSecond,
                    maximum: controller.duration,
                    // A scrub always shows the finger: no blend look, and the
                    // transition window hidden while scrubbing.
                    mixing: controller.smartMixInProgress && !lyricsScrubbing,
                    transitionWindow: lyricsScrubbing ? nil : controller.smartTransitionWindow.flatMap { w in
                        w.end > w.start ? w.start...w.end : nil
                    },
                    bestPartFraction: controller.bestPartMs.flatMap { ms in
                        guard controller.duration > 0 else { return nil }
                        let fraction = (Double(ms) / 1000.0) / controller.duration
                        return fraction > 0 && fraction < 1 ? fraction : nil
                    },
                    onEditingChanged: { controller.seek(to: $0) },
                    onDraggingChanged: { dragging in
                        lyricsScrubbing = dragging
                        if !dragging { lyricsControlActivity += 1 }
                    },
                    mixPulse: pulse
                )
                .tint(.white)
            }

            // Times stay at the ends; the centre slot is pinned to the row's
            // true centre whatever the widths of the times — the gap between
            // them changes by a digit's worth every time a minute rolls over.
            ZStack {
                HStack(spacing: 8) {
                    Text(Self.timestamp(controller.positionSecond))
                        .frame(minWidth: 48, alignment: .leading)
                    Spacer(minLength: 0)
                    if isLiveBroadcast {
                        HStack(spacing: 4) {
                            Circle().fill(.red).frame(width: 6, height: 6)
                            Text("LIVE").bold()
                        }
                        .frame(minWidth: 48, alignment: .trailing)
                    } else {
                        Text(trailingTimeLabel)
                            .frame(minWidth: 48, alignment: .trailing)
                    }
                }
                ZStack {
                    // The quality badge, fading out with 1-cover; it keeps
                    // opening the audio pipeline.
                    if showsStatus, showsPlaybackStatusLine, let badge = qualityBadge {
                        Button { showPipeline = true } label: {
                            QualityCaption(badge: badge, reducedMotion: motionReduced)
                        }
                        .buttonStyle(.plain)
                        .opacity(pulse.blending ? 0 : 1)
                        .animation(.easeInOut(duration: 0.7), value: pulse.blending)
                        .accessibilityHidden(pulse.blending)
                        .accessibilityLabel([badge.title, badge.activity].compactMap { $0 }.joined(separator: ", "))
                        .accessibilityHint("Shows the audio pipeline")
                    }
                    // "Mixing", in the badge's place, breathing on the same
                    // beat; tapping it opens the mix view.
                    if pulse.labelShown {
                        MixingLabel(pulse: pulse) { mixViewOpen = true }
                    }
                }
            }
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(0.7))
            .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
        }
        // While a blend runs the controls stay shown on the lyrics and queue
        // panes, as upstream keeps the deck through a mix: the lyrics
        // auto-hide timer is restarted before it can fire, and the queue deck
        // is held open.
        .task(id: controller.smartMixInProgress) {
            guard controller.smartMixInProgress else { return }
            queueControlsOpen = true
            while controller.smartMixInProgress && !Task.isCancelled {
                lyricsControlActivity += 1
                queueControlsOpen = true
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    return
                }
            }
        }
    }

    private var isLiveBroadcast: Bool {
        controller.dolbyRenderer != nil && controller.nerd?.codec == "Live HLS"
    }

    /// The trailing timestamp: remaining time by default, or the track's total
    /// duration when `show_total_duration` is on — upstream's
    /// `AppSettings.showTotalDuration`, which swaps the `-remaining` readout
    /// for the full length so a listener planning around a track sees the
    /// number they asked for.
    private var trailingTimeLabel: String {
        guard controller.duration > 0 else {
            return "—"
        }
        if showTotalDuration {
            return Self.timestamp(controller.duration)
        }
        return "-\(Self.timestamp(max(0, controller.duration - controller.positionSecond)))"
    }

    /// The iOS volume row: upstream `VolumeRow` in the hairline capsule style
    /// of `ThinSlider`, bound to the controller's volume with the system
    /// speaker icons either side. The hardware buttons route through the same
    /// system volume this writes, so the two never disagree.
    var deckVolumeRow: some View { volumeRow(hugsGlyphs: false) }

    /// `hugsGlyphs` pins the speakers to the row's outer edges, so its ends are
    /// the speakers' own rather than their 16pt frames'.
    func volumeRow(hugsGlyphs: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: controller.sliderVolume == 0 ? "speaker.slash.fill" : "speaker.fill")
                .scaledFont(size: 12, weight: .semibold)
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 16, height: 16, alignment: hugsGlyphs ? .leading : .center)
                .playerGlyph()
            GeometryReader { geo in
                let w = max(geo.size.width, 1)
                let x = w * min(max(controller.sliderVolume, 0), 1)
                ZStack(alignment: .leading) {
                    let trackHeight: CGFloat = volumeDragging ? 10 : 6
                    Capsule()
                        .fill(.white.opacity(0.22))
                        .frame(height: trackHeight)
                    Capsule()
                        .fill(.white.opacity(0.75))
                        .frame(width: max(trackHeight, x), height: trackHeight)
                    Circle()
                        .fill(.white)
                        .frame(width: 10, height: 10)
                        .offset(x: min(max(0, x - 5), w - 10))
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                }
                .frame(height: geo.size.height)
                .contentShape(.rect)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            volumeDragging = true
                            controller.sliderVolume = min(max(0, g.location.x / w), 1)
                        }
                        .onEnded { _ in volumeDragging = false }
                )
            }
            .frame(height: 14)
            .disabled(controller.volumeSliderDisabled)
            Image(systemName: "speaker.wave.3.fill")
                .scaledFont(size: 12, weight: .semibold)
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 16, height: 16, alignment: hugsGlyphs ? .trailing : .center)
                .playerGlyph()
        }
        .leftToRightAlways()
        .accessibilityElement()
        .accessibilityLabel("Volume")
        .accessibilityValue("\(Int(controller.sliderVolume * 100)) percent")
        .accessibilityHint(controller.volumeSliderDisabledReason.map { Text($0) } ?? Text(""))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: controller.stepSliderVolume(direction: 1)
            case .decrement: controller.stepSliderVolume(direction: -1)
            default: break
            }
        }
    }

    /// Music's order: shuffle · previous · play-in-circle · next · repeat.
    /// Play sits on a white disc so it never disappears into a bright wash.
    /// The transport row.
    ///
    /// Every control carries an explicit `accessibilityLabel` as well as a
    /// `.help()`. The help text is macOS-only, so on iOS these were unlabelled
    /// template images and VoiceOver announced the asset name — "bch shuffle,
    /// button" — rather than what the button does. The labels are the same
    /// strings, so the two platforms say the same thing.
    /// Transport: skip, play, skip — and nothing else.
    ///
    /// Shuffle and repeat are not here. They live in the queue-modes pill
    /// (`queueModesPill`), which is their single home on every platform and
    /// pane; repeating them beside the playback keys put the same two switches
    /// on screen twice with nothing saying they are the same switch.
    var playerTransport: some View {
        HStack(spacing: 14) {
            Button {
                Haptics.play(.skipPrevious)
                controller.previous()
            } label: {
                Image(.bchPrevious)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 53, height: 53)
                    .scaleEffect(y: 0.85)
                    .playerGlyph()
            }
            .buttonStyle(.plain)
            .disabled(!controller.canPlayPrevious)
            .help("Previous")
            .accessibilityLabel("Previous track")

            Button {
                Haptics.play(controller.isPlaying ? .pause : .resume)
                controller.togglePlayPause()
            } label: {
                ZStack {
                    if controller.isBuffering {
                        ProgressView()
                            .controlSize(.regular)
                            .tint(.white)
                            .frame(width: 38, height: 38)
                    } else {
                        Image(controller.isPlaying ? .bchTransportPause : .bchTransportPlay)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 74, height: 74)
                            .playerGlyph()
                    }
                }
                .frame(width: 92, height: 92)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(controller.current == nil && !controller.isBuffering)
            .help(controller.isPlaying ? "Pause" : "Play")
            .accessibilityLabel(controller.isBuffering ? "Buffering" : (controller.isPlaying ? "Pause" : "Play"))

            Button {
                Haptics.play(.skipNext)
                controller.next()
            } label: {
                Image(.bchNext)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 53, height: 53)
                    .scaleEffect(y: 0.85)
                    .playerGlyph()
            }
            .buttonStyle(.plain)
            .disabled(!controller.canPlayNext)
            .help("Next")
            .accessibilityLabel("Next track")
        }
        .leftToRightAlways()
        .foregroundStyle(.white)
    }

    var repeatLabel: String {
        switch controller.repeatMode {
        case .one: String(localized: "Repeat one")
        case .all: String(localized: "Repeat all")
        case .off: String(localized: "Repeat off")
        }
    }

    @ViewBuilder
    var moreMenu: some View {
        #if os(macOS)
        Button {
            showMorePopover.toggle()
        } label: {
            Image(systemName: "ellipsis")
                .scaledFont(size: 15, weight: .semibold)
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.18), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showMorePopover, arrowEdge: .bottom) {
            if let current = controller.current {
                NowPlayingMorePopover(
                    entry: current,
                    isPresented: $showMorePopover,
                    showSpeedPitch: $showSpeedPitch,
                    showLyricsOffset: $showLyricsOffset,
                    showPipeline: $showPipeline,
                    showOutputDevice: $showOutputDevice,
                    showMixView: $mixViewOpen
                )
            }
        }
        .help("More")
        .accessibilityLabel("More")
        #else
        Menu {
            if let current = controller.current {
                NowPlayingMoreMenuContent(
                    entry: current,
                    showSpeedPitch: $showSpeedPitch,
                    showLyricsOffset: $showLyricsOffset,
                    showPipeline: $showPipeline,
                    showOutputDevice: $showOutputDevice,
                    showMixView: $mixViewOpen
                )
            }
        } label: {
            Image(systemName: "ellipsis")
                .scaledFont(size: 15, weight: .semibold)
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.18), in: Circle())
                .contentShape(Circle())
        }
        // .fixed keeps the menu's top-to-bottom order even when it opens
        // upward from the lower half of the screen; the default .priority
        // flips the entire menu upside-down in that case.
        .menuOrder(.fixed)
        .help("More")
        #endif
    }

    static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let mins = total / 60
        let secs = total % 60
        let hours = mins / 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, mins % 60, secs)
            : String(format: "%d:%02d", mins, secs)
    }

    func nerdLine(_ nerd: NerdStatsRec) -> String {
        // DSD's bit depth and sample rate in the nerd stats are the decimator's
        // output (1-bit, 176.4 kHz float), not the source's, so a DSD track
        // names its source format instead of those figures.
        var parts: [String] = []
        if let dsd = DsdTrackFormat.label(codec: nerd.codec, sourcePath: controller.current?.source) {
            parts.append(dsd)
        } else {
            parts.append(nerd.codec)
            if nerd.kbps > 0 { parts.append("\(nerd.kbps) kbps") }
            if nerd.bitDepth > 0 { parts.append("\(nerd.bitDepth)-bit") }
            if nerd.sampleRate > 0 { parts.append("\(nerd.sampleRate) Hz") }
        }
        if nerd.channels > 0 { parts.append("\(nerd.channels) ch") }
        if let source = controller.playbackSourceName { parts.append(source) }
        if controller.racingLossless { parts.append(String(localized: "Upgrading Quality")) }
        if let gain = nerd.loudnessGainDb, gain != 0 {
            parts.append(String(format: "%+.1f dB", gain))
        }
        if let tier = controller.analysisTier, !tier.isEmpty { parts.append(tier) }
        if let sources = controller.analysisSources, !sources.isEmpty { parts.append(sources) }
        if let conf = controller.analysisConfidence { parts.append(String(format: "%.0f%% mix", conf * 100)) }
        if controller.smartMixInProgress && controller.isPlaying { parts.append("Automix") }
        // Only when the transition actually cued the track somewhere other than
        // the top — which is now the minority of transitions, so a non-nil value
        // is the interesting one.
        if let cue = controller.automixCueSeconds, cue > 0.05 {
            parts.append(String(format: "in at %@", QueueEntry.formatDuration(cue)))
        }
        return parts.joined(separator: " · ")
    }
}

private struct QualityCaption: View {
    let badge: PlaybackQualityBadge
    let reducedMotion: Bool

    @State private var active = false

    private var label: some View {
        HStack(spacing: 4) {
            Image(systemName: badge.symbol).font(.system(size: 13, weight: .medium))
            Text(badge.title).font(.system(size: 12.5, weight: .medium))
                .lineLimit(1).minimumScaleFactor(0.82)
        }
    }

    private var activitySymbol: String {
        badge.upgraded ? "checkmark.circle.fill" : "arrow.up.circle"
    }

    var body: some View {
        // Between the two times there is rarely room for a sentence on a
        // phone. The words go first; the measured format never does.
        Group {
            if let activity = badge.activity {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        caption
                        Label(activity, systemImage: activitySymbol)
                            .labelStyle(CompactActivityLabelStyle())
                    }
                    .fixedSize()
                    HStack(spacing: 5) {
                        caption
                        Image(systemName: activitySymbol).font(.system(size: 12, weight: .semibold))
                    }
                }
            } else {
                caption
            }
        }
        .animation(reducedMotion ? nil : .easeInOut(duration: 0.3), value: badge)
    }

    private var caption: some View {
        label
        .foregroundStyle(.white.opacity(badge.premium ? 0.7 : 0.45))
        .opacity(badge.searching && active ? 0.48 : 1)
        .overlay {
            if badge.premium && !reducedMotion {
                GeometryReader { area in
                    LinearGradient(colors: [.clear, .white.opacity(0.7), .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .offset(x: area.size.width * (active ? 1 : -1))
                }
                .mask { label }
            }
        }
        .task(id: [badge.searching, badge.premium, reducedMotion]) {
            active = false
            guard !reducedMotion, badge.searching || badge.premium else { return }
            withAnimation(.easeInOut(duration: badge.searching ? 0.9 : 2.8)
                .repeatForever(autoreverses: badge.searching)) { active = true }
        }
    }
}

private struct CompactActivityLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.font(.system(size: 12, weight: .semibold))
            configuration.title.font(.system(size: 12, weight: .medium)).lineLimit(1)
        }
    }
}
