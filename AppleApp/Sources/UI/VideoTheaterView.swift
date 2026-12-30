import AVKit
import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The presentation state of the full-screen video player, shared by the card
/// that opens it, the player that hosts it and the rotation that can open it.
@MainActor
@Observable
final class VideoTheaterHost {
    static let shared = VideoTheaterHost()
    private init() {}

    enum Origin { case card, rotation }

    var presented = false
    private(set) var origin: Origin = .card
    /// Rotation opened the player: turning back to portrait closes it again.
    private(set) var openedByRotation = false
    private var wasLandscape = false
    private var hasTick = false

    func open(origin: Origin) {
        self.origin = origin
        openedByRotation = origin == .rotation
        presented = true
    }

    func close() {
        presented = false
        openedByRotation = false
    }

    func setPresented(_ newValue: Bool) {
        if newValue { presented = true } else { close() }
    }

    /// Called on every geometry change of the player. A phone turning to
    /// landscape with the inline video on the main pane opens the player;
    /// turning back closes it when the rotation opened it. The first tick only
    /// records the shape, so opening the player already in landscape does not
    /// spring the player open.
    func geometryChanged(landscape: Bool, videoInline: Bool, compact: Bool) {
        defer { wasLandscape = landscape; hasTick = true }
        guard hasTick, compact else { return }
        if landscape && !wasLandscape && videoInline && !presented {
            open(origin: .rotation)
        } else if !landscape && wasLandscape && openedByRotation {
            close()
        }
    }
}

/// The zoom namespace the card and the full-screen cover share.
enum VideoTheaterZoom {
    static let sourceID = "video-theater"
}

struct VideoTheaterZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var videoTheaterZoomNamespace: Namespace.ID? {
        get { self[VideoTheaterZoomNamespaceKey.self] }
        set { self[VideoTheaterZoomNamespaceKey.self] = newValue }
    }
}

#if os(iOS)
/// Hosts the full-screen cover and the zoom namespace the card and the cover
/// share, so the card can be the matched source of the transition. Opened
/// from the card, the cover zooms from it; opened by a rotation, it takes the
/// system's own presentation.
struct VideoTheaterCover<Content: View>: View {
    let controller: PlaybackController
    @ViewBuilder var content: Content

    @Namespace private var zoom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var host: VideoTheaterHost { .shared }

    var body: some View {
        // Read straight from the body so the cover re-renders when the host
        // changes; a Binding closure alone is not tracked for observation.
        let presented = host.presented
        let zoomsFromCard = host.origin == .card && !reduceMotion
        content
            .environment(\.videoTheaterZoomNamespace, zoom)
            .fullScreenCover(isPresented: Binding(
                get: { presented },
                set: { host.setPresented($0) }
            )) {
                coverContent(zoomsFromCard: zoomsFromCard)
            }
    }

    /// The two transitions are different concrete types, so the choice is a
    /// builder branch rather than a ternary. Opened from the card the cover
    /// zooms from it; otherwise it takes the system's own presentation (a
    /// cross-fade transition only exists from iOS 27, below our floor).
    @ViewBuilder
    private func coverContent(zoomsFromCard: Bool) -> some View {
        let base = VideoTheaterView(controller: controller)
            .toastHost(edge: .top)
            .environment(\.videoTheaterZoomNamespace, zoom)
        if zoomsFromCard {
            base.navigationTransition(.zoom(sourceID: VideoTheaterZoom.sourceID, in: zoom))
        } else {
            base.navigationTransition(.automatic)
        }
    }
}
#endif

/// The full-screen music-video player: black, letterboxed, with the transport
/// and a hairline scrubber over gradient scrims. A tap toggles the controls;
/// they stand down 3.5 s after the last touch while the video plays, and never
/// while VoiceOver runs.
struct VideoTheaterView: View {
    let controller: PlaybackController

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    @State private var controlsVisible = true
    @State private var controlActivity = 0
    @State private var layerReady = false
    private var frameReady: Bool { (layerReady && video.frameIsCurrent) || video.holdsDeck }
    /// A mix of pictures is drawn over the player.
    @State private var mixCovers = false
    @State private var spinnerVisible = false
    @State private var fill = false
    /// Bumped on every seek so a paused scrubber re-renders at once: the
    /// timeline alone only ticks while it runs.
    @State private var seekRevision = 0
    @State private var lastTapAt = Date.distantPast
    /// The controls' state before the first tap of a double tap, restored on
    /// the second so the controls do not blink.
    @State private var controlsBeforeDoubleTap: Bool?
    #if os(macOS)
    /// The local key monitor's token, removed when the player closes.
    @State private var keyMonitor: Any?
    #endif
    #if os(iOS)
    @State private var restoreOrientations: UIInterfaceOrientationMask?
    /// Turned here, not by the system: a windowed iPad app cannot ask for
    /// landscape, and still gets a landscape picture.
    @State private var turned = false
    @State private var stage = CGSize.zero
    private var isLandscape: Bool { turned || stage.width > stage.height }
    #endif

    private var host: VideoTheaterHost { .shared }
    private var video: VideoPlayback { .shared }

    private var controlsShown: Bool {
        #if os(macOS)
        // Not while the picture is on its way from or to the player.
        controlsVisible && MacTheaterFlight.shared.settled
        #else
        controlsVisible
        #endif
    }

    private var duration: Double {
        let value = controller.duration
        return value.isFinite && value > 0 ? value : 1
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size, edges = geo.safeAreaInsets
            #if os(iOS)
            // `geo` leaves the safe area out; the picture is drawn over all of it.
            let whole = CGSize(width: size.width + edges.leading + edges.trailing, height: size.height + edges.top + edges.bottom)
            let laid = turned ? CGSize(width: whole.height, height: whole.width) : whole
            let insets = turned
                ? EdgeInsets(top: edges.trailing, leading: edges.top, bottom: edges.leading, trailing: edges.bottom)
                : edges
            #else
            let laid = CGSize(width: size.width, height: size.height + edges.top), insets = EdgeInsets()
            #endif
            ZStack {
                Color.black
                pictureLayer(size: laid)
                ZStack {
                    if controlsShown {
                        controlsLayer(insets: insets).transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: controlsShown)
            }
            .frame(width: laid.width, height: laid.height)
            #if os(iOS)
            .rotationEffect(.degrees(turned ? 90 : 0))
            .frame(width: whole.width, height: whole.height)
            .onChange(of: whole, initial: true) { _, whole in
                stage = whole
                // The system turned the screen after all.
                if whole.width > whole.height { turned = false }
            }
            #endif
            .ignoresSafeArea()
            .onChange(of: geo.size) { _, size in
                // A rotation-opened player closes when the phone turns back.
                if host.openedByRotation && size.height > size.width {
                    host.close()
                }
            }
        }
        .background(Color.black)
        #if os(iOS)
        .statusBarHidden(!controlsVisible)
        .persistentSystemOverlays(controlsVisible ? .automatic : .hidden)
        #endif
        .onAppear { appeared() }
        .onDisappear { disappeared() }
        .task(id: frameReady) { await showSpinnerIfSlow() }
        .task(id: controlActivity) { await hideControlsIfIdle() }
        .onChange(of: video.notice) { _, notice in
            // The song has no video: back to the player, where the notice is
            // captioned over the cover.
            if notice != nil { host.close() }
        }
        .onChange(of: controller.current?.id) { _, _ in
            // A track change keeps the player open for the next video; a song
            // with no video side at all closes it.
            revealControls()
            if controller.current?.videoId == nil { host.close() }
        }
        #if os(macOS)
        .onContinuousHover(coordinateSpace: .local) { _ in revealControls() }
        .onChange(of: frameReady || !video.presents, initial: true) { _, ready in
            MacTheaterFlight.shared.hasPicture = ready
        }
        #endif
    }

    // ---- The picture --------------------------------------------------------

    private func pictureLayer(size: CGSize) -> some View {
        ZStack {
            let shown = filled(size)
            TheaterCover(
                entry: controller.current,
                canvasURL: controller.canvasSquareURL ?? controller.canvasURL,
                fallbackURL: controller.canvasFallbackURL,
                isPlaying: controller.isPlaying,
                shown: !video.presents && !mixCovers,
                side: min(size.width, size.height)
            )
            .frame(width: size.width, height: size.height)
            Group {
                VideoLayerView(
                    player: video.player,
                    gravity: .resizeAspect,
                    anchorsPictureInPicture: true,
                    onReadyForDisplayChange: { layerReady = $0; if $0 { video.findBars() } }
                )
                .opacity(layerReady && video.frameIsCurrent ? 1 : 0)
                OutgoingPicture(fits: false)
            }
            .frame(width: shown.width, height: shown.height)
            .opacity(mixCovers ? 0 : 1)
            .allowsHitTesting(false)
            .onChange(of: min(shown.height, shown.width / max(video.aspectRatio, 0.1)), initial: true) { _, height in
                video.pictureDrawn(height: height)
            }
            // The mix draws the picture without the bars in its frame, so it
            // is told the frame's own margins to keep the picture's size.
            let margin = max(0, (size.width - size.height * video.aspectRatio) / 2)
            PictureMixLayer(picture: .init(inset: margin, fills: fill), theater: true, covering: $mixCovers)
            if spinnerVisible && !frameReady && video.presents {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.3)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { handlePictureTap() }
        // Simultaneous, so a pinch or a swipe-down never cancels the tap
        // recognizer, and a tap never waits for them.
        .simultaneousGesture(
            MagnifyGesture()
                .onEnded { value in
                    // A pinch out fills the screen, a pinch in letterboxes again.
                    if value.magnification > 1.2 { fill = true }
                    else if value.magnification < 0.8 { fill = false }
                }
        )
        #if os(iOS)
        .simultaneousGesture(swipeDownToClose)
        #endif
    }

    /// The size the frame is drawn at: the stage, or large enough for the picture
    /// inside the frame to cover it.
    private func filled(_ size: CGSize) -> CGSize {
        guard fill, size.width > 0, size.height > 0 else { return size }
        let frame = max(video.aspectRatio, 0.1), picture = frame / video.shownShare
        let width = max(size.width, size.height * picture)
        return CGSize(width: width, height: width / frame)
    }

    /// A tap toggles the controls; the second tap of a double tap toggles
    /// between letterboxed and filled. On the Mac it takes the picture back to
    /// the player, as the same double click brought it here.
    private func handlePictureTap() {
        let now = Date()
        if now.timeIntervalSince(lastTapAt) < 0.35 {
            lastTapAt = .distantPast
            // The second tap undoes the first tap's toggle before filling,
            // so the controls do not blink.
            if let before = controlsBeforeDoubleTap {
                controlsVisible = before
                controlsBeforeDoubleTap = nil
                if controlsVisible { controlActivity += 1 }
            }
            #if os(macOS)
            host.close()
            #else
            fill.toggle()
            #endif
            return
        }
        lastTapAt = now
        controlsBeforeDoubleTap = controlsVisible
        controlsVisible.toggle()
        if controlsVisible { controlActivity += 1 }
    }

    #if os(iOS)
    private var swipeDownToClose: some Gesture {
        DragGesture(minimumDistance: 40)
            .onEnded { value in
                guard sizeClass == .compact else { return }
                let translation = value.translation
                guard translation.height > 100,
                      abs(translation.height) > abs(translation.width) else { return }
                host.close()
            }
    }
    #endif

    // ---- The controls -------------------------------------------------------

    private func controlsLayer(insets: EdgeInsets) -> some View {
        ZStack(alignment: .top) {
            // Scrims, so the white controls keep their contrast on any frame.
            // The whole picture a little, for the buttons in the middle of it.
            Color.black.opacity(0.32).allowsHitTesting(false)
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [.black.opacity(0.62), .clear],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 160)
                Spacer(minLength: 0)
                LinearGradient(
                    colors: [.clear, .black.opacity(0.78)],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 200)
            }
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                transport
                Spacer(minLength: 0)
                scrubber
            }
            #if os(macOS)
            // One row with the window's own buttons.
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 16)
            #else
            .padding(.leading, max(20, insets.leading))
            .padding(.trailing, max(20, insets.trailing))
            .padding(.top, max(12, insets.top + 4))
            .padding(.bottom, max(16, insets.bottom + 4))
            #endif
        }
        .foregroundStyle(.white)
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(controller.current?.title ?? String(localized: "Music Video"))
                    .font(.headline)
                    .lineLimit(1)
                Text(controller.current?.artist ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            .allowsHitTesting(false)
            #if os(macOS)
            .padding(.leading, inFullScreen ? 0 : 72)
            #endif
            Spacer(minLength: 12)
            if !video.qualities.isEmpty {
                VideoQualityMenu()
            }
            if video.pictureInPictureSupported {
                Button {
                    video.startPictureInPicture()
                    revealControls()
                } label: {
                    Image(systemName: "pip.enter")
                        .scaledFont(size: 15, weight: .semibold)
                }
                .buttonStyle(VideoGlassButtonStyle())
                .disabled(!video.canStartPictureInPicture)
                .accessibilityLabel(String(localized: "Picture in Picture"))
                .help(String(localized: "Picture in Picture"))
            }
            #if os(iOS)
            Button { turn() } label: {
                Image(systemName: isLandscape ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate")
                    .scaledFont(size: 15, weight: .semibold)
            }
            .buttonStyle(VideoGlassButtonStyle())
            .accessibilityLabel(isLandscape ? String(localized: "Portrait") : String(localized: "Landscape"))
            #endif
            #if os(macOS)
            // The way back from the player's arrows pointing out.
            Button { host.close() } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .scaledFont(size: 15, weight: .semibold)
            }
            .buttonStyle(VideoGlassButtonStyle())
            .accessibilityLabel(String(localized: "Back to player"))
            .help(String(localized: "Back to player"))
            #else
            Button { host.close() } label: {
                Image(systemName: "xmark")
                    .scaledFont(size: 15, weight: .semibold)
            }
            .buttonStyle(VideoGlassButtonStyle())
            .accessibilityLabel(String(localized: "Close"))
            .help(String(localized: "Close"))
            #endif
        }
        #if os(macOS)
        .modifier(MacTitleRow())
        #endif
    }

    /// Previous / -10 / play-pause / +10 / next, large targets, at most 420 pt
    /// wide. AirPlay is deliberately not offered: the picture never leaves
    /// the device.
    private var transport: some View {
        HStack(spacing: 30) {
            Button {
                Haptics.play(.skipPrevious)
                controller.previous()
                revealControls()
            } label: {
                Image(systemName: "backward.fill")
                    .scaledFont(size: 24, weight: .semibold)
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!controller.canPlayPrevious)
            .accessibilityLabel(String(localized: "Previous track"))
            .help(String(localized: "Previous"))

            Button { seek(by: -10) } label: {
                Image(systemName: "gobackward.10")
                    .scaledFont(size: 26, weight: .regular)
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Back 10 seconds"))
            .help(String(localized: "Back 10 seconds"))

            Button {
                Haptics.play(controller.isPlaying ? .pause : .resume)
                controller.togglePlayPause()
                revealControls()
            } label: {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                    .scaledFont(size: 30, weight: .semibold)
                    .frame(width: 76, height: 76)
                    .modifier(VideoGlassBackground(shape: AnyShape(Circle())))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
            .help(controller.isPlaying ? String(localized: "Pause") : String(localized: "Play"))

            Button { seek(by: 10) } label: {
                Image(systemName: "goforward.10")
                    .scaledFont(size: 26, weight: .regular)
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Forward 10 seconds"))
            .help(String(localized: "Forward 10 seconds"))

            Button {
                Haptics.play(.skipNext)
                controller.next()
                revealControls()
            } label: {
                Image(systemName: "forward.fill")
                    .scaledFont(size: 24, weight: .semibold)
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!controller.canPlayNext)
            .accessibilityLabel(String(localized: "Next track"))
            .help(String(localized: "Next"))
        }
        .frame(maxWidth: 420)
        .leftToRightAlways()
    }

    /// The hairline scrubber with live times. The TimelineView is paused only
    /// while the controls are hidden: a seek while the music is paused must
    /// still move the thumb and the times, and seekRevision re-renders the
    /// moment a seek lands. A scrub previews locally inside the slider and
    /// is committed on release.
    private var scrubber: some View {
        TimelineView(.animation(
            minimumInterval: 0.25,
            paused: !controlsVisible
        )) { timeline in
            let _ = seekRevision
            let position = min(max(controller.livePosition(at: timeline.date), 0), duration)
            VStack(spacing: 2) {
                ThinSlider(
                    value: position,
                    maximum: duration,
                    onEditingChanged: { controller.seek(to: $0); seekRevision += 1; revealControls() },
                    onDraggingChanged: { _ in revealControls() }
                )
                HStack(spacing: 8) {
                    Text(Self.timeLabel(position))
                        .frame(minWidth: 48, alignment: .leading)
                    Spacer(minLength: 0)
                    Text(Self.timeLabel(duration))
                        .frame(minWidth: 48, alignment: .trailing)
                }
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.white.opacity(0.75))
                .allowsHitTesting(false)
            }
        }
        .leftToRightAlways()
    }

    // ---- Behaviour ----------------------------------------------------------

    private func seek(by delta: Double) {
        Haptics.play(.tap)
        controller.seek(to: min(max(controller.livePosition(at: Date()) + delta, 0), duration))
        seekRevision += 1
        revealControls()
    }

    private func revealControls() {
        controlsVisible = true
        controlActivity += 1
    }

    private func hideControlsIfIdle() async {
        guard controlsVisible, controller.isPlaying, !voiceOver else { return }
        try? await Task.sleep(for: .seconds(3.5))
        guard !Task.isCancelled, controlsVisible, controller.isPlaying else { return }
        controlsVisible = false
        #if os(macOS)
        // The pointer stands down with the controls; any move brings both back.
        NSCursor.setHiddenUntilMouseMoves(true)
        #endif
    }

    /// A warm start never flashes the spinner: it is only raised when the
    /// first frame is still missing a quarter second in. Re-armed whenever
    /// the layer stops being ready, so a track change says so too.
    private func showSpinnerIfSlow() async {
        guard !frameReady else { spinnerVisible = false; return }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        spinnerVisible = !frameReady
    }

    private func appeared() {
        video.largePicture(theater: true, shown: true)
        controlsVisible = true
        controlActivity += 1
        #if os(macOS)
        // Keys work no matter which button was last clicked: a local monitor
        // sees every keyDown before the responder chain and the menus, and a
        // handled key is consumed here so no menu shortcut fires it twice.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { () -> NSEvent? in
                handleTheaterKey(event) ? nil : event
            }
        }
        #endif
        #if os(iOS)
        // A phone turns to landscape for the full-screen picture and back to
        // whatever it was on closing. The app allows every orientation, so
        // the request is honoured; a rotation-opened player is already
        // landscape and needs no request.
        guard sizeClass == .compact, host.origin == .card, let scene = activeWindowScene else { return }
        restoreOrientations = Self.orientationMask(scene.interfaceOrientation)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
        #endif
    }

    private func disappeared() {
        video.largePicture(theater: true, shown: false)
        #if os(macOS)
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        #endif
        #if os(iOS)
        if let restoreOrientations, let scene = activeWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: restoreOrientations)) { _ in }
            self.restoreOrientations = nil
        }
        #endif
    }

    #if os(iOS)
    /// Landscape or back, whatever way the device is held or locked.
    private func turn() {
        revealControls()
        if turned {
            withAnimation(.easeInOut(duration: 0.3)) { turned = false }
            return
        }
        guard let scene = activeWindowScene else { return }
        let wide = !isLandscape
        if restoreOrientations == nil { restoreOrientations = Self.orientationMask(scene.interfaceOrientation) }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: wide ? .landscape : .portrait)) { _ in }
        guard wide else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !isLandscape else { return }
            withAnimation(.easeInOut(duration: 0.3)) { turned = true }
        }
    }

    private var activeWindowScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }

    private static func orientationMask(_ orientation: UIInterfaceOrientation) -> UIInterfaceOrientationMask {
        switch orientation {
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return .portrait
        }
    }
    #endif

    #if os(macOS)
    private var inFullScreen: Bool { MacFullScreenButton.playerWindow?.styleMask.contains(.fullScreen) ?? false }

    private func toggleWindowFullScreen() {
        MacFullScreenButton.playerWindow?.toggleFullScreen(nil)
        revealControls()
    }

    /// The theater's keys, read before the responder chain and the menus.
    /// Returns true when the key was handled and is consumed. Only the main
    /// player window's own unmodified keys count: a panel, a popover or a
    /// modified shortcut (Cmd+Ctrl+F full screen) keeps its own handling.
    private func handleTheaterKey(_ event: NSEvent) -> Bool {
        guard host.presented, NSApp.isActive else { return false }
        if let window = event.window, window !== NSApp.mainWindow { return false }
        let flags = event.modifierFlags
        guard !flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else {
            return false
        }
        switch event.keyCode {
        case 53: // Escape
            host.close()
            return true
        case 49: // Space
            guard !event.isARepeat else { return true }
            controller.togglePlayPause()
            revealControls()
            return true
        case 123: // Left arrow
            seek(by: -10)
            return true
        case 124: // Right arrow
            seek(by: 10)
            return true
        default:
            break
        }
        guard event.charactersIgnoringModifiers?.lowercased() == "f" else { return false }
        guard !event.isARepeat else { return true }
        toggleWindowFullScreen()
        return true
    }
    #endif

    private static func timeLabel(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}
