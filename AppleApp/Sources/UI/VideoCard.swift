import AVKit
import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The inline music video. It lies over the cover and has its size: square like
/// the sleeve until there is a frame to show, then the two take the picture's
/// own shape together while the picture comes up over the cover, and go back
/// the same way. The stage owns the shape; this only says when it is time.
struct VideoCard: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.videoTheaterZoomNamespace) private var zoomNamespace

    /// The size the stage gives the cover and the picture now.
    var size: CGSize
    /// The picture's size once it is up, for choosing how sharp it has to be.
    var fullHeight: CGFloat
    /// A real picture is up.
    @Binding var pictureUp: Bool
    /// False where the card sits beside an open pane: the picture stays, the
    /// controls stand down.
    var controlsEnabled = true

    @State private var controlsVisible = true
    @State private var controlActivity = 0
    /// The player whose layer has a frame; a new song brings a new player.
    @State private var readyPlayer: ObjectIdentifier?
    private var layerReady: Bool { readyPlayer == ObjectIdentifier(video.player) }
    /// A picture is up: this track's, or the last one held until it is.
    private var frameReady: Bool { !away && ((layerReady && video.frameIsCurrent) || video.holdsDeck) }
    /// The picture is in the Picture in Picture window, not here.
    private var away: Bool { video.pictureInPictureActive }
    @State private var spinnerVisible = false
    @State private var lastTapAt = Date.distantPast
    /// The controls' state before the first tap of a double tap, restored on
    /// the second so the controls do not blink.
    @State private var controlsBeforeDoubleTap: Bool?
    #if os(macOS)
    @State private var hovering = false
    #endif
    private var video: VideoPlayback { .shared }

    var body: some View {
        cardContent
            .frame(width: size.width, height: size.height)
            .onChange(of: fullHeight / video.shownShare, initial: true) { _, height in
                video.pictureDrawn(height: height)
            }
            .task(id: frameReady) { await showSpinnerIfSlow() }
            .task(id: controlActivity) { await hideControlsIfIdle() }
            .onChange(of: frameReady, initial: true) { _, up in
                pictureUp = up
                video.cardShowsPicture = up
                if up { controlActivity += 1 }
            }
            .onAppear { video.largePicture(theater: false, shown: true) }
            .onDisappear {
                video.largePicture(theater: false, shown: false)
                video.cardShowsPicture = false
                pictureUp = false
            }
    }

    /// One player's picture, filling the card however wide it is just now.
    private struct Picture: Identifiable {
        let player: AVPlayer
        let aspect: Double
        let share: Double
        let current: Bool
        var id: ObjectIdentifier { ObjectIdentifier(player) }

        /// How much larger than a plain fill it has to be for the bars in its
        /// frame to stay outside a card of this shape.
        func zoom(in size: CGSize) -> CGFloat {
            guard size.height > 0, aspect > 0, share > 0 else { return 1 }
            let covered = max(1, size.width / size.height / aspect)
            return max(1, 1 / (share * covered))
        }
    }

    /// The song's picture, and over it the last one while that is still held.
    /// The held one keeps the layer it had, so it never blinks.
    private var pictures: [Picture] {
        var all = [Picture(player: video.player, aspect: video.ownAspect, share: video.pictureShare, current: true)]
        if video.holdsDeck, let deck = video.outgoingDeck {
            all.append(Picture(player: deck.player, aspect: deck.aspect, share: deck.share, current: false))
        }
        return all
    }

    private var cardContent: some View {
        ZStack {
            // The picture layer owns the tap: the controls sit above it as
            // siblings, so a tap on a button never reaches this gesture.
            ZStack {
                ForEach(pictures) { picture in
                    VideoLayerView(
                        player: picture.player,
                        gravity: .resizeAspectFill,
                        anchorsPictureInPicture: picture.current,
                        onReadyForDisplayChange: { ready in
                            if ready { readyPlayer = picture.id; if picture.current { video.findBars() } }
                            else if readyPlayer == picture.id { readyPlayer = nil }
                        }
                    )
                    .scaleEffect(picture.zoom(in: size))
                    .opacity(!picture.current || (layerReady && video.frameIsCurrent && !away) ? 1 : 0)
                    .animation(picture.current ? .easeInOut(duration: 0.3) : nil, value: layerReady && video.frameIsCurrent && !away)
                    .zIndex(picture.current ? 0 : 1)
                    // Up at once, gone in a fade over what is beneath.
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
                    .allowsHitTesting(false)
                }
                .animation(.easeInOut(duration: 0.35), value: video.holdsDeck)
                if away {
                    Color.black.opacity(0.5).transition(.opacity)
                    VStack(spacing: 8) {
                        Image(systemName: "pip.exit").scaledFont(size: 28, weight: .medium)
                        Text("Playing in Picture in Picture").font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(12)
                    .transition(.opacity)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Brings the video back here")
                }
                if spinnerVisible && !frameReady && !away {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .modifier(VideoGlassDisc())
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { if away { video.returnFromPictureInPicture() } else { handleTap() } }
            .animation(.easeInOut(duration: 0.25), value: away)
            if controlsEnabled && controlsVisible && frameReady && video.presents {
                // A light top gradient under the glass, so the controls keep
                // their contrast on a bright frame.
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [.black.opacity(0.35), .clear],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: 52)
                    Spacer(minLength: 0)
                }
                .allowsHitTesting(false)
                controlsLayer
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        #if os(macOS)
        .onHover { hovering in
            self.hovering = hovering
            if hovering { revealControls() } else { controlActivity += 1 }
        }
        #endif
        .modifier(VideoCardZoomSource(namespace: zoomNamespace))
    }

    /// Top trailing: quality, Picture in Picture, full screen — 32 pt glass
    /// with 44 pt hit areas.
    private var controlsLayer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if !video.qualities.isEmpty {
                    VideoQualityMenu()
                }
                if video.pictureInPictureSupported {
                    Button {
                        video.startPictureInPicture()
                        revealControls()
                    } label: {
                        Image(systemName: "pip.enter")
                            .scaledFont(size: 14, weight: .semibold)
                    }
                    .buttonStyle(VideoGlassButtonStyle())
                    .disabled(!video.canStartPictureInPicture)
                    .accessibilityLabel(String(localized: "Picture in Picture"))
                    .help(String(localized: "Picture in Picture"))
                }
                Button {
                    VideoTheaterHost.shared.open(origin: .card)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .scaledFont(size: 14, weight: .semibold)
                }
                .buttonStyle(VideoGlassButtonStyle())
                .accessibilityLabel(String(localized: "Full screen"))
                .help(String(localized: "Full screen"))
            }
            .padding(.top, 6)
            .padding(.trailing, 6)
            Spacer(minLength: 0)
        }
    }

    /// A tap shows or hides the controls; the second tap of a double tap opens
    /// the full-screen player. A tap never blocks the stage's swipe: the pan
    /// recognizer and the tap recognizer do not prevent each other.
    private func handleTap() {
        guard controlsEnabled else { return }
        let now = Date()
        if now.timeIntervalSince(lastTapAt) < 0.35 {
            lastTapAt = .distantPast
            // The second tap undoes the first tap's toggle before opening
            // the theater, so the controls do not blink.
            if let before = controlsBeforeDoubleTap {
                controlsVisible = before
                controlsBeforeDoubleTap = nil
                if controlsVisible { controlActivity += 1 }
            }
            VideoTheaterHost.shared.open(origin: .card)
            return
        }
        lastTapAt = now
        controlsBeforeDoubleTap = controlsVisible
        controlsVisible.toggle()
        if controlsVisible { controlActivity += 1 }
    }

    private func revealControls() {
        guard controlsEnabled else { return }
        controlsVisible = true
        controlActivity += 1
    }

    /// The controls stand down 3.5 s after the last touch, but only while the
    /// video plays, never while VoiceOver runs, and not while the pointer
    /// rests on the card on Mac.
    private func hideControlsIfIdle() async {
        guard controlsVisible, controlsEnabled, controller.isPlaying, !voiceOver else { return }
        #if os(macOS)
        guard !hovering else { return }
        #endif
        try? await Task.sleep(for: .seconds(3.5))
        guard !Task.isCancelled, controlsVisible, controller.isPlaying else { return }
        #if os(macOS)
        guard !hovering else { return }
        #endif
        controlsVisible = false
    }

    /// A warm start never flashes the spinner: it is only raised when the
    /// first frame is still missing after most of a second. Re-armed whenever
    /// the layer stops being ready, so a track change says so too.
    private func showSpinnerIfSlow() async {
        guard !frameReady else { spinnerVisible = false; return }
        try? await Task.sleep(for: .milliseconds(700))
        guard !Task.isCancelled else { return }
        spinnerVisible = !frameReady
    }
}

/// The last track's picture over the new one's place, until the new one is up:
/// a change of song goes from picture to picture, never through the cover.
struct OutgoingPicture: View {
    var gravity: AVLayerVideoGravity = .resizeAspect
    /// Bars inside the frame are pushed out of sight.
    var fits = true
    private var video: VideoPlayback { .shared }

    var body: some View {
        ZStack {
            if video.holdsDeck, let deck = video.outgoingDeck {
                VideoLayerView(player: deck.player, gravity: gravity)
                    .scaleEffect(fits ? 1 / deck.share : 1)
                    .id(ObjectIdentifier(deck))
                    // Up at once, gone in a fade over the picture beneath.
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.4), value: video.holdsDeck)
        .allowsHitTesting(false)
    }
}

/// The glass the video controls sit on. With Reduce Transparency or Increase
/// Contrast on, the material gives way to a solid dark fill: a blurred disc
/// over a bright frame can wash the glyph out.
struct VideoGlassBackground: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var shape: AnyShape

    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(Color.black.opacity(0.78), in: shape)
        } else {
            // Material over the dark tint, as the controls always looked.
            content
                .background(.ultraThinMaterial, in: shape)
                .background(Color.black.opacity(0.22), in: shape)
        }
    }
}

/// A 32 pt glass disc with a 44 pt hit area, darkened under the material so
/// the glyph stays legible on any frame.
struct VideoGlassDisc: ViewModifier {
    func body(content: Content) -> some View {
        content
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .modifier(VideoGlassBackground(shape: AnyShape(Circle())))
            .frame(width: 44, height: 44)
            .contentShape(Circle())
    }
}

/// A button on that disc. The disc is part of the label: around the button, only
/// the glyph itself took a tap or a click.
struct VideoGlassButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? 1 : 0.4)
            .modifier(VideoGlassDisc())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// The quality capsule: the height on screen, and a menu holding Automatic
/// plus every height this video offers. Picking one holds it for the videos
/// that follow.
struct VideoQualityMenu: View {
    private var video: VideoPlayback { .shared }

    var body: some View {
        Menu {
            qualityRow(String(localized: "Automatic"), selected: video.chosenQuality == nil) {
                video.chooseQuality(nil)
            }
            ForEach(video.qualities, id: \.self) { height in
                qualityRow("\(height)p", selected: video.chosenQuality == height) {
                    video.chooseQuality(height)
                }
            }
        } label: {
            Text(label)
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(height: 32)
                .padding(.horizontal, 10)
                .modifier(VideoGlassBackground(shape: AnyShape(Capsule())))
                // The discs beside it carry 6 pt of hit area each side; so does this.
                .padding(.horizontal, 6)
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        // The capsule is the whole button: the Mac otherwise draws its own
        // bordered one, and an arrow, inside it.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(String(localized: "Video quality"))
        .accessibilityValue(label)
    }

    /// What is really on screen; the held height only until that is known.
    private var label: String {
        if let playing = video.playingHeight { return "\(playing)p" }
        if let chosen = video.chosenQuality { return "\(chosen)p" }
        return String(localized: "Auto")
    }

    @ViewBuilder
    private func qualityRow(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

/// The short answer when the toggle found nothing, captioned over the cover
/// and announced to VoiceOver so a screen-reader listener hears it too.
struct VideoNoticeCaption: View {
    let notice: String

    var body: some View {
        Text(notice)
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .accessibilityIdentifier("player.musicVideoNotice")
            .onAppear { announce() }
            .onChange(of: notice) { _, _ in announce() }
    }

    private func announce() {
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: notice)
        #else
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: notice,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
        #endif
    }
}

/// Marks the card as the matched source of the full-screen cover's zoom
/// transition, when the player above hosts one.
struct VideoCardZoomSource: ViewModifier {
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        #if os(iOS)
        if let namespace {
            content.matchedTransitionSource(id: VideoTheaterZoom.sourceID, in: namespace)
        } else {
            content
        }
        #else
        content
        #endif
    }
}
