import SwiftUI
import QuartzCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The first-launch backdrop: a wall of the covers being played now, leaning
/// away from the listener and running off every edge, its columns sliding
/// slowly past each other.
///
/// ## Where the covers come from
///
/// Apple's public most-played chart for the device's own region: no account and
/// no key. If it cannot be read, or too little of it arrives, the wall is hung
/// with generated record sleeves instead, so it is never empty. Nothing is kept
/// on disk: the welcome is seen once per install.
///
/// ## Why it is layers
///
/// The wall never stops moving. A view animation that repeats for ever costs the
/// app a pass on every frame; as layers, the system's render server runs it and
/// the app does nothing. Each column is drawn twice over and slides by exactly
/// one copy's length, so the loop has no seam.
///
/// Going from one page to the next turns the whole wall to its other side.
struct WelcomeArtworkWall: View {
    /// Seen from the other side, as on the second page.
    var turned = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var covers: [CGImage] = []

    var body: some View {
        WallLayers(covers: covers, turned: turned, moves: !reduceMotion)
            .background {
                ZStack {
                    Color(red: 0.055, green: 0.016, blue: 0.031)
                    // A glow holds the place until the covers are up.
                    GeometryReader { geo in
                        RadialGradient(
                            colors: [Color(red: 0.62, green: 0.09, blue: 0.25), Color(red: 0.24, green: 0.05, blue: 0.20), .clear],
                            center: UnitPoint(x: 0.5, y: 0.28), startRadius: 0,
                            endRadius: max(geo.size.width, geo.size.height) * 0.62
                        )
                    }
                    .opacity(covers.isEmpty ? 0.8 : 0)
                    .animation(.easeOut(duration: 1.2), value: covers.isEmpty)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task {
                guard covers.isEmpty else { return }
                let chart = await WelcomeChart.covers()
                covers = chart.count >= 12 ? chart : Self.sleeves()
            }
    }

    @MainActor private static func sleeves() -> [CGImage] {
        (0..<24).compactMap { index in
            let renderer = ImageRenderer(content: RecordSleeveArtwork(seed: index * 17 + 7, side: 180)
                .frame(width: 180, height: 180)
                .clipped())
            renderer.scale = 2
            return renderer.cgImage
        }
    }
}

#if os(iOS)
private struct WallLayers: UIViewRepresentable {
    let covers: [CGImage]
    let turned: Bool
    let moves: Bool

    func makeUIView(context: Context) -> WallView { WallView() }
    func updateUIView(_ view: WallView, context: Context) {
        view.wall.show(covers, turned: turned, moves: moves)
    }

    final class WallView: UIView {
        let wall = CoverWall(flipped: true)
        private var observer: NSObjectProtocol?

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            clipsToBounds = true
            layer.addSublayer(wall.root)
            // The system drops a layer's animations when the app leaves the screen.
            observer = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.wall.drift() } }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        deinit { observer.map(NotificationCenter.default.removeObserver) }

        override func layoutSubviews() {
            super.layoutSubviews()
            wall.lay(out: bounds.size, scale: traitCollection.displayScale)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { wall.drift() }
        }
    }
}
#else
private struct WallLayers: NSViewRepresentable {
    let covers: [CGImage]
    let turned: Bool
    let moves: Bool

    func makeNSView(context: Context) -> WallView { WallView() }
    func updateNSView(_ view: WallView, context: Context) {
        view.wall.show(covers, turned: turned, moves: moves)
    }

    final class WallView: NSView {
        let wall = CoverWall(flipped: false)

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.addSublayer(wall.root)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layout() {
            super.layout()
            wall.lay(out: bounds.size, scale: window?.backingScaleFactor ?? 2)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { wall.drift() }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif

// MARK: - The wall

/// The layers themselves, the same on every platform.
@MainActor
private final class CoverWall {
    let root = CALayer()
    /// The covers' own plane, turned in space; `root` holds the lens.
    private let plane = CALayer()
    private var strips: [(layer: CALayer, travel: CGFloat, seconds: Double)] = []

    private var covers: [CGImage] = []
    private var turned = false
    private var moves = false
    private var size = CGSize.zero
    private var scale: CGFloat = 2
    /// UIKit counts down the screen and AppKit up it, so a lean one way is a
    /// lean the other.
    private let down: CGFloat

    init(flipped: Bool) {
        down = flipped ? 1 : -1
        root.addSublayer(plane)
    }

    func show(_ covers: [CGImage], turned: Bool, moves: Bool) {
        let hung = covers.count != self.covers.count || !zip(covers, self.covers).allSatisfy { $0 === $1 }
        let turns = turned != self.turned
        self.turned = turned
        self.moves = moves
        if hung {
            self.covers = covers
            build(arriving: true)
        }
        if turns { turn() }
        drift()
    }

    func lay(out size: CGSize, scale: CGFloat) {
        self.scale = scale
        guard size != self.size else { return }
        self.size = size
        build(arriving: false)
    }

    private func build(arriving: Bool) {
        strips.forEach { $0.layer.removeFromSuperlayer() }
        strips = []
        guard !covers.isEmpty, size.width > 0, size.height > 0 else { return }

        // Covers of the same size to the eye on every screen: a wider one sees
        // more columns, not bigger pictures.
        let tile = min(max(min(size.width * 0.36, size.height * 0.2), 118), 220)
        let gap = tile * 0.085
        let pitch = tile + gap
        // Larger than the screen, so every edge still overflows once it leans.
        let columns = Int((size.width * 1.55 / pitch).rounded(.up)) + 1
        let rows = Int((size.height * 1.5 / pitch).rounded(.up)) + 1
        let grid = CGSize(width: CGFloat(columns) * pitch - gap, height: CGFloat(rows) * pitch)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.frame = CGRect(origin: .zero, size: size)
        var lens = CATransform3DIdentity
        lens.m34 = -1 / (max(size.width, size.height) * 1.25)
        root.sublayerTransform = lens
        plane.bounds = CGRect(origin: .zero, size: grid)
        plane.position = CGPoint(x: size.width / 2, y: size.height / 2)
        plane.transform = lean

        let now = CACurrentMediaTime()
        for column in 0..<columns {
            let rises = column.isMultiple(of: 2)
            let strip = CALayer()
            strip.anchorPoint = .zero
            strip.bounds = CGRect(x: 0, y: 0, width: tile, height: grid.height * 2)
            // Every other column starts part of a cover along, so no row reads
            // as a line, and slides the other way.
            let start = rises ? 0 : -grid.height
            strip.position = CGPoint(x: CGFloat(column) * pitch, y: start - (rises ? 0 : -tile * 0.45))
            for row in 0..<rows * 2 {
                let picture = CALayer()
                picture.frame = CGRect(x: 0, y: CGFloat(row) * pitch, width: tile, height: tile)
                // Columns begin a prime apart, so a cover's repeats lie far from each other.
                picture.contents = covers[(column * 11 + row % rows) % covers.count]
                picture.contentsGravity = .resizeAspectFill
                picture.contentsScale = scale
                picture.minificationFilter = .trilinear
                picture.cornerRadius = tile * 0.06
                picture.cornerCurve = .continuous
                picture.masksToBounds = true
                picture.allowsEdgeAntialiasing = true
                if arriving { arrive(picture, at: now, column: column, row: row % rows, of: columns) }
                strip.addSublayer(picture)
            }
            plane.addSublayer(strip)
            // A cover passes about every eleven to fifteen seconds, each column a little
            // different so the wall never moves as one sheet.
            let pace = 11 + Double(column * 5 % 3) * 2
            strips.append((strip, rises ? -grid.height : grid.height, Double(rows) * pace))
        }
        CATransaction.commit()
        drift()
    }

    /// The covers are hung from the middle out, one after another.
    private func arrive(_ picture: CALayer, at now: CFTimeInterval, column: Int, row: Int, of columns: Int) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = moves ? 0.82 : 1
        let group = CAAnimationGroup()
        group.animations = [fade, grow]
        group.duration = 0.7
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        group.fillMode = .backwards
        let out = abs(Double(column) - Double(columns - 1) / 2)
        group.beginTime = now + (moves ? out * 0.09 + Double(row * 7 % 5) * 0.07 : 0)
        picture.add(group, forKey: "arrive")
    }

    /// How the wall stands: leaning back, and turned a little to one side.
    private var lean: CATransform3D {
        let side: CGFloat = turned ? 1 : -1
        var stand = CATransform3DIdentity
        stand = CATransform3DRotate(stand, side * 19 * .pi / 180, 0, 1, 0)
        stand = CATransform3DRotate(stand, down * 10 * .pi / 180, 1, 0, 0)
        return CATransform3DRotate(stand, down * side * -5 * .pi / 180, 0, 0, 1)
    }

    private func turn() {
        guard !strips.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let from = plane.presentation()?.transform ?? plane.transform
        plane.transform = lean
        if moves {
            let swing = CASpringAnimation(perceptualDuration: 1.1, bounce: 0)
            swing.keyPath = "transform"
            swing.fromValue = NSValue(caTransform3D: from)
            swing.toValue = NSValue(caTransform3D: lean)
            swing.duration = swing.settlingDuration
            plane.add(swing, forKey: "turn")
        }
        CATransaction.commit()
    }

    /// Sets every column sliding that should be and is not, and stills them all
    /// under Reduce Motion.
    func drift() {
        for strip in strips {
            guard moves else {
                strip.layer.removeAnimation(forKey: "drift")
                continue
            }
            guard strip.layer.animation(forKey: "drift") == nil else { continue }
            let slide = CABasicAnimation(keyPath: "position.y")
            slide.byValue = strip.travel
            slide.duration = strip.seconds
            slide.repeatCount = .infinity
            slide.timingFunction = CAMediaTimingFunction(name: .linear)
            strip.layer.add(slide, forKey: "drift")
        }
    }
}

// MARK: - The chart

/// The covers of the public most-played chart for the device's region.
private enum WelcomeChart {
    private static let count = 48

    static func covers() async -> [CGImage] {
        let addresses = await artwork()
        guard !addresses.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, CGImage?).self) { group in
            for (index, url) in addresses.enumerated() {
                group.addTask { (index, await picture(at: url)) }
            }
            // A slow connection shows the covers it has rather than none.
            group.addTask {
                try? await Task.sleep(for: .seconds(4))
                return (-1, nil)
            }
            var pictures: [(Int, CGImage)] = []
            var answered = 0
            for await (index, image) in group {
                if index < 0 { break }
                if let image { pictures.append((index, image)) }
                answered += 1
                if answered == addresses.count { break }
            }
            group.cancelAll()
            return pictures.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private static func artwork() async -> [URL] {
        let region = Locale.current.region?.identifier.lowercased() ?? "us"
        // Not every region has a chart of its own.
        for storefront in region == "us" ? ["us"] : [region, "us"] {
            guard let url = URL(string: "https://rss.marketingtools.apple.com/api/v2/\(storefront)/music/most-played/100/songs.json"),
                  let data = await data(at: url, limit: 4 << 20),
                  let feed = try? JSONDecoder().decode(ChartFeed.self, from: data)
            else { continue }
            var seen: Set<String> = []
            let found = feed.feed.results.compactMap { entry -> URL? in
                // The feed names a 100-pixel picture; the server cuts any size asked of it.
                guard let raw = entry.artworkUrl100,
                      let url = URL(string: raw.replacingOccurrences(of: #"\d+x\d+bb"#, with: "440x440bb", options: .regularExpression)),
                      url.host?.hasSuffix("mzstatic.com") == true,
                      seen.insert(url.absoluteString).inserted
                else { return nil }
                return url
            }
            if found.count >= 12 { return Array(found.prefix(count)) }
        }
        return []
    }

    private static func picture(at url: URL) async -> CGImage? {
        guard let data = await data(at: url, limit: 4 << 20),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 440,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    private static func data(at url: URL, limit: Int) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let session = ProxyTransport.shared.session(for: url),
              let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              !data.isEmpty, data.count <= limit
        else { return nil }
        return data
    }
}

/// The chart's shape: `feed.results[].artworkUrl100`.
private struct ChartFeed: Decodable {
    let feed: Feed

    struct Feed: Decodable {
        let results: [Entry]
    }

    struct Entry: Decodable {
        let artworkUrl100: String?
    }
}

// MARK: - Generated sleeves

/// A procedural record sleeve: what the wall is hung with when no chart can be
/// read. Everything is derived from the seed. Six styles over eight palettes,
/// with per-seed variation inside each style.
private struct RecordSleeveArtwork: View {
    let seed: Int
    let side: CGFloat

    private enum Style: CaseIterable {
        case vinyl, bauhaus, duotone, sunburst, rings, equalizer
    }

    /// Primary, secondary, deep — vivid enough to read as real sleeves under
    /// the wall's tilt, deep enough that white overlay text stays legible.
    private static let palettes: [[Color]] = [
        [Color(red: 0.85, green: 0.11, blue: 0.38), Color(red: 0.99, green: 0.62, blue: 0.72), Color(red: 0.13, green: 0.04, blue: 0.09)], // rose
        [Color(red: 0.98, green: 0.45, blue: 0.09), Color(red: 1.00, green: 0.80, blue: 0.35), Color(red: 0.15, green: 0.07, blue: 0.02)], // amber
        [Color(red: 0.10, green: 0.55, blue: 0.55), Color(red: 0.55, green: 0.90, blue: 0.82), Color(red: 0.02, green: 0.10, blue: 0.11)], // teal
        [Color(red: 0.35, green: 0.30, blue: 0.85), Color(red: 0.70, green: 0.65, blue: 1.00), Color(red: 0.06, green: 0.05, blue: 0.18)], // indigo
        [Color(red: 0.75, green: 0.20, blue: 0.55), Color(red: 0.98, green: 0.70, blue: 0.85), Color(red: 0.14, green: 0.03, blue: 0.12)], // orchid
        [Color(red: 0.20, green: 0.60, blue: 0.30), Color(red: 0.75, green: 0.93, blue: 0.60), Color(red: 0.03, green: 0.12, blue: 0.06)], // leaf
        [Color(red: 0.90, green: 0.30, blue: 0.25), Color(red: 1.00, green: 0.75, blue: 0.60), Color(red: 0.16, green: 0.05, blue: 0.04)], // coral
        [Color(red: 0.55, green: 0.35, blue: 0.85), Color(red: 0.85, green: 0.75, blue: 1.00), Color(red: 0.10, green: 0.06, blue: 0.20)], // violet
    ]

    var body: some View {
        var rng = SleeveRng(seed: seed)
        let style = Style.allCases[abs(seed) % Style.allCases.count]
        let palette = Self.palettes[abs(seed / 7) % Self.palettes.count]
        let primary = palette[0]
        let secondary = palette[1]
        let deep = palette[2]
        let s = side
        // Shared draws, taken in a fixed order so the sleeve is stable across
        // re-renders; each style uses what it needs.
        let r1 = rng.range(0.15, 0.35)
        let sign: CGFloat = rng.next() > 0.5 ? 1 : -1
        let r3 = rng.range(0.5, 0.8)
        let spin = rng.range(3, 9)
        let heights = (0..<7).map { _ in rng.range(0.18, 0.62) }
        let rays = (0..<14).flatMap { _ in [primary, secondary] }
        let hairline = max(0.5, s * 0.004)

        switch style {
        case .vinyl:
            ZStack {
                deep
                Rectangle()
                    .fill(secondary.opacity(0.16))
                    .frame(width: s * 0.07)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                Circle()
                    .fill(Color(white: 0.045))
                    .frame(width: s * 0.94, height: s * 0.94)
                    .overlay {
                        ForEach(1..<9, id: \.self) { groove in
                            Circle()
                                .strokeBorder(Color.white.opacity(0.055), lineWidth: hairline)
                                .frame(
                                    width: s * 0.94 * CGFloat(groove) / 9,
                                    height: s * 0.94 * CGFloat(groove) / 9
                                )
                        }
                    }
                    .overlay {
                        ZStack {
                            Circle().fill(primary).frame(width: s * 0.30, height: s * 0.30)
                            Circle().fill(secondary.opacity(0.9)).frame(width: s * 0.10, height: s * 0.10)
                            Circle().fill(deep).frame(width: s * 0.025, height: s * 0.025)
                        }
                    }
                    .offset(x: s * CGFloat(0.16 + r1 * 0.5) * sign)
            }

        case .bauhaus:
            ZStack {
                secondary
                Circle()
                    .fill(primary)
                    .frame(width: s * CGFloat(0.9 + r3 * 0.4), height: s * CGFloat(0.9 + r3 * 0.4))
                    .offset(y: s * CGFloat(0.42 + r1 * 0.2))
                Circle()
                    .fill(deep)
                    .frame(width: s * 0.62, height: s * 0.62)
                    .offset(x: s * CGFloat(0.30 + r1 * 0.15) * sign, y: -s * CGFloat(0.30 + r1 * 0.15))
                Circle()
                    .strokeBorder(deep.opacity(0.75), lineWidth: max(1, s * 0.018))
                    .frame(width: s * 0.34, height: s * 0.34)
                    .offset(x: -s * 0.24 * sign, y: -s * 0.20)
            }

        case .duotone:
            ZStack {
                LinearGradient(
                    colors: [primary, deep],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Circle()
                    .fill(RadialGradient(
                        colors: [secondary.opacity(0.95), secondary.opacity(0)],
                        center: .center,
                        startRadius: 0,
                        endRadius: s * 0.5
                    ))
                    .frame(width: s * 1.05, height: s * 1.05)
                    .offset(x: s * 0.22 * sign, y: -s * 0.18)
                Rectangle()
                    .fill(secondary.opacity(0.55))
                    .frame(width: s * 1.8, height: max(1, s * 0.014))
                    .rotationEffect(.degrees(-24 + r1 * 16))
                    .offset(y: s * CGFloat(r3 - 0.65) * 0.8)
            }

        case .sunburst:
            ZStack {
                AngularGradient(colors: rays, center: .center)
                RadialGradient(
                    colors: [deep.opacity(0), deep.opacity(0.85)],
                    center: .center,
                    startRadius: s * 0.15,
                    endRadius: s * 0.78
                )
                Circle().fill(deep).frame(width: s * 0.20, height: s * 0.20)
                Circle()
                    .strokeBorder(secondary, lineWidth: max(1, s * 0.012))
                    .frame(width: s * 0.34, height: s * 0.34)
            }

        case .rings:
            ZStack {
                deep
                ForEach(0..<5, id: \.self) { i in
                    RoundedRectangle(cornerRadius: s * 0.10, style: .continuous)
                        .strokeBorder(
                            i % 2 == 0 ? primary : secondary,
                            lineWidth: max(1, s * 0.03)
                        )
                        .frame(
                            width: s * CGFloat(0.88 - 0.16 * Double(i)),
                            height: s * CGFloat(0.88 - 0.16 * Double(i))
                        )
                        .rotationEffect(.degrees(Double(i) * spin * (i % 2 == 0 ? 1 : -1)))
                }
            }

        case .equalizer:
            VStack(spacing: 0) {
                Spacer()
                HStack(alignment: .bottom, spacing: s * 0.038) {
                    ForEach(0..<heights.count, id: \.self) { i in
                        Capsule()
                            .fill(i % 3 == 2 ? secondary : primary)
                            .frame(width: s * 0.062, height: s * CGFloat(heights[i]))
                    }
                }
                Rectangle()
                    .fill(secondary.opacity(0.35))
                    .frame(height: max(1, s * 0.012))
                Spacer()
            }
            .padding(.horizontal, s * 0.14)
            .background(
                LinearGradient(
                    colors: [deep, deep.opacity(0.82)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }
}

/// A tiny deterministic PRNG (splitmix64 seed, LCG stream) so a sleeve is a
/// pure function of its seed — no stored state, no `Random` shared across
/// tiles, and identical output on every render pass.
private struct SleeveRng {
    private var state: UInt64

    init(seed: Int) {
        var x = UInt64(bitPattern: Int64(seed)) &+ 0x9E3779B97F4A7C15
        x = (x ^ (x >> 30)) &* 0xBF58476D1CE4E5B9
        x = (x ^ (x >> 27)) &* 0x94D049BB133111EB
        state = x ^ (x >> 31)
    }

    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) * (1.0 / 9007199254740992.0)
    }

    mutating func range(_ lower: Double, _ upper: Double) -> Double {
        lower + (upper - lower) * next()
    }
}
