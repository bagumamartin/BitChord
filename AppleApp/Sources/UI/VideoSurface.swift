import AVFoundation
import AVKit
import Observation
import SwiftUI
import BitChordShared

/// One small place the picture can appear — the pill's thumbnail and the mini
/// player's. The picture fills the slot exactly as the cover does, cropped at
/// the sides: a whole 16:9 frame in a 40 pt square is only a strip between
/// black bars. The cover stays up until a real frame is there to replace it. A
/// thumbnail carries no controls and no text. The large surfaces use
/// [VideoCard] instead, and the full-screen player is [VideoTheaterView].
struct VideoSurface<Fallback: View>: View {
    var cornerRadius: CGFloat = 12
    @ViewBuilder var fallback: () -> Fallback

    @State private var frameReady = false
    private var video: VideoPlayback { .shared }
    private var shown: Bool { frameReady && video.frameIsCurrent }
    /// Bars inside the frame would be most of what a thumbnail shows.
    private var zoom: CGFloat { 1 / video.pictureShare }

    var body: some View {
        // The cover alone sizes the slot, so the picture can never change it.
        fallback()
            .overlay {
                // From the tap, not from the first frame: a paused player lands its
                // seek only once a layer draws it.
                if video.presents, !video.drawnLarge || video.sharesPicture, !video.pictureInPictureActive {
                    ZStack {
                        VideoLayerView(
                            player: video.player,
                            gravity: .resizeAspectFill,
                            onReadyForDisplayChange: { frameReady = $0; if $0 { video.findBars() } }
                        )
                        .scaleEffect(zoom)
                        .opacity(shown ? 1 : 0)
                        OutgoingPicture(gravity: .resizeAspectFill)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .onDisappear { frameReady = false }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(.easeInOut(duration: 0.25), value: shown)
            .animation(.easeInOut(duration: 0.25), value: video.presents)
            .modifier(VideoSurfaceRegistration())
    }
}

/// Registers a view as one of the places the picture can appear, and keeps the
/// video side's gate, clock and hooks wired while it is on screen.
///
/// Leaving is deferred to the next run-loop turn: when one surface hands the
/// picture to another, the arriving surface's appear must be counted before
/// the leaving one's disappear, or the surface count would transit zero
/// between them and the gate would stop — and restart — the video.
struct VideoSurfaceRegistration: ViewModifier {
    /// The full player, where the Video button is.
    var isPlayer = false
    @Environment(PlaybackController.self) private var controller
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("show_music_videos") private var showMusicVideos = false
    @AppStorage("video_over_cellular") private var videoOverCellular = false
    @State private var registered = false

    func body(content: Content) -> some View {
        content
            .onAppear { register() }
            .onDisappear { unregister() }
            .onChange(of: controller.current?.videoId) { _, id in
                guard registered else { return }
                VideoPlayback.shared.setTrack(id)
            }
            .onChange(of: controller.pendingAutomixPlan != nil) { _, planned in
                // The mix needs the next picture ready when it begins.
                if registered, planned { VideoPlayback.shared.prepareAhead(soon: true) }
            }
            .onChange(of: scenePhase) { _, phase in
                guard registered else { return }
                VideoPlayback.shared.setActive(phase == .active)
            }
            .onChange(of: showMusicVideos) { _, on in
                guard registered else { return }
                VideoPlayback.shared.setEnabled(on)
            }
            .onChange(of: NetworkQuality.shared.metered) { _, _ in
                VideoPlayback.shared.refreshNetworkPolicy()
            }
            .onChange(of: NetworkQuality.shared.constrained) { _, _ in
                VideoPlayback.shared.refreshNetworkPolicy()
            }
            .onChange(of: videoOverCellular) { _, _ in
                VideoPlayback.shared.refreshNetworkPolicy()
            }
            .onChange(of: VideoPlayback.shared.state) { _, state in
                guard registered, state == .failed else { return }
                VideoPlayback.shared.videoFailed()
            }
    }

    private func register() {
        guard !registered else { return }
        registered = true
        VideoPlayback.shared.configure(
            clock: VideoClock(
                position: { controller.livePosition(at: Date()) },
                isPlaying: { controller.isPlaying },
                rate: { controller.effectivePlaybackRate }
            ),
            hooks: .init(
                track: { [controller] in
                    guard let entry = controller.current else { return nil }
                    let seconds = controller.duration > 0 ? controller.duration : entry.durationSeconds
                    return (entry.title, entry.artist, seconds, entry.durationText)
                },
                mixing: { [controller] in controller.smartMixInProgress },
                next: { [controller] in
                    guard let entry = controller.upNextEntry, let videoId = entry.videoId else { return nil }
                    return (videoId, entry.title, entry.artist, entry.durationSeconds, entry.durationText)
                }
            )
        )
        VideoPlayback.shared.setActive(scenePhase == .active)
        VideoPlayback.shared.refreshNetworkPolicy()
        VideoPlayback.shared.setEnabled(showMusicVideos)
        VideoPlayback.shared.setSurfaceVisible(true, videoId: controller.current?.videoId)
        // A surface rebuilt for the new song (the bar's, keyed by it) arrives
        // before the old one leaves, and neither sees the song change.
        if controller.current != nil { VideoPlayback.shared.setTrack(controller.current?.videoId) }
        if isPlayer { VideoPlayback.shared.setPlayerOpen(true) }
    }

    private func unregister() {
        guard registered else { return }
        registered = false
        let isPlayer = isPlayer
        DispatchQueue.main.async {
            if isPlayer { VideoPlayback.shared.setPlayerOpen(false) }
            VideoPlayback.shared.setSurfaceVisible(false, videoId: nil)
        }
    }
}

#if os(iOS)
struct VideoLayerView: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect
    /// The Picture in Picture window opens from and returns to the large
    /// surfaces, never a thumbnail.
    var anchorsPictureInPicture = false
    /// Raised when the layer has a real frame to display, and again when it
    /// stops having one (a track change): surfaces fade the picture in only
    /// once a frame is actually up.
    var onReadyForDisplayChange: ((Bool) -> Void)? = nil

    func makeUIView(context: Context) -> VideoLayerHost {
        let view = VideoLayerHost()
        view.player = player
        view.gravity = gravity
        view.anchorsPictureInPicture = anchorsPictureInPicture
        view.onReadyForDisplayChange = onReadyForDisplayChange
        if anchorsPictureInPicture {
            VideoPlayback.shared.anchorPicture(to: view)
        }
        return view
    }
    func updateUIView(_ view: VideoLayerHost, context: Context) {
        view.player = player
        view.gravity = gravity
        view.anchorsPictureInPicture = anchorsPictureInPicture
        view.onReadyForDisplayChange = onReadyForDisplayChange
        if anchorsPictureInPicture {
            VideoPlayback.shared.anchorPicture(to: view)
        }
    }
}

final class VideoLayerHost: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    var anchorsPictureInPicture = false
    var onReadyForDisplayChange: ((Bool) -> Void)? {
        didSet { onReadyForDisplayChange?(playerLayer.isReadyForDisplay) }
    }
    private var readinessObservation: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        readinessObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            DispatchQueue.main.async { self?.onReadyForDisplayChange?(ready) }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var player: AVPlayer? {
        get { playerLayer.player }
        set { playerLayer.player = newValue }
    }
    var gravity: AVLayerVideoGravity {
        get { playerLayer.videoGravity }
        set { playerLayer.videoGravity = newValue }
    }
}
#else
struct VideoLayerView: NSViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect
    /// The Picture in Picture window opens from and returns to the large
    /// surfaces, never a thumbnail.
    var anchorsPictureInPicture = false
    /// Raised when the layer has a real frame to display, and again when it
    /// stops having one (a track change).
    var onReadyForDisplayChange: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> VideoLayerHost {
        let view = VideoLayerHost()
        view.player = player
        view.gravity = gravity
        view.anchorsPictureInPicture = anchorsPictureInPicture
        view.onReadyForDisplayChange = onReadyForDisplayChange
        if anchorsPictureInPicture {
            VideoPlayback.shared.anchorPicture(to: view)
        }
        return view
    }
    func updateNSView(_ view: VideoLayerHost, context: Context) {
        view.player = player
        view.gravity = gravity
        view.anchorsPictureInPicture = anchorsPictureInPicture
        view.onReadyForDisplayChange = onReadyForDisplayChange
        if anchorsPictureInPicture {
            VideoPlayback.shared.anchorPicture(to: view)
        }
    }
}

final class VideoLayerHost: NSView {
    let playerLayer = AVPlayerLayer()

    var anchorsPictureInPicture = false
    var onReadyForDisplayChange: ((Bool) -> Void)? {
        didSet { onReadyForDisplayChange?(playerLayer.isReadyForDisplay) }
    }
    private var readinessObservation: NSKeyValueObservation?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
        readinessObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            DispatchQueue.main.async { self?.onReadyForDisplayChange?(ready) }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        // A bare sublayer animates its frame by itself and would trail the slot.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    var player: AVPlayer? {
        get { playerLayer.player }
        set { playerLayer.player = newValue }
    }
    var gravity: AVLayerVideoGravity {
        get { playerLayer.videoGravity }
        set { playerLayer.videoGravity = newValue }
    }
}
#endif

// MARK: - VIDEO shelf tap entry point

extension PlaybackController {
    /// Called when a card in a dedicated VIDEO shelf is tapped. Starts the
    /// radio, opens the player, and shows this track's music video once —
    /// even when the global "Show Music Videos" switch is off — without
    /// changing that preference. The one-shot request clears on the next
    /// track change or when the switch is turned off.
    ///
    func playVideoShelfEntry(_ entry: QueueEntry, context: String? = nil, appModel: AppModel) {
        if let id = entry.videoId, context?.localizedCaseInsensitiveCompare("Listen together") == .orderedSame
            || entry.artist.localizedCaseInsensitiveContains(" watching") {
            PlayerBridge.shared.hintLiveStation(videoId: id)
        }
        // Establish the loading gate before a repeated tap can mount a
        // prepared video for the previously selected station.
        playRadio(entry, context: context)
        VideoPlayback.shared.requestAutoVideo(for: entry.videoId)
        appModel.nowPlayingPresented = true
    }
}
