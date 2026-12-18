import SwiftUI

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
/// Each pass is a single linear Core Animation driven by `.task(id:)`, never a
/// per-frame timer. Non-overflowing text renders a plain static copy with no
/// offset animation at all, and every reset increments `trackEpoch` under a
/// disabled-animation transaction so an interrupted linear pass (for example
/// during a sheet zoom transition) can never leave an additive animation
/// sliding the title or artist in from the right.
struct Marquee<Content: View>: View {
    var enabled = true
    var startDelay: Double = 0
    var onOverflowChange: (Bool) -> Void = { _ in }
    @ViewBuilder var content: Content

    @State private var contentWidth: CGFloat = 0
    @State private var boxWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    @State private var crawling = false
    @State private var trackEpoch = 0

    private static var gap: CGFloat { 48 }
    private static var speed: CGFloat { 26 }
    private static var initialRest: Double { 2.0 }
    private static var rest: Double { 5.0 }
    private static var fade: CGFloat { 20 }

    private var overflowing: Bool { boxWidth > 0 && contentWidth > boxWidth + 1.0 }
    private var crawls: Bool { enabled && overflowing }
    private var travel: CGFloat { contentWidth + Self.gap }
    private var passDuration: Double { max(0.4, Double(travel / Self.speed)) }

    private var crawlKey: String {
        "\(crawls)-\(Int(contentWidth.rounded()))-\(Int(boxWidth.rounded()))-\(Int((startDelay * 10).rounded()))"
    }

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
                if crawls {
                    HStack(spacing: Self.gap) {
                        content.fixedSize()
                        content.fixedSize()
                    }
                    .id(trackEpoch)
                    .offset(x: offset)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .mask(fadeMask(away: crawling))
                } else {
                    content
                        .fixedSize()
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
            }
            .animation(nil, value: contentWidth)
            .animation(nil, value: boxWidth)
            .clipped()
            .onChange(of: crawls, initial: true) { _, now in
                onOverflowChange(now)
            }
            .task(id: crawlKey) {
                resetImmediately()
                guard crawls else { return }
                do {
                    try await Task.sleep(for: .seconds(Self.initialRest + max(0, startDelay)))
                    while !Task.isCancelled {
                        guard crawls else { return }
                        let distance = travel
                        let duration = passDuration
                        crawling = true
                        withAnimation(.linear(duration: duration)) {
                            offset = -distance
                        }
                        try await Task.sleep(for: .seconds(duration))
                        resetImmediately()
                        try await Task.sleep(for: .seconds(Self.rest))
                    }
                } catch {
                    resetImmediately()
                }
            }
    }

    private func resetImmediately() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            crawling = false
            offset = 0
            trackEpoch &+= 1
        }
    }

    @ViewBuilder
    private func fadeMask(away: Bool) -> some View {
        if overflowing {
            HStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(away ? 0 : 1), .black], startPoint: .leading, endPoint: .trailing)
                    .frame(width: Self.fade)
                    .animation(.easeInOut(duration: 0.3), value: away)
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: Self.fade)
            }
        } else {
            Rectangle()
        }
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
