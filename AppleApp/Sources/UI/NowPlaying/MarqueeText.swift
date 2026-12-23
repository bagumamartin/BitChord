import SwiftUI
import QuartzCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// One line that crawls in place, only when it is too long for its width.
///
/// Upstream's `MarqueeText`: idle text never moves. A line that would need an
/// ellipsis is drawn twice with a gap between the copies and the pair slides
/// left by exactly one copy plus the gap, so the copy chasing the first lands
/// where the first started and the reset cannot be seen. A pass waits
/// `initialRest + startDelay`, crawls once at 26 points a second, then rests
/// five seconds. The line fades out at its end while it overflows, and at its
/// start while it is away from its resting place.
///
/// The crawl is a picture of the line moved by Core Animation. Moved by SwiftUI
/// it was worked out in the app for every frame, with the layout of the whole
/// window each time: a quarter of a core for a title. The words themselves stay
/// in place, unseen, for taps and VoiceOver.
struct Marquee<Content: View>: View {
    var enabled = true
    var startDelay: Double = 0
    var onOverflowChange: (Bool) -> Void = { _ in }
    @ViewBuilder var content: Content

    @State private var contentWidth: CGFloat = 0
    @State private var boxWidth: CGFloat = 0

    private var overflowing: Bool { boxWidth > 0 && contentWidth > boxWidth + 1.0 }
    private var crawls: Bool { enabled && overflowing }

    var body: some View {
        content
            .fixedSize()
            .hidden()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
            // minWidth 0: without it the frame never goes below its child, so
            // the full-length line widened the whole player column. Capping
            // maxWidth at contentWidth lets trailing badges (ExplicitMark) hug
            // short titles instead of floating to the far right edge.
            .frame(minWidth: 0, maxWidth: contentWidth > 0 ? contentWidth : .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { boxWidth = $0 }
            .transaction { $0.animation = nil }
            .overlay(alignment: .leading) {
                content
                    .fixedSize()
                    // Clear rather than hidden: still there for a tap.
                    .colorMultiply(crawls ? .clear : .white)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .overlay {
                if crawls {
                    CrawlingLine(content: AnyView(content.fixedSize()), startDelay: startDelay)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .animation(nil, value: contentWidth)
            .animation(nil, value: boxWidth)
            .clipped()
            .onChange(of: crawls, initial: true) { _, now in
                onOverflowChange(now)
            }
    }
}

#if os(iOS)
private typealias CrawlRepresentable = UIViewRepresentable
private typealias CrawlBase = UIView
#else
private typealias CrawlRepresentable = NSViewRepresentable
private typealias CrawlBase = NSView
#endif

private struct CrawlingLine: CrawlRepresentable {
    let content: AnyView
    let startDelay: Double
    @Environment(\.displayScale) private var scale
    @Environment(\.layoutDirection) private var direction

    private func apply(_ view: CrawlView) {
        view.content = content
        view.show(startDelay: startDelay, scale: scale, mirrored: direction == .rightToLeft)
    }

    #if os(iOS)
    func makeUIView(context: Context) -> CrawlView { CrawlView() }
    func updateUIView(_ view: CrawlView, context: Context) { apply(view) }
    static func dismantleUIView(_ view: CrawlView, coordinator: ()) { view.stop() }
    #else
    func makeNSView(context: Context) -> CrawlView { CrawlView() }
    func updateNSView(_ view: CrawlView, context: Context) { apply(view) }
    static func dismantleNSView(_ view: CrawlView, coordinator: ()) { view.stop() }
    #endif
}

private final class CrawlView: CrawlBase {
    private static let gap: CGFloat = 48
    private static let speed: CGFloat = 26
    private static let initialRest = 2.0
    private static let rest = 5.0
    private static let fade: CGFloat = 20
    /// Room either side of the picture for a shadow.
    private static let margin: CGFloat = 8

    var content = AnyView(EmptyView())
    private let track = CALayer()
    private let copies = [CALayer(), CALayer()]
    private let edges = CAGradientLayer()
    private var startDelay = 0.0
    private var scale: CGFloat = 2
    private var mirrored = false
    private var lineWidth: CGFloat = 0
    private var shownSize = CGSize.zero
    private var passes: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        #if os(iOS)
        isUserInteractionEnabled = false
        let root = layer
        #else
        wantsLayer = true
        let root = layer!
        #endif
        track.anchorPoint = .zero
        copies.forEach { track.addSublayer($0) }
        root.addSublayer(track)
        edges.startPoint = CGPoint(x: 0, y: 0.5)
        edges.endPoint = CGPoint(x: 1, y: 0.5)
        root.mask = edges
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(startDelay: Double, scale: CGFloat, mirrored: Bool) {
        let changed = self.startDelay != startDelay || self.scale != scale || self.mirrored != mirrored
        self.startDelay = startDelay
        self.scale = scale
        self.mirrored = mirrored
        if changed, passes != nil { start() }
    }

    func stop() {
        passes?.cancel()
        passes = nil
        track.removeAllAnimations()
        edges.removeAllAnimations()
    }

    #if os(iOS)
    override func layoutSubviews() {
        super.layoutSubviews()
        sizeChanged()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        windowChanged()
    }
    #else
    override func layout() {
        super.layout()
        sizeChanged()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowChanged()
    }
    #endif

    private func windowChanged() {
        if window == nil { stop() } else if bounds.width > 0 { start() }
    }

    private func sizeChanged() {
        guard bounds.size != shownSize, window != nil, bounds.width > 0 else { return }
        start()
    }

    /// Back to rest, then a pass at a time. One at a time rather than a loop
    /// that never ends, so nothing on screen is animating during a rest.
    private func start() {
        stop()
        shownSize = bounds.size
        draw()
        passes = Task { [weak self, startDelay] in
            var wait = Self.initialRest + max(0, startDelay)
            while true {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                guard let duration = self?.crawl() else { return }
                do { try await Task.sleep(for: .seconds(duration)) } catch { return }
                wait = Self.rest
            }
        }
    }

    private func draw() {
        let margin = Self.margin
        let renderer = ImageRenderer(content: content.padding(.horizontal, margin))
        renderer.scale = scale
        guard let picture = renderer.cgImage else { return }
        let size = CGSize(width: CGFloat(picture.width) / scale, height: CGFloat(picture.height) / scale)
        lineWidth = size.width - margin * 2
        let step = lineWidth + Self.gap
        let first = mirrored ? bounds.width - lineWidth : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.position = .zero
        for (index, copy) in copies.enumerated() {
            copy.contents = picture
            copy.contentsScale = scale
            let x = first + CGFloat(index) * (mirrored ? -step : step) - margin
            copy.frame = CGRect(x: x, y: ((bounds.height - size.height) / 2 * scale).rounded() / scale,
                                width: size.width, height: size.height)
        }
        edges.frame = bounds
        let near = min(0.5, Self.fade / max(1, bounds.width))
        edges.locations = [0, near, 1 - near, 1].map { NSNumber(value: Double($0)) }
        edges.colors = shades(away: false)
        CATransaction.commit()
    }

    /// Clear at the end it runs off, and at its start too while it is away.
    private func shades(away: Bool) -> [CGColor] {
        let solid = CGColor(gray: 0, alpha: 1)
        let clear = CGColor(gray: 0, alpha: 0)
        let ends = [away ? clear : solid, solid, solid, clear]
        return mirrored ? ends.reversed() : ends
    }

    private func crawl() -> Double? {
        guard window != nil, lineWidth > 0 else { return nil }
        // Drawn again for each pass, in case the words changed colour.
        draw()
        let distance = lineWidth + Self.gap
        let duration = max(0.4, Double(distance / Self.speed))

        let slide = CABasicAnimation(keyPath: "position.x")
        slide.fromValue = 0
        slide.toValue = mirrored ? distance : -distance
        slide.duration = duration
        slide.timingFunction = CAMediaTimingFunction(name: .linear)
        track.add(slide, forKey: "crawl")

        let turn = min(0.3, duration / 4)
        let shade = CAKeyframeAnimation(keyPath: "colors")
        shade.values = [shades(away: false), shades(away: true), shades(away: true), shades(away: false)]
        shade.keyTimes = [0, turn / duration, 1 - turn / duration, 1].map { NSNumber(value: $0) }
        shade.duration = duration
        edges.add(shade, forKey: "crawl")
        return duration
    }
}

/// The explicit mark after a title, in the artist line's colour.
struct ExplicitMark: View {
    var color: Color
    var size: CGFloat = 15

    var body: some View {
        Image(systemName: "e.square.fill")
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(color)
            .fixedSize()
            .accessibilityLabel("Explicit")
    }
}
