import SwiftUI
import Metal
import QuartzCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The visual mix on screen: a Metal layer driven by a display link that exists
/// only while a blend runs. Nothing in SwiftUI changes per frame.
///
/// The layer is clear until its first frame, so the ordinary dissolve beneath
/// it shows through and a stage that cannot draw costs nothing but itself.
struct VisualMixStage {
    let mix: VisualMixCoordinator.Mix
    let isPaused: Bool
    let mixBeat: () -> MixBeat?
    let blendProgress: () -> Double?
    var onFirstFrame: () -> Void = {}

    @MainActor
    fileprivate func makeStage() -> VisualMixStageView {
        VisualMixStageView(drawer: VisualMixDrawer(mix: mix, mixBeat: mixBeat, blendProgress: blendProgress, onFirstFrame: onFirstFrame))
    }
}

#if os(iOS)
extension VisualMixStage: UIViewRepresentable {
    func makeUIView(context: Context) -> VisualMixStageView { makeStage() }
    func updateUIView(_ view: VisualMixStageView, context: Context) { view.drawer.paused = isPaused }
    static func dismantleUIView(_ view: VisualMixStageView, coordinator: ()) { view.drawer.stop() }
}
#else
extension VisualMixStage: NSViewRepresentable {
    func makeNSView(context: Context) -> VisualMixStageView { makeStage() }
    func updateNSView(_ view: VisualMixStageView, context: Context) { view.drawer.paused = isPaused }
    static func dismantleNSView(_ view: VisualMixStageView, coordinator: ()) { view.drawer.stop() }
}
#endif

/// The blend's progress for each frame: the engine is read at most four times a
/// second and the time between readings is counted, never backwards.
struct VisualMixClock {
    private var sample: MixBeat?
    private var sampledAt: CFTimeInterval = 0
    private var shown = 0.0

    mutating func progress(
        now: CFTimeInterval, timing: VisualMixTiming, style: VisualMixStyle,
        mixBeat: () -> MixBeat?, blendProgress: () -> Double?
    ) -> Double {
        if sample == nil || now - sampledAt >= 0.25 {
            // The engine lets go of the blend a moment before the player does;
            // the last reading runs on to the end.
            if let fresh = mixBeat() {
                sample = fresh
                sampledAt = now
            }
        }
        var value = shown
        if let sample, sample.fadeSeconds > 0 {
            let since = sample.playing ? now - sampledAt : 0
            value = timing.map(
                sample.progress + since / sample.fadeSeconds, style: style,
                fadeSeconds: sample.fadeSeconds, beatSeconds: sample.beatSeconds,
                sinceBeat: sample.sinceBeat + since
            )
        } else if let fallback = blendProgress() {
            value = timing.map(
                fallback, style: style, fadeSeconds: 0, beatSeconds: nil, sinceBeat: 0
            )
        }
        shown = min(1, max(shown, value))
        return shown
    }
}

/// Draws the mix into a Metal layer once per display frame.
@MainActor
final class VisualMixDrawer: NSObject {
    let layer = CAMetalLayer()
    var paused = false { didSet { link?.isPaused = paused } }

    private let mix: VisualMixCoordinator.Mix
    private let mixBeat: () -> MixBeat?
    private let blendProgress: () -> Double?
    private var onFirstFrame: (() -> Void)?
    private var clock = VisualMixClock()
    /// How far the blend was when the incoming picture turned up: a late one
    /// still comes in from the beginning.
    private var lateStart: Double?
    private var link: CADisplayLink?
    private let startedAt = CACurrentMediaTime()

    init(mix: VisualMixCoordinator.Mix, mixBeat: @escaping () -> MixBeat?, blendProgress: @escaping () -> Double?,
         onFirstFrame: @escaping () -> Void) {
        self.onFirstFrame = onFirstFrame
        self.mix = mix
        self.mixBeat = mixBeat
        self.blendProgress = blendProgress
        super.init()
        layer.device = mix.renderer.device
        layer.pixelFormat = VisualMixRenderer.pixelFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.isOpaque = false
    }

    func resize(to bounds: CGRect, scale: CGFloat) {
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = bounds
        layer.contentsScale = scale
        if size.width >= 1, size.height >= 1, layer.drawableSize != size { layer.drawableSize = size }
        CATransaction.commit()
    }

    func start(_ makeLink: (Any, Selector) -> CADisplayLink) {
        guard link == nil else { return }
        let link = makeLink(self, #selector(draw))
        applyFrameRate(to: link)
        link.isPaused = paused
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func applyFrameRate(to link: CADisplayLink) {
        let thermal = ProcessInfo.processInfo.thermalState
        let saveBattery = AnalysisResourceGovernor.shared.isBatterySaverActive
            || ProcessInfo.processInfo.isLowPowerModeEnabled
        let hasVideo = mix.outgoing.isVideo || mix.incoming.isVideo
        #if os(iOS)
        // Default to 30 fps on iPhone (and video transitions) to cut GPU/CPU
        // transition power draw in half without losing smoothness.
        let prefer30 = UIDevice.current.userInterfaceIdiom == .phone
            || hasVideo
            || saveBattery
            || thermal.rawValue >= ProcessInfo.ThermalState.fair.rawValue
        #else
        // YouTube music videos are 24–30 fps: compositing live video blends at
        // 30 fps matches the video's frame cadence and cuts Metal/WindowServer
        // transition load in half with identical smoothness.
        let prefer30 = hasVideo
            || saveBattery
            || thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        #endif
        let rate: Float = prefer30 ? 30 : 60
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: rate, preferred: rate)
    }

    /// The link holds on to this object, so it must be let go by hand.
    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func draw() {
        // Never draw visual transition frames while backgrounded on iOS unless
        // Picture in Picture is actively presenting the mix.
        #if os(iOS)
        if MusicUnderstandingAnalyzer.isBackgrounded && !VideoPlayback.shared.pictureInPictureActive {
            return
        }
        #endif
        if let link { applyFrameRate(to: link) }
        let now = CACurrentMediaTime()
        var progress = clock.progress(now: now, timing: mix.timing, style: mix.style, mixBeat: mixBeat, blendProgress: blendProgress)
        guard layer.drawableSize.width >= 1,
              let from = mix.outgoing.texture(for: now, renderer: mix.renderer),
              let drawable = layer.nextDrawable()
        else { return }
        let to = mix.incoming.texture(for: now, renderer: mix.renderer)
        let incoming = to == nil ? mix.outgoing : mix.incoming
        if to == nil {
            progress = 0
        } else {
            let start = lateStart ?? min(progress, 0.9)
            lateStart = start
            progress = (progress - start) / (1 - start)
        }
        let scale = layer.contentsScale, width = max(1, layer.bounds.width)
        let fromPlace = mix.outgoing.isVideo ? mix.video : mix.cover
        let toPlace = incoming.isVideo ? mix.video : mix.cover
        var uniforms = VisualMixUniforms()
        uniforms.style = UInt32(mix.style.rawValue)
        uniforms.progress = Float(progress)
        uniforms.seed = mix.seed
        uniforms.outgoingAspect = Float(mix.outgoing.aspect)
        uniforms.incomingAspect = Float(incoming.aspect)
        uniforms.outgoingInset = Float(fromPlace.fills ? -1 : fromPlace.inset / width)
        uniforms.incomingInset = Float(toPlace.fills ? -1 : toPlace.inset / width)
        uniforms.outgoingRadius = Float(fromPlace.radius * scale)
        uniforms.incomingRadius = Float(toPlace.radius * scale)
        uniforms.stageWidth = Float(layer.drawableSize.width)
        uniforms.stageHeight = Float(layer.drawableSize.height)
        uniforms.time = Float(now - startedAt)
        _ = mix.renderer.render(
            outgoing: from, incoming: to ?? from, uniforms: uniforms, into: drawable.texture, present: drawable
        )
        if let onFirstFrame {
            self.onFirstFrame = nil
            DispatchQueue.main.async(execute: onFirstFrame)
        }
    }
}

#if os(iOS)
final class VisualMixStageView: UIView {
    let drawer: VisualMixDrawer

    init(drawer: VisualMixDrawer) {
        self.drawer = drawer
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.addSublayer(drawer.layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        drawer.resize(to: bounds, scale: traitCollection.displayScale)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { drawer.stop() } else { drawer.start { CADisplayLink(target: $0, selector: $1) } }
    }
}
#else
final class VisualMixStageView: NSView {
    let drawer: VisualMixDrawer

    init(drawer: VisualMixDrawer) {
        self.drawer = drawer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(drawer.layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        drawer.resize(to: bounds, scale: window?.backingScaleFactor ?? 2)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        if window == nil { drawer.stop() } else { drawer.start { displayLink(target: $0, selector: $1) } }
    }
}
#endif
