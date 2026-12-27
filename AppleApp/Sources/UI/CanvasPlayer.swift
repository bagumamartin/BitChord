import SwiftUI
import AVFoundation
import CoreImage
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// One silent, looping decoder per visible cover. Playback follows visibility
/// and the song's transport state, matching upstream CanvasArtworkPlayer.
///
/// Visual handover: the view keeps whatever clip is on screen until the next
/// one has decoded its first frame, then crossfades (~250 ms). On a track
/// change (identity token change) the old clip fades out to the static
/// artwork underneath instead of flashing, and a previous track's canvas is
/// never kept on screen for the new track. Reduce Motion and Low Power Mode
/// suppress the canvas entirely so the static artwork shows.
struct CanvasPlayer: View {
    let url: URL?
    var fallbackURL: URL? = nil
    /// Identity of the track the canvas was resolved for. Compared against
    /// the presented clip's token so a previous track's canvas is never
    /// shown for a new track.
    var identityToken: String? = nil
    var isPlaying: Bool = true // Kept for existing sleeve/album call sites.
    var fitPortrait = false
    var sampleFrames = false
    var onAspect: (CGFloat) -> Void = { _ in }
    var onRendered: (Bool) -> Void = { _ in }
    var onFrame: (Data) -> Void = { _ in }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var layers: [CanvasLayerState] = []

    /// One clip candidate: the URL plus the track identity it belongs to.
    private struct CanvasSlot: Equatable {
        let url: URL
        let fallback: URL?
        let token: String?
    }

    /// One decoder layer. The stable id lets SwiftUI keep the platform view
    /// (and its loaded player) alive across fades and removals of its
    /// siblings.
    private struct CanvasLayerState: Identifiable, Equatable {
        let id: UUID
        var slot: CanvasSlot
        var opacity: Double
        /// True once the layer has decoded its first frame and been promoted
        /// to the visible clip.
        var presented: Bool
    }

    private static let handoverDuration = 0.25

    private var motionAllowed: Bool { !reduceMotion && !lowPower }

    private var desired: CanvasSlot? {
        guard motionAllowed, let url else { return nil }
        return CanvasSlot(url: url, fallback: fallbackURL, token: identityToken)
    }

    private var active: Bool { visible && scenePhase == .active && isPlaying }

    var body: some View {
        ZStack {
            ForEach(layers) { layerState in
                layer(for: layerState)
                    .opacity(layerState.opacity)
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            visible = true
            reconcile()
        }
        .onDisappear {
            visible = false
            layers = []
        }
        .onChange(of: desired) { reconcile() }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    @ViewBuilder
    private func layer(for layerState: CanvasLayerState) -> some View {
        let slot = layerState.slot
        let isPresented = layerState.presented
        CanvasPlayerLayer(configuration: CanvasConfiguration(
            url: slot.url, fallback: slot.fallback,
            active: active,
            fitPortrait: fitPortrait, sampleFrames: sampleFrames,
            onAspect: { value in if isPresented { onAspect(value) } },
            onRendered: { rendered in
                if isPresented {
                    onRendered(rendered)
                } else if rendered {
                    // Hop off the view-update cycle before mutating state;
                    // the decoder can report readiness from a layout pass.
                    DispatchQueue.main.async { promote(layerID: layerState.id) }
                }
            },
            onFrame: { data in if isPresented { onFrame(data) } }
        ))
    }

    /// Reconciles the layer stack with the currently desired clip. Called on
    /// appear and whenever the desired slot changes.
    private func reconcile() {
        guard let wanted = desired else {
            // Canvas removed (lookup miss, Reduce Motion, Low Power): fade
            // the current clip out to the static artwork rather than flash.
            removeAllIncoming()
            for layerState in layers where layerState.presented {
                fadeOutLayer(layerState.id)
            }
            return
        }
        if let index = layers.firstIndex(where: { $0.slot == wanted && $0.presented }) {
            // Already showing this exact clip; drop any stale incoming layer.
            removeAllIncoming()
            if layers[index].opacity == 0 {
                withAnimation(.easeInOut(duration: Self.handoverDuration)) {
                    setOpacity(of: layers[index].id, to: 1)
                }
            }
            return
        }
        if layers.contains(where: { $0.slot == wanted && !$0.presented }) {
            // Already loading this clip; wait for its first frame.
            return
        }
        if let presented = layers.first(where: { $0.presented }) {
            if presented.slot.token != wanted.token {
                // New track: never keep the previous track's canvas on screen
                // for it. Fade the old clip out to the static artwork; the
                // new one loads hidden and comes in on its own first frame.
                fadeOutLayer(presented.id)
            }
            // Same track, new rendition: the current clip keeps playing until
            // the new one has decoded its first frame (crossfade on promote).
        } else {
            // Nothing visible: any stale incoming layer is for an old clip.
            removeAllIncoming()
        }
        layers.append(CanvasLayerState(id: UUID(), slot: wanted, opacity: 0, presented: false))
    }

    /// Promotes a hidden layer once its decoder reports a rendered first
    /// frame. Guards on the slot still being the desired one so a stale
    /// decoder callback can never put an old track's canvas on screen.
    private func promote(layerID: UUID) {
        guard let index = layers.firstIndex(where: { $0.id == layerID }),
              layers[index].slot == desired, !layers[index].presented else { return }
        if let outgoing = layers.first(where: { $0.presented && $0.id != layerID }) {
            // Crossfade: the outgoing clip stays visible until now, then both
            // fade over ~250 ms.
            let outgoingID = outgoing.id
            withAnimation(.easeInOut(duration: Self.handoverDuration)) {
                setOpacity(of: outgoingID, to: 0)
                setOpacity(of: layerID, to: 1)
                markPresented(layerID)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.handoverDuration + 0.05) {
                removeLayer(outgoingID)
            }
        } else {
            // First clip on screen: mark it presented at zero opacity, then
            // fade in on the next runloop so the transition animates from the
            // static artwork underneath.
            markPresented(layerID)
            DispatchQueue.main.async {
                guard self.layers.contains(where: { $0.id == layerID && $0.presented }) else { return }
                withAnimation(.easeInOut(duration: Self.handoverDuration)) {
                    self.setOpacity(of: layerID, to: 1)
                }
            }
        }
        onRendered(true)
    }

    private func fadeOutLayer(_ id: UUID) {
        withAnimation(.easeInOut(duration: Self.handoverDuration)) { setOpacity(of: id, to: 0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handoverDuration + 0.05) {
            // Only remove the layer if nothing raised its opacity again in
            // the meantime (e.g. the same clip became desired once more).
            guard let index = self.layers.firstIndex(where: { $0.id == id }),
                  self.layers[index].opacity == 0 else { return }
            self.layers.remove(at: index)
            self.onRendered(false)
        }
    }

    private func setOpacity(of id: UUID, to value: Double) {
        guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
        layers[index].opacity = value
    }

    private func markPresented(_ id: UUID) {
        guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
        layers[index].presented = true
    }

    private func removeLayer(_ id: UUID) {
        layers.removeAll(where: { $0.id == id })
    }

    private func removeAllIncoming() {
        layers.removeAll(where: { !$0.presented })
    }
}

private struct CanvasConfiguration {
    let url: URL
    let fallback: URL?
    let active: Bool
    let fitPortrait: Bool
    let sampleFrames: Bool
    let onAspect: (CGFloat) -> Void
    let onRendered: (Bool) -> Void
    let onFrame: (Data) -> Void
}

#if os(macOS)
private struct CanvasPlayerLayer: NSViewRepresentable {
    var configuration: CanvasConfiguration
    func makeNSView(context: Context) -> CanvasVideoView {
        let view = CanvasVideoView(frame: .zero)
        view.configure(configuration)
        return view
    }
    func updateNSView(_ view: CanvasVideoView, context: Context) { view.configure(configuration) }
    static func dismantleNSView(_ view: CanvasVideoView, coordinator: ()) { view.teardown() }
}
typealias PlatformCanvasView = NSView
#else
private struct CanvasPlayerLayer: UIViewRepresentable {
    var configuration: CanvasConfiguration
    func makeUIView(context: Context) -> CanvasVideoView {
        let view = CanvasVideoView(frame: .zero)
        view.configure(configuration)
        return view
    }
    func updateUIView(_ view: CanvasVideoView, context: Context) { view.configure(configuration) }
    static func dismantleUIView(_ view: CanvasVideoView, coordinator: ()) { view.teardown() }
}
typealias PlatformCanvasView = UIView
#endif

final class CanvasVideoView: PlatformCanvasView {
    // AVQueuePlayer so progressive MP4s can loop gaplessly through
    // AVPlayerLooper; HLS keeps a single item and seeks back to zero.
    private let player = AVQueuePlayer()
    private let playerLayer = AVPlayerLayer()
    private var looper: AVPlayerLooper?
    private var configuration: CanvasConfiguration?
    private var currentURL: URL?
    private var cachedRemoteRetryURL: URL?
    private var generation = 0
    private struct PendingLoad {
        let url: URL
        let isHLS: Bool
        let invalidateCachedFile: Bool
        let cachedRemoteRetryURL: URL?
    }
    private var pendingLoad: PendingLoad?
    private var activeLoad: PendingLoad?
    private var cacheTask: Task<Void, Never>?
    private var triedFallback = false
    private var triedCachedRemoteRetry = false
    private var currentItemObserver: NSKeyValueObservation?
    private var observedItem: AVPlayerItem?
    private var sizeObserver: NSKeyValueObservation?
    private var statusObserver: NSKeyValueObservation?
    private var readyObserver: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failedObserver: NSObjectProtocol?
    private var frameTimer: Timer?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var videoOutputItem: AVPlayerItem?
    private var clipAspect: CGFloat = 0
    private var ready = false
    private var sampling = false
    private var lastSampleTime = -Double.infinity

    override init(frame: CGRect) {
        super.init(frame: frame)
        installLayer()
        player.isMuted = true
        player.volume = 0
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        playerLayer.player = player
        playerLayer.opacity = 0
        // Readiness belongs to the layer, not the item: loop iterations swap
        // the current item, and the first decoded frame is what matters.
        readyObserver = playerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem != nil else { return }
                self.layoutVideo()
                self.revealIfReady()
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    fileprivate func configure(_ value: CanvasConfiguration) {
        let wasActive = configuration?.active ?? false
        let sourceChanged = currentURL != value.url || configuration?.fallback != value.fallback
        configuration = value
        if sourceChanged {
            currentURL = value.url
            generation += 1
            cacheTask?.cancel()
            cacheTask = nil
            activeLoad = nil
            triedFallback = false
            triedCachedRemoteRetry = false
            cachedRemoteRetryURL = nil
            clearItem()
            value.onRendered(false)
            value.onAspect(0)
            pendingLoad = PendingLoad(
                url: value.url, isHLS: Self.isHLSURL(value.url),
                invalidateCachedFile: false, cachedRemoteRetryURL: nil
            )
        }
        if wasActive && !value.active {
            cacheTask?.cancel()
            cacheTask = nil
            if player.currentItem == nil, let activeLoad {
                pendingLoad = activeLoad
            }
            activeLoad = nil
        }
        layoutVideo()
        if let item = player.currentItem { updateVideoOutput(for: item) }
        if value.active {
            if pendingLoad != nil { startPendingLoad() }
            if !wasActive { lastSampleTime = -.infinity }
            if player.currentItem != nil, player.timeControlStatus == .paused {
                player.play()
            }
            if value.sampleFrames { startFrameTimer() } else { stopFrameTimer() }
        } else {
            if player.timeControlStatus != .paused {
                player.pause()
            }
            stopFrameTimer()
        }
    }

    func teardown() {
        generation += 1
        cacheTask?.cancel()
        cacheTask = nil
        pendingLoad = nil
        activeLoad = nil
        frameTimer?.invalidate()
        frameTimer = nil
        readyObserver = nil
        clearItem()
        currentURL = nil
        cachedRemoteRetryURL = nil
        configuration = nil
    }

    private func clearItem() {
        detachItemObservers()
        currentItemObserver = nil
        // Stop the looper before emptying the queue, or it would re-insert
        // copies of the template item.
        looper?.disableLooping()
        looper = nil
        player.pause()
        player.removeAllItems()
        videoOutput = nil
        videoOutputItem = nil
        playerLayer.opacity = 0
        clipAspect = 0
        ready = false
        lastSampleTime = -.infinity
    }

    private func detachItemObservers() {
        sizeObserver = nil
        statusObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failedObserver { NotificationCenter.default.removeObserver(failedObserver) }
        endObserver = nil
        failedObserver = nil
        observedItem = nil
    }

    private func mount(_ load: PendingLoad, localURL: URL, retryURL: URL?) {
        self.cachedRemoteRetryURL = retryURL
        clearItem()
        let item = AVPlayerItem(asset: CanvasMediaRequest.asset(localURL))
        if load.isHLS {
            // HLS cannot loop gaplessly through AVPlayerLooper (segment
            // boundaries), so it keeps a single item and seeks back to zero
            // when the playlist ends (see the end observer below).
            looper = nil
            player.replaceCurrentItem(with: item)
        } else {
            // Progressive MP4: AVPlayerLooper re-queues copies of the
            // template item for a gapless loop. The looper swaps the current
            // item on every iteration, so item observers follow
            // player.currentItem rather than one fixed item.
            looper = AVPlayerLooper(player: player, templateItem: item)
        }
        observeCurrentItem()
        if configuration?.active == true {
            player.play()
            if configuration?.sampleFrames == true { startFrameTimer() }
        }
    }

    /// Attaches per-item observers to whatever item is currently playing and
    /// re-attaches them every time the looper swaps in a fresh copy.
    private func observeCurrentItem() {
        currentItemObserver = player.observe(\.currentItem, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.attachItemObservers(to: player.currentItem)
            }
        }
    }

    private func attachItemObservers(to item: AVPlayerItem?) {
        guard item !== observedItem else { return }
        detachItemObservers()
        guard let item else { return }
        observedItem = item
        updateVideoOutput(for: item)
        sizeObserver = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item, size.height > 0 else { return }
                self.clipAspect = size.width / size.height
                self.configuration?.onAspect(self.clipAspect)
                self.layoutVideo()
            }
        }
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor [weak self] in
                guard self?.player.currentItem === item else { return }
                self?.useFallback()
            }
        }
        // Seek-to-zero looping is only for HLS; with a looper installed the
        // end-of-item notification is the looper's cue, not ours.
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item, self.looper == nil else { return }
                self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.player.currentItem === item else { return }
                        if self.configuration?.active == true { self.player.play() }
                    }
                }
            }
        }
        failedObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard self?.player.currentItem === item else { return }
                self?.useFallback()
            }
        }
    }

    private func startPendingLoad() {
        guard configuration?.active == true, let pendingLoad else { return }
        self.pendingLoad = nil
        activeLoad = pendingLoad
        cacheTask?.cancel()
        let requestGeneration = generation
        let load = pendingLoad
        cacheTask = Task { [weak self] in
            if load.invalidateCachedFile {
                await CanvasFileCache.shared.invalidate(load.url)
            }
            let local = load.url.isFileURL
                ? load.url
                : await CanvasFileCache.shared.cachedFile(for: load.url)
            guard !Task.isCancelled, let self,
                  self.generation == requestGeneration, self.configuration?.active == true else { return }
            self.cacheTask = nil
            self.activeLoad = nil
            let retryURL = load.cachedRemoteRetryURL ?? (local == load.url ? nil : load.url)
            self.mount(load, localURL: local, retryURL: retryURL)
        }
    }

    private static func isHLSURL(_ url: URL) -> Bool {
        ["m3u", "m3u8"].contains(url.pathExtension.lowercased())
    }

    private func stopFrameTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    private func useFallback() {
        let error = player.currentItem?.error?.localizedDescription ?? "unknown playback error"
        NSLog("[BitChord] animated artwork video failed at %@: %@",
              currentURL?.host ?? "local cache", error)
        configuration?.onRendered(false)
        playerLayer.opacity = 0
        if !triedCachedRemoteRetry, let remote = cachedRemoteRetryURL {
            triedCachedRemoteRetry = true
            NSLog("[BitChord] downloading animated artwork again from %@ after cached playback failed",
                  remote.host ?? "remote host")
            // Some clip hosts ignore Range requests. AVPlayer cannot stream
            // their MP4s, but it can decode a complete cached download.
            generation += 1
            clearItem()
            pendingLoad = PendingLoad(
                url: remote, isHLS: Self.isHLSURL(remote),
                invalidateCachedFile: true, cachedRemoteRetryURL: nil
            )
            startPendingLoad()
            return
        }
        guard !triedFallback, let fallback = configuration?.fallback else {
            player.pause()
            return
        }
        triedFallback = true
        triedCachedRemoteRetry = false
        generation += 1
        clearItem()
        pendingLoad = PendingLoad(
            url: fallback, isHLS: Self.isHLSURL(fallback),
            invalidateCachedFile: false, cachedRemoteRetryURL: nil
        )
        startPendingLoad()
    }

    private func revealIfReady() {
        guard playerLayer.isReadyForDisplay, clipAspect > 0, bounds.width > 0, bounds.height > 0 else { return }
        guard !ready else { return }
        ready = true
        configuration?.onRendered(true)
        PlaybackDebugLog.shared.record("cover: animated artwork showing")
        // The wrapper view owns the visual fade (crossfade/handover), so the
        // layer itself appears without its own animation.
        playerLayer.opacity = 1
    }

    private func startFrameTimer() {
        guard frameTimer == nil, configuration?.sampleFrames == true else { return }
        // Sampling is throttled to once every 3 s; checking at 1 Hz with
        // generous tolerance avoids 4×/s main-actor wakeups while playing.
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.sampleFrameIfNeeded() }
        }
        timer.tolerance = 0.25
        frameTimer = timer
    }

    private func sampleFrameIfNeeded() {
        guard ready, configuration?.active == true, configuration?.sampleFrames == true,
              !sampling, CACurrentMediaTime() - lastSampleTime >= 3,
              let output = videoOutput else { return }
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: time),
              let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        sampling = true
        lastSampleTime = CACurrentMediaTime()
        let requestedGeneration = generation
        Task { [weak self] in
            let data = await Task.detached(priority: .utility) { CanvasFrameRenderer.render(buffer) }.value
            guard let self else { return }
            self.sampling = false
            guard self.generation == requestedGeneration, let data else { return }
            self.configuration?.onFrame(data)
        }
    }

    private func updateVideoOutput(for item: AVPlayerItem) {
        if configuration?.sampleFrames == true {
            // The looper swaps items on every iteration; move the output to
            // the item actually playing instead of keeping a stale one.
            guard videoOutputItem !== item else { return }
            if let output = videoOutput, let previous = videoOutputItem {
                previous.remove(output)
            }
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            item.add(output)
            videoOutput = output
            videoOutputItem = item
        } else if let output = videoOutput, let previous = videoOutputItem {
            previous.remove(output)
            videoOutput = nil
            videoOutputItem = nil
        }
    }

    private func layoutVideo() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if configuration?.fitPortrait == true, clipAspect > 0, clipAspect < 1 {
            let size = PlayerLayout.containedCanvasSize(bounds: bounds.size, aspect: clipAspect)
            playerLayer.videoGravity = .resizeAspect
            playerLayer.frame = CGRect(x: (bounds.width - size.width) / 2, y: 0, width: size.width, height: size.height)
        } else {
            playerLayer.videoGravity = .resizeAspectFill
            playerLayer.frame = bounds
        }
        CATransaction.commit()
    }

    #if os(macOS)
    private func installLayer() {
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(playerLayer)
    }
    override func layout() { super.layout(); layoutVideo(); revealIfReady() }
    #else
    private func installLayer() {
        clipsToBounds = true
        backgroundColor = .clear
        layer.addSublayer(playerLayer)
    }
    override func layoutSubviews() { super.layoutSubviews(); layoutVideo(); revealIfReady() }
    #endif
}

private enum CanvasFrameRenderer {
    static let context = CIContext(options: [.cacheIntermediates: false])
    static func render(_ buffer: CVPixelBuffer) -> Data? {
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 120 / max(image.extent.width, image.extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return context.jpegRepresentation(of: small, colorSpace: colorSpace, options: [:])
    }
}
