import AVFoundation
import AVKit
import CoreGraphics
import CoreMedia
import Metal
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The Picture in Picture window, drawn here rather than borrowed from a player.
///
/// A window that shows a video player's own layer closes, or goes black, with
/// that player: at the next song, or at one without a video. This one is a
/// layer of its own, fed a frame at a time: the music video, the cover where
/// there is none, and the mix from one to the other, with the same styles the
/// player uses. It keeps the shape it opened with, so nothing moves on screen.
///
/// The Mac's window is the app's own: see ``MacPictureWindow``.
///
/// iOS allows no GPU work in the background, which is where the window mostly
/// lives there. Those frames are drawn on the processor, small, with the closest
/// plain movement to each style.
@MainActor
final class PictureInPictureStage: NSObject {
    /// What the window follows and controls.
    struct Hooks {
        var started: () -> Void
        var stopped: () -> Void
        var failed: (String) -> Void
        var restore: () async -> Void
    }

    private enum Key: Equatable {
        case video(ObjectIdentifier), cover(String)
    }

    private struct Picture {
        let key: Key
        let song: String
        let source: any VisualMixSource
    }

    private struct Change {
        let to: Picture
        let style: VisualMixStyle
        let timing: VisualMixTiming
        let seed: UInt32
        /// Nil for a plain dissolve, which has no blend to follow.
        var clock: VisualMixClock?
        let began: CFTimeInterval
        /// Where the blend was when this picture was ready.
        var from: Double?
    }

    private(set) var active = false
    private let hooks: Hooks
    #if os(iOS)
    /// The layer belongs to a view: the system looks for the scene through it,
    /// and refuses to open the window for a bare layer.
    private final class Holder: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    }
    private let holder = Holder()
    private var layer: AVSampleBufferDisplayLayer { holder.layer as! AVSampleBufferDisplayLayer }
    private var pip: AVPictureInPictureController?
    #else
    private let layer = AVSampleBufferDisplayLayer()
    private var window: MacPictureWindow?
    #endif
    private var timer: DispatchSourceTimer?
    private weak var anchor: PlatformView?
    private var starting: Task<Void, Never>?

    private var canvas = (width: 1280, height: 720)
    private var pool: CVPixelBufferPool?
    private var format: CMVideoFormatDescription?

    private var shown: Picture?
    private var change: Change?
    private var covers: [String: CoverPicture] = [:]
    private var backdrops: [String: CGImage] = [:]
    private var backdropTextures: [String: MTLTexture] = [:]
    private var loading: Set<String> = []
    private var songSince: CFTimeInterval = 0
    private var song: String?
    private var plannedFor: String?
    private var drawnAt: CFTimeInterval = 0
    private var reported: (playing: Bool, duration: Double) = (false, 0)
    private var framesDrawn = 0, framesFailed = 0
    /// Frames the GPU still owes; more than a couple means it is not keeping up.
    private var inFlight = 0

    private var controller: PlaybackController { AppServices.shared.controller }
    private var video: VideoPlayback { .shared }

    init(hooks: Hooks) {
        self.hooks = hooks
        super.init()
        #if os(iOS)
        holder.isUserInteractionEnabled = false
        #endif
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    }

    // MARK: - Opening and closing

    /// Opens over the picture in `anchor`, in that picture's shape.
    func start(from anchor: PlatformView?, aspect: Double) {
        guard !active, starting == nil else { return }
        self.anchor = anchor
        let shape = min(max(aspect, 1), 2.4)
        #if os(iOS)
        let area = 854.0 * 480
        #else
        let area = 1280.0 * 720
        #endif
        let width = Int((area * shape).squareRoot() / 2) * 2
        canvas = (width, Int(Double(width) / shape / 2) * 2)
        makePool()
        #if os(iOS)
        // The layer has to be in a window for the system to lift it out of; the
        // window itself never leaves the screen the way a page does.
        guard place() else { hooks.failed("no window"); return }
        #endif
        clear()
        setTimebase()
        #if os(iOS)
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        self.pip = pip
        #endif
        run()
        starting = Task { [weak self] in
            // The system calls it possible before there is a frame on the layer,
            // and sizing the window for a layer without one crashes the app.
            let deadline = ContinuousClock.now + .seconds(3)
            while self?.ready == false, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard let self, !Task.isCancelled else { return }
            self.starting = nil
            guard self.ready else {
                self.hooks.failed("not possible, \(self.framesDrawn) frames")
                self.finish()
                return
            }
            #if os(iOS)
            pip.startPictureInPicture()
            #else
            self.openWindow()
            #endif
        }
    }

    private var ready: Bool {
        #if os(iOS)
        framesDrawn > 1 && pip?.isPictureInPicturePossible == true
        #else
        framesDrawn > 0
        #endif
    }

    func stop() {
        starting?.cancel()
        starting = nil
        guard active else { finish(); return }
        #if os(iOS)
        pip?.stopPictureInPicture()
        #else
        // Back into the picture, wherever that is by now.
        anchor = video.pictureAnchor ?? anchor
        closeWindow(into: anchorOnScreen)
        #endif
    }

    #if os(macOS)
    private var anchorOnScreen: CGRect? {
        guard let anchor, let window = anchor.window, window.isVisible, !window.isMiniaturized,
              anchor.bounds.width > 1, anchor.bounds.height > 1 else { return nil }
        return window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
    }

    private func openWindow() {
        let window = MacPictureWindow(
            picture: layer, aspect: CGFloat(canvas.width) / CGFloat(canvas.height),
            close: { [weak self] in self?.closeWindow(into: nil) },
            goBack: { [weak self] in
                self?.report("going back to the app")
                self?.video.returnFromPictureInPicture()
            },
            resized: { [weak self] height in self?.video.pictureDrawn(height: height) }
        )
        self.window = window
        active = true
        let source = anchorOnScreen, screen = anchor?.window?.screen
        report("opened")
        hooks.started()
        window.open(from: source, on: screen)
    }

    private func closeWindow(into target: CGRect?) {
        guard active, let window else { return }
        active = false
        window.close(into: target) { [weak self] in
            guard let self else { return }
            report("closed")
            finish()
            hooks.stopped()
        }
    }
    #endif

    private func finish() {
        timer?.cancel()
        timer = nil
        clear()
        #if os(iOS)
        pip?.delegate = nil
        pip = nil
        #else
        window?.remove()
        window = nil
        #endif
        #if os(iOS)
        holder.removeFromSuperview()
        #else
        layer.removeFromSuperlayer()
        #endif
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        layer.controlTimebase = nil
    }

    private func clear() {
        shown?.source.finish()
        change?.to.source.finish()
        shown = nil
        change = nil
        for cover in covers.values { cover.finish() }
        covers = [:]
        backdrops = [:]
        backdropTextures = [:]
        loading = []
        song = nil
        plannedFor = nil
        framesDrawn = 0
        framesFailed = 0
        inFlight = 0
    }

    #if os(iOS)
    /// Puts the layer under everything in the window, where the picture is.
    @discardableResult
    private func place() -> Bool {
        let window = anchor?.window ?? UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        guard let window else { return false }
        let frame = anchor.flatMap { $0.window == nil ? nil : $0.convert($0.bounds, to: window) }
        UIView.performWithoutAnimation {
            if holder.superview !== window { window.insertSubview(holder, at: 0) }
            if let frame, frame.width > 1, frame.height > 1 { holder.frame = frame }
            else if holder.frame.width < 2 { holder.frame = CGRect(x: 0, y: 0, width: 320, height: 180) }
        }
        return true
    }
    #endif

    private func setTimebase() {
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
        layer.controlTimebase = timebase
        reported = (!controller.isPlaying, -1)
        reportPlayback()
    }

    // MARK: - Each frame

    /// A timer, not a display link: a link stops with the app's own screen.
    private func run() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0 / 30, leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.activate()
        self.timer = timer
    }

    private func tick() {
        let now = CACurrentMediaTime()
        followSong(now)
        reportPlayback()
        guard let entry = controller.current else { return }
        if let target = target(for: entry, now: now) { begin(target, now: now) }
        advance(now)
        guard let shown else { return }
        moveCover(of: entry)
        // A still cover only needs drawing now and then.
        var still = change == nil && !shown.source.isVideo
        if let cover = shown.source as? CoverPicture, cover.moves, controller.isPlaying { still = false }
        if shown.source.isVideo, change == nil, !controller.isPlaying { still = true }
        guard !still || now - drawnAt >= 0.5 else { return }
        drawnAt = now
        draw(shown, now: now)
    }

    /// The song's animated artwork, where the player would show it moving too.
    private func moveCover(of entry: QueueEntry) {
        let picture = change?.to ?? shown
        guard picture?.song == entry.id, let cover = picture?.source as? CoverPicture else { return }
        let url = controller.canvasSquareURL ?? controller.canvasURL
        cover.move(motionAllowed ? url : nil, playing: controller.isPlaying)
    }

    private var motionAllowed: Bool {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        #if os(iOS)
        return !UIAccessibility.isReduceMotionEnabled
        #else
        return !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
    }

    /// In the background nothing on screen says the song changed.
    private func followSong(_ now: CFTimeInterval) {
        let entry = controller.current
        if song != entry?.id {
            song = entry?.id
            songSince = now
            plannedFor = nil
            if video.trackedId != entry?.videoId { video.setTrack(entry?.videoId) }
            let keep = Set([entry?.id, shown?.song, change?.to.song, controller.upNextEntry?.id].compactMap { $0 })
            for (id, cover) in covers where !keep.contains(id) { cover.finish() }
            covers = covers.filter { keep.contains($0.key) }
            backdrops = backdrops.filter { keep.contains($0.key) }
            backdropTextures = backdropTextures.filter { keep.contains($0.key) }
            if framesFailed > 0 { report("song changed") }
        }
        if let entry { load(entry) }
        if controller.pendingAutomixPlan != nil, let next = controller.upNextEntry, plannedFor != next.id {
            plannedFor = next.id
            load(next)
            video.prepareAhead(soon: true)
        }
    }

    /// The picture this song should be showing, once it has one to show.
    private func target(for entry: QueueEntry, now: CFTimeInterval) -> Picture? {
        let current = change?.to ?? shown
        if video.showsVideo, let item = video.player.currentItem {
            let key = Key.video(ObjectIdentifier(item))
            if current?.key == key { return nil }
            // A blend that settled on the cover runs out before the video comes.
            if change != nil, current?.song == entry.id { return nil }
            let source = pendingVideo?.key == key ? pendingVideo!.source : {
                pendingVideo?.source.finish()
                return VideoPlayerSource(item: item, aspect: video.side?.aspectRatio ?? 16.0 / 9, share: video.pictureShare)
            }()
            let picture = Picture(key: key, song: entry.id, source: source)
            pendingVideo = picture
            guard source.image(for: now) != nil else { return nil }
            pendingVideo = nil
            return picture
        }
        let key = Key.cover(entry.id)
        guard current?.key != key, let cover = covers[entry.id] else { return nil }
        // A video on its way is waited for: through part of a blend, or for a
        // few seconds. The last picture stays up meanwhile.
        if shown != nil, video.expectsPicture {
            if current?.song == entry.id { return nil }
            let progress = controller.smartMixInProgress ? controller.mixBeat()?.progress : nil
            if let progress { if progress < 0.5 { return nil } }
            else if now - songSince < 4 { return nil }
        }
        return Picture(key: key, song: entry.id, source: cover)
    }
    private var pendingVideo: Picture?

    private func begin(_ next: Picture, now: CFTimeInterval) {
        progress = 0
        guard let from = shown else { shown = next; return }
        // The picture it was changing to becomes the one it changes from.
        if let change { from.source.finish(); shown = change.to }
        let songChanged = shown?.song != next.song
        let session = controller.mixViewSession
        if songChanged, controller.smartMixInProgress, let plan = session.runningPlan,
           let style = VisualMixCoordinator.style(for: plan, from: shown?.song ?? "", to: next.song) {
            video.coverOutgoingDeck()
            change = Change(
                to: next, style: style,
                timing: VisualMixTiming(bassSwapFraction: plan.bassSwap ? plan.bassSwapFraction : nil),
                seed: VisualMixDirector.hash(from.song + next.song), clock: VisualMixClock(), began: now
            )
            report("mix \(style) from \(shown?.source.isVideo == true ? "video" : "cover") to \(next.source.isVideo ? "video" : "cover")")
        } else {
            change = Change(to: next, style: .lumaDissolve, timing: VisualMixTiming(), seed: 0, began: now)
            report("\(songChanged ? "next song" : "same song"): \(next.source.isVideo ? "video" : "cover")")
        }
    }

    private var progress = 0.0

    private func advance(_ now: CFTimeInterval) {
        guard var change else { progress = 0; return }
        if change.clock != nil {
            let raw = change.clock!.progress(
                now: now, timing: change.timing, style: change.style,
                mixBeat: { [controller] in controller.mixBeat() }, blendProgress: { nil }
            )
            let from = change.from ?? min(raw, 0.9)
            change.from = from
            // The engine lets go as the blend ends, or when it is skipped:
            // whatever is left of the picture's change is finished off.
            let over = !controller.smartMixInProgress && now - change.began > 1
            progress = over ? min(1, progress + 0.07) : max(progress, (raw - from) / (1 - from))
            if now - change.began > 45 { progress = 1 }
        } else {
            let t = min(1, (now - change.began) / 0.5)
            progress = t * t * (3 - 2 * t)
        }
        self.change = change
        guard progress >= 0.999 else { return }
        shown?.source.finish()
        shown = change.to
        self.change = nil
        progress = 0
        video.endOutgoingDeck()
    }

    // MARK: - Drawing

    private var gpuAllowed: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState != .background
        #else
        true
        #endif
    }

    private func draw(_ from: Picture, now: CFTimeInterval) {
        guard let pool else { return }
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let buffer = made else { framesFailed += 1; return }
        if gpuAllowed, let renderer = VisualMixRenderer.shared, renderer.isReady {
            guard inFlight < 3 else { return }
            drawOnGPU(from, into: buffer, renderer: renderer, now: now)
        } else {
            drawOnCPU(from, into: buffer, now: now)
            show(buffer)
        }
    }

    /// Side margin of a picture as a share of the window's width; negative
    /// fills it, which a picture close to the window's shape does.
    private func inset(_ source: any VisualMixSource) -> Double {
        let stage = Double(canvas.width) / Double(canvas.height)
        if source.isVideo {
            return abs(source.aspect / stage - 1) < 0.08 ? -1 : 0
        }
        return max(0, (1 - 0.84 / stage) / 2)
    }

    private func drawOnGPU(_ from: Picture, into buffer: CVPixelBuffer, renderer: VisualMixRenderer, now: CFTimeInterval) {
        guard let target = renderer.texture(from: buffer),
              let old = from.source.texture(for: now, renderer: renderer) else { return }
        let next = change?.to
        let new = next?.source.texture(for: now, renderer: renderer)
        let to = new == nil ? from : (next ?? from)
        var u = VisualMixUniforms()
        u.stageWidth = Float(canvas.width)
        u.stageHeight = Float(canvas.height)
        // Behind: each song's cover, blurred. Dissolves with whatever is above.
        if let behind = backdrop(from.song, renderer: renderer) ?? backdrop(to.song, renderer: renderer) {
            u.style = UInt32(VisualMixStyle.lumaDissolve.rawValue)
            u.progress = new == nil ? 0 : Float(progress)
            u.outgoingInset = -1
            u.incomingInset = -1
            u.outgoingAspect = u.stageWidth / u.stageHeight
            u.incomingAspect = u.outgoingAspect
            _ = renderer.render(outgoing: behind, incoming: backdrop(to.song, renderer: renderer) ?? behind, uniforms: u, into: target)
        }
        u.style = UInt32((change?.style ?? .lumaDissolve).rawValue)
        u.progress = new == nil ? 0 : Float(progress)
        u.seed = change?.seed ?? 0
        u.outgoingAspect = Float(from.source.aspect)
        u.incomingAspect = Float(to.source.aspect)
        u.outgoingInset = Float(inset(from.source))
        u.incomingInset = Float(inset(to.source))
        u.outgoingRadius = from.source.isVideo ? 0 : Float(canvas.height) * 0.03
        u.incomingRadius = to.source.isVideo ? 0 : Float(canvas.height) * 0.03
        u.time = Float(now - (change?.began ?? now))
        inFlight += 1
        let drawn = renderer.render(outgoing: old, incoming: new ?? old, uniforms: u, into: target, over: true) { [weak self] ok in
            Task { @MainActor in
                guard let self else { return }
                self.inFlight = max(0, self.inFlight - 1)
                if ok { self.show(buffer) } else { self.framesFailed += 1 }
            }
        }
        if !drawn { inFlight = max(0, inFlight - 1) }
    }

    private func backdrop(_ song: String, renderer: VisualMixRenderer) -> MTLTexture? {
        if let made = backdropTextures[song] { return made }
        guard let image = backdrops[song], let texture = renderer.texture(from: image) else { return nil }
        backdropTextures[song] = texture
        return texture
    }

    private func drawOnCPU(_ from: Picture, into buffer: CVPixelBuffer, now: CFTimeInterval) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: canvas.width, height: canvas.height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }
        context.interpolationQuality = .low
        let whole = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height)
        context.setFillColor(gray: 0.05, alpha: 1)
        context.fill(whole)
        if let behind = backdrops[from.song] { context.draw(behind, in: whole) }
        let new = change?.to.source.image(for: now)
        if let to = change?.to, new != nil, let behind = backdrops[to.song] {
            context.setAlpha(progress)
            context.draw(behind, in: whole)
            context.setAlpha(1)
        }
        let p = CGFloat(new == nil ? 0 : progress), size = whole.size
        guard let old = from.source.image(for: now) else { return }
        guard let to = change?.to, let new, let style = change?.style else {
            put(old, from.source, in: context, whole: whole)
            return
        }
        switch style {
        case .push, .tapeStop:
            context.saveGState()
            context.translateBy(x: -size.width * p, y: 0)
            put(old, from.source, in: context, whole: whole)
            context.translateBy(x: size.width, y: 0)
            put(new, to.source, in: context, whole: whole)
            context.restoreGState()
        case .lightWipe, .colourSweep, .diagonalSplit:
            put(old, from.source, in: context, whole: whole)
            context.saveGState()
            let lean = style == .diagonalSplit ? size.height * 0.5 : 0
            let edge = (size.width + lean) * p
            context.move(to: .zero)
            context.addLine(to: CGPoint(x: edge, y: 0))
            context.addLine(to: CGPoint(x: edge - lean, y: size.height))
            context.addLine(to: CGPoint(x: min(0, edge - lean), y: size.height))
            context.closePath()
            context.clip()
            if let behind = backdrops[to.song] { context.draw(behind, in: whole) }
            put(new, to.source, in: context, whole: whole)
            context.restoreGState()
        case .beatStrips, .beatTiles, .glitchBlocks, .loopStutter, .hardCut:
            put(old, from.source, in: context, whole: whole)
            context.saveGState()
            let strips = 8, width = size.width / CGFloat(strips)
            for index in 0..<strips {
                // Every other strip from the far end, the way the shader deals them.
                let order = CGFloat((index * 5) % strips) / CGFloat(strips)
                let part = min(1, max(0, (p - order * 0.6) / 0.4))
                context.addRect(CGRect(x: CGFloat(index) * width, y: 0, width: width * part, height: size.height))
            }
            context.clip()
            if let behind = backdrops[to.song] { context.draw(behind, in: whole) }
            put(new, to.source, in: context, whole: whole)
            context.restoreGState()
        case .zoomThrough, .echoTrails, .mirrorFold, .rippleBloom:
            put(old, from.source, in: context, whole: whole, scale: 1 + p * 0.6, alpha: 1 - p)
            put(new, to.source, in: context, whole: whole, scale: 0.8 + p * 0.2, alpha: p)
        case .lumaDissolve, .defocusRack, .grainHalftone:
            put(old, from.source, in: context, whole: whole, alpha: from.source.isVideo == to.source.isVideo ? 1 : 1 - p)
            put(new, to.source, in: context, whole: whole, alpha: p)
        }
    }

    private func put(_ image: CGImage, _ source: any VisualMixSource, in context: CGContext, whole: CGRect,
                     scale: CGFloat = 1, alpha: CGFloat = 1) {
        let inset = CGFloat(inset(source)), aspect = CGFloat(source.aspect)
        var width = whole.width, height = whole.width / aspect
        if inset < 0 {
            // Filled: whatever sticks out is past the edge.
            if height < whole.height { height = whole.height; width = height * aspect }
        } else {
            width = whole.width * (1 - inset * 2)
            height = width / aspect
            if height > whole.height { height = whole.height; width = height * aspect }
        }
        width *= scale
        height *= scale
        context.saveGState()
        context.setAlpha(alpha)
        let rect = CGRect(x: (whole.width - width) / 2, y: (whole.height - height) / 2, width: width, height: height)
        if !source.isVideo {
            let radius = min(whole.height * 0.03, min(width, height) / 2)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.clip()
        }
        context.draw(image, in: rect)
        context.restoreGState()
    }

    private func makePool() {
        pool = nil
        format = nil
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 4] as CFDictionary, [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: canvas.width,
            kCVPixelBufferHeightKey as String: canvas.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ] as CFDictionary, &pool)
    }

    private func show(_ buffer: CVPixelBuffer) {
        guard timer != nil else { return }
        if format == nil {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        }
        guard format != nil else { return }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: layer.controlTimebase.map { CMTimebaseGetTime($0) } ?? .zero,
            decodeTimeStamp: .invalid
        )
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &description)
        var sample: CMSampleBuffer?
        guard let description else { return }
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: description,
            sampleTiming: &timing, sampleBufferOut: &sample
        )
        guard let sample else { framesFailed += 1; return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
        framesDrawn += 1
        if framesDrawn % 900 == 0 { report("running") }
    }

    // MARK: - Covers

    private func load(_ entry: QueueEntry) {
        let id = entry.id
        guard covers[id] == nil, !loading.contains(id) else { return }
        loading.insert(id)
        let pixels = canvas.height, shape = (canvas.width, canvas.height)
        Task { [weak self] in
            let image = await VisualMixCoordinator.picture(entry, pixels: pixels)
            let made = await Task.detached(priority: .userInitiated) { () -> (StillCoverSource, CGImage?)? in
                guard let image, let renderer = VisualMixRenderer.shared,
                      let source = StillCoverSource(image: image, renderer: renderer) else { return nil }
                return (source, Self.blurred(image, width: shape.0, height: shape.1))
            }.value
            guard let self, self.timer != nil else { return }
            if let made {
                self.covers[id] = CoverPicture(made.0)
                self.backdrops[id] = made.1
            } else {
                // Tried again in a while; the last picture stays up until then.
                try? await Task.sleep(for: .seconds(5))
            }
            self.loading.remove(id)
        }
    }

    /// Shrunk to a few pixels and drawn large: a blur without the GPU.
    nonisolated private static func blurred(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        func context(_ width: Int, _ height: Int) -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        }
        var current = image
        for side in [64, 16, 7] {
            guard let small = context(side, side) else { return nil }
            small.interpolationQuality = .high
            small.draw(current, in: CGRect(x: 0, y: 0, width: side, height: side))
            guard let next = small.makeImage() else { return nil }
            current = next
        }
        // Up in two steps, or the seven pixels show.
        for (w, h) in [(48, 48), (width, height)] {
            guard let large = context(w, h) else { return nil }
            large.interpolationQuality = .high
            let side = CGFloat(max(w, h)) * 1.15
            large.draw(current, in: CGRect(x: (CGFloat(w) - side) / 2, y: (CGFloat(h) - side) / 2, width: side, height: side))
            if h == height {
                large.setFillColor(gray: 0, alpha: 0.35)
                large.fill(CGRect(x: 0, y: 0, width: w, height: h))
            }
            guard let next = large.makeImage() else { return nil }
            current = next
        }
        return current
    }

    // MARK: - The window's own controls

    private func reportPlayback() {
        guard let timebase = layer.controlTimebase else { return }
        let playing = controller.isPlaying, duration = controller.duration
        let position = controller.livePosition(at: Date())
        let drift = abs(CMTimebaseGetTime(timebase).seconds - position)
        guard playing != reported.playing || abs(duration - reported.duration) > 0.5 || drift > 0.75 else { return }
        reported = (playing, duration)
        CMTimebaseSetTime(timebase, time: CMTime(seconds: position, preferredTimescale: 600))
        CMTimebaseSetRate(timebase, rate: playing ? Double(controller.effectivePlaybackRate) : 0)
        #if os(iOS)
        pip?.invalidatePlaybackState()
        #endif
    }

    private func report(_ what: String) {
        PlaybackDebugLog.shared.record(
            "pip: \(what) (drawn=\(framesDrawn) failed=\(framesFailed) gpu=\(gpuAllowed) canvas=\(canvas.width)x\(canvas.height))",
            about: controller.current?.videoId
        )
    }
}

#if os(iOS)
extension PictureInPictureStage: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        active = true
        report("opened")
        hooks.started()
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: any Error
    ) {
        let reason = (error as NSError).localizedFailureReason.map { " (\($0))" } ?? ""
        hooks.failed(error.localizedDescription + reason)
        finish()
    }

    /// The button that brings the picture back, not the one that closes it.
    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        report("going back to the app")
        Task {
            await hooks.restore()
            // The picture may have moved, or the player been closed and reopened.
            anchor = video.pictureAnchor ?? anchor
            place()
            completionHandler(true)
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        report("closed")
        active = false
        finish()
        hooks.stopped()
    }
}

extension PictureInPictureStage: @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ pip: AVPictureInPictureController, setPlaying playing: Bool) {
        if controller.isPlaying != playing { controller.togglePlayPause() }
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pip: AVPictureInPictureController) -> CMTimeRange {
        let duration = controller.duration
        guard duration.isFinite, duration > 0 else { return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity) }
        // The timebase has to stay inside the range, or the controls grey out.
        return CMTimeRange(start: .zero, duration: CMTime(seconds: duration + 1, preferredTimescale: 600))
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pip: AVPictureInPictureController) -> Bool {
        !controller.isPlaying
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {
        video.pictureDrawn(height: CGFloat(size.height) / PlatformScale.current)
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval interval: CMTime, completion: @escaping () -> Void) {
        let target = controller.livePosition(at: Date()) + interval.seconds
        controller.seek(to: min(max(0, target), max(0, controller.duration - 1)))
        completion()
    }
}
#endif

/// A cover in the window: still, or moving when the song has animated artwork.
/// The still one stays up until the clip has a frame.
private final class CoverPicture: VisualMixSource {
    let aspect: Double = 1
    let isVideo = false
    private let still: StillCoverSource
    private var url: URL?
    private var player: AVPlayer?
    private var clip: VideoPlayerSource?
    private var looping: NSObjectProtocol?
    private var fetching: Task<Void, Never>?

    init(_ still: StillCoverSource) { self.still = still }

    var moves: Bool { clip != nil }

    /// Called every frame; does something only when one of the two changes.
    @MainActor
    func move(_ wanted: URL?, playing: Bool) {
        if wanted != url {
            finish()
            url = wanted
            if let wanted { fetch(wanted) }
        }
        guard let player, let item = player.currentItem else { return }
        if playing, player.rate == 0 { player.play() } else if !playing, player.rate != 0 { player.pause() }
        guard clip == nil, item.status == .readyToPlay, item.presentationSize.height > 0 else { return }
        // A tall clip loses its top and bottom, as it does on the sleeve.
        let shape = item.presentationSize.width / item.presentationSize.height
        guard shape <= 1.02 else { return }
        clip = VideoPlayerSource(item: item, aspect: shape, share: min(1, shape))
    }

    @MainActor
    private func fetch(_ wanted: URL) {
        let streamed = wanted.isFileURL || ["m3u", "m3u8"].contains(wanted.pathExtension.lowercased())
        fetching = Task { [weak self] in
            let source = streamed ? wanted : await CanvasFileCache.shared.cachedFile(for: wanted)
            guard !Task.isCancelled, let self, self.url == wanted else { return }
            let item = AVPlayerItem(asset: CanvasMediaRequest.asset(source))
            item.preferredMaximumResolution = CGSize(width: 1080, height: 1440)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.volume = 0
            player.actionAtItemEnd = .none
            player.preventsDisplaySleepDuringVideoPlayback = false
            // The window is mostly looked at from other apps.
            player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            self.looping = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
            ) { [weak player] _ in
                player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            self.player = player
        }
    }

    func texture(for time: CFTimeInterval, renderer: VisualMixRenderer) -> MTLTexture? {
        clip?.texture(for: time, renderer: renderer) ?? still.texture(for: time, renderer: renderer)
    }

    func image(for time: CFTimeInterval) -> CGImage? { clip?.image(for: time) ?? still.image(for: time) }

    func finish() {
        fetching?.cancel()
        fetching = nil
        if let looping { NotificationCenter.default.removeObserver(looping) }
        looping = nil
        clip?.finish()
        clip = nil
        player?.pause()
        player = nil
        url = nil
    }
}

#if os(iOS)
typealias PlatformView = UIView
#else
typealias PlatformView = NSView
#endif
