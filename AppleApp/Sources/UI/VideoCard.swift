import AVKit
import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The last shape seen for a track, so a card that re-appears (a pane
/// closed, the switch flipped back) starts at the shape it already had
/// instead of springing from square again.
@MainActor
private final class CardAspectMemory {
    static let shared = CardAspectMemory()
    var trackId: String?
    var aspect: CGFloat?
}

/// The inline music-video card: the picture in its own shape, never cropped,
/// spanning the width it is offered and centred where the sleeve sits. The
/// cover fills the card from the moment the picture is wanted; the picture
/// fades in over it once the player layer has a real frame to display.
struct VideoCard: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.videoTheaterZoomNamespace) private var zoomNamespace

    /// Side insets from the width the card is offered.
    var horizontalInset: CGFloat = 12
    /// False where the card sits beside an open pane: the picture stays, the
    /// controls stand down.
    var controlsEnabled = true

    @State private var controlsVisible = true
    @State private var controlActivity = 0
    @State private var layerReady = false
    /// A picture is up: this track's, or the last one held until it is.
    private var frameReady: Bool { (layerReady && video.frameIsCurrent) || video.holdsDeck }
    @State private var spinnerVisible = false
    @State private var lastTapAt = Date.distantPast
    /// The controls' state before the first tap of a double tap, restored on
    /// the second so the controls do not blink.
    @State private var controlsBeforeDoubleTap: Bool?
    #if os(macOS)
    @State private var hovering = false
    #endif
    /// The shape the card is drawn at; starts square like the sleeve it
    /// replaces and springs to the picture's own shape.
    @State private var displayedAspect: CGFloat = 1

    private var video: VideoPlayback { .shared }
    /// The picture's own shape without the black bars inside its frame, kept
    /// inside sane bounds.
    private var aspect: CGFloat { CGFloat(min(max(video.aspectRatio / video.shownShare, 0.5), 2.8)) }

    var body: some View {
        GeometryReader { geo in
            let width = max(0, min(geo.size.width - horizontalInset * 2, geo.size.height * displayedAspect))
            cardContent
                .frame(width: width, height: width / displayedAspect)
                .onChange(of: width / aspect / video.shownShare, initial: true) { _, height in
                    video.pictureDrawn(height: height)
                }
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .task(id: frameReady) { await showSpinnerIfSlow() }
        .task(id: controlActivity) { await hideControlsIfIdle() }
        .onDisappear { video.largePicture(theater: false, shown: false) }
        .onAppear {
            video.largePicture(theater: false, shown: true)
            // A shape already known for this track starts at directly: no
            // spring from square on every appearance, and no collapse when
            // the next picture is already prepared. A new track starts at
            // the sleeve's size and goes straight to its shape in one spring.
            let memory = CardAspectMemory.shared
            if memory.trackId == controller.current?.id, let known = memory.aspect {
                displayedAspect = known
                return
            }
            memory.trackId = controller.current?.id
            displayedAspect = 1
            guard !reduceMotion else {
                displayedAspect = aspect
                memory.aspect = aspect
                return
            }
            withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) {
                displayedAspect = aspect
            }
            memory.aspect = aspect
        }
        .onChange(of: aspect) { _, newAspect in
            let memory = CardAspectMemory.shared
            memory.trackId = controller.current?.id
            memory.aspect = newAspect
            // The real shape arriving equal to the one on screen (or to the
            // spring's own target) is not a second resize.
            guard abs(newAspect - displayedAspect) > 0.001 else { return }
            guard !reduceMotion else { displayedAspect = newAspect; return }
            withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) {
                displayedAspect = newAspect
            }
        }
    }

    private var cardContent: some View {
        ZStack {
            // The picture layer owns the tap: the controls sit above it as
            // siblings, so a tap on a button never reaches this gesture.
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black)
                if !frameReady {
                    // The song's own cover, softened: a wait is never a black box.
                    // Laid over an empty layer: filling the card, a square cover
                    // is taller than it and would stretch it over the title.
                    Color.clear
                        .overlay {
                            ArtworkView(url: controller.current?.thumbnailUrl, data: controller.current?.artworkData,
                                        side: nil, fill: true)
                        }
                        .blur(radius: 18, opaque: true)
                        .clipped()
                        .overlay(Color.black.opacity(0.25))
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                        .allowsHitTesting(false)
                }
                VideoLayerView(
                    player: video.player,
                    gravity: .resizeAspect,
                    ownsPictureInPicture: true,
                    onReadyForDisplayChange: { layerReady = $0; if $0 { video.findBars() } }
                )
                .scaleEffect(1 / video.pictureShare)
                .opacity(layerReady && video.frameIsCurrent ? 1 : 0)
                .allowsHitTesting(false)
                OutgoingPicture()
                if spinnerVisible && !frameReady {
                    ProgressView()
                        .tint(.white)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { handleTap() }
            if controlsEnabled && controlsVisible {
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
        .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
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
                    .buttonStyle(.plain)
                    .disabled(!video.canStartPictureInPicture)
                    .modifier(VideoGlassDisc())
                    .accessibilityLabel(String(localized: "Picture in Picture"))
                    .help(String(localized: "Picture in Picture"))
                }
                Button {
                    VideoTheaterHost.shared.open(origin: .card)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .scaledFont(size: 14, weight: .semibold)
                }
                .buttonStyle(.plain)
                .modifier(VideoGlassDisc())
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
