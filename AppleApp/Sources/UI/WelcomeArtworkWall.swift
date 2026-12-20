import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The first-launch backdrop: a full-bleed wall of real album artwork.
///
/// ## Where the artwork comes from
///
/// Apple's public marketing-tools RSS chart — no account, no key, no consent
/// screen. The feed lists the storefront's most-played songs with an
/// `artworkUrl100` per entry; mzstatic serves any size by rewriting the
/// `WxHbb` token in that URL, so each entry is upgraded once to 600×600,
/// which is what a ~200–300pt tile draws at on a Retina screen. The storefront
/// is the device's region, so the wall shows the listener's own chart. If the
/// feed is unreachable the wall simply stays on its generated sleeves — the
/// chart is a bonus, never a requirement.
///
/// ## The offline face: generated record sleeves
///
/// Every tile draws a procedural sleeve underneath its remote image, seeded by
/// (column, slot), so the wall is complete on the very first frame — offline,
/// before the feed answers, and while any single image is still in flight.
/// Six sleeve styles (vinyl, bauhaus, duotone, sunburst, rings, equalizer)
/// over eight curated palettes keep the wall varied without shipping a single
/// byte of placeholder art. When a real cover lands it cross-fades in over
/// its sleeve; when a URL changes the sleeve is what shows during the swap.
///
/// ## The drift, and why it is seamless
///
/// Alternate columns drift up and down. A column's tiles repeat with a period
/// of `sequence` tiles, and the drift animates the column's offset across
/// exactly one period before repeating — so the wrap point is pixel-identical
/// to the start and no jump is ever visible. The offset is a plain
/// `.offset(y:)` animated with a linear `repeatForever`: a transform-only
/// change the render server composites without re-laying out or re-rendering
/// a single tile, which is what keeps ~100 tiles drifting at 60fps for free.
/// Each column gets its own speed so the wall never moves as one rigid sheet.
///
/// ## Motion limits
///
/// With Reduce Motion on, `drifting` is false and the offset target never
/// changes — the wall is a still arrangement from the first frame, and the
/// image cross-fade is skipped too. When the scene leaves `.active` the
/// columns glide to their resting offset over 0.4s and stop; on return they
/// resume from there, so backgrounding never produces a visible jump.
///
/// ## Bounds
///
/// The feed is capped at 30 entries and 4MB; each image at 8MB; the memory
/// cache at 32MB / 96 images with in-flight coalescing so a slot never
/// downloads twice; the URL session is ephemeral with no URL cache, so
/// nothing accumulates on disk. The wall shows once per install, which is
/// why the cache is memory-only — a disk tier would be written once and
/// never read again.
///
/// The gradient and controls that sit on top of this wall belong to the
/// welcoming screen, not to this view; the wall is purely decorative and is
/// hidden from accessibility.
struct WelcomeArtworkWall: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @State private var store = WelcomeWallStore()
    @State private var artworkURLs: [URL] = []

    /// Motion runs only while the wall is actually on screen and allowed.
    private var drifting: Bool { scenePhase == .active && !reduceMotion }

    var body: some View {
        GeometryReader { geo in
            let metrics = WallMetrics(size: geo.size)
            HStack(spacing: metrics.spacing) {
                ForEach(0..<metrics.columnCount, id: \.self) { column in
                    WallColumn(
                        store: store,
                        metrics: metrics,
                        column: column,
                        artworks: artworkURLs,
                        drifting: drifting
                    )
                }
            }
            // The wall is deliberately larger than the screen and centred on
            // it, so every edge overflows even after the tilt is applied.
            .frame(width: metrics.wallSize.width, height: metrics.wallSize.height, alignment: .top)
            .background(Color(white: 0.03))
            .clipped()
            .rotation3DEffect(.degrees(9), axis: (x: 0.45, y: 1, z: 0), perspective: 1.3)
            .rotationEffect(.degrees(-6))
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            artworkURLs = await store.fetchChartArtwork()
        }
    }
}

// MARK: - Layout

/// Everything the wall's geometry derives from the space it is given.
///
/// Column count follows the width alone, so the same rule serves a phone in
/// portrait (3 large tiles across), a phone in landscape, an iPad and a wide
/// Mac window without any size-class special cases. Tiles stay large — the
/// wall reads as record sleeves, not as a contact sheet.
private struct WallMetrics {
    let columnCount: Int
    let tileSide: CGFloat
    let spacing: CGFloat
    /// Distinct tiles per column before the sequence repeats. Also the drift
    /// period in tiles: the offset animates across exactly `sequence` strides.
    let sequence: Int
    /// The drift period in points — one full trip of the repeating animation.
    let period: CGFloat
    let rows: Int
    let wallSize: CGSize

    init(size: CGSize) {
        let width = max(size.width, 1)
        let height = max(size.height, 1)
        let wallWidth = width * 1.45
        let wallHeight = height * 1.55

        let columns: Int
        switch width {
        case ..<500: columns = 3
        case ..<820: columns = 4
        case ..<1150: columns = 5
        case ..<1500: columns = 6
        default: columns = 7
        }

        let columnWidth = wallWidth / CGFloat(columns)
        let spacing = max(8, columnWidth * 0.09)
        let side = columnWidth - spacing
        let stride = side + spacing
        let sequence = 8
        let period = stride * CGFloat(sequence)
        // A column's offset ranges across one full period, so its tiles must
        // cover the wall height plus one period, with a tile of margin.
        let rows = Int(ceil((period + wallHeight) / stride)) + 2

        self.columnCount = columns
        self.tileSide = side
        self.spacing = spacing
        self.sequence = sequence
        self.period = period
        self.rows = rows
        self.wallSize = CGSize(width: wallWidth, height: wallHeight)
    }
}

// MARK: - Column

/// One vertical strip of tiles, drifting up or down.
///
/// The tile in row `r` shows slot `r % sequence`, so the column's content is
/// periodic with `period` points. The offset animates from `restingOffset` to
/// `driftedOffset` — exactly one period apart — with a linear repeat-forever
/// animation; each wrap lands on pixel-identical content, which is what makes
/// the loop seamless without duplicating a single view.
private struct WallColumn: View {
    let store: WelcomeWallStore
    let metrics: WallMetrics
    let column: Int
    let artworks: [URL]
    let drifting: Bool

    @State private var started = false

    private var driftsUp: Bool { column % 2 == 0 }
    private var restingOffset: CGFloat { driftsUp ? 0 : -metrics.period }
    private var driftedOffset: CGFloat { driftsUp ? -metrics.period : 0 }
    /// Points per second; each column a little different so the wall never
    /// moves as one rigid sheet.
    private var speed: CGFloat { 16 + CGFloat(column % 3) * 6 }
    private var duration: Double { Double(metrics.period / speed) }
    private var targetOffset: CGFloat { (drifting && started) ? driftedOffset : restingOffset }

    var body: some View {
        VStack(spacing: metrics.spacing) {
            ForEach(0..<metrics.rows, id: \.self) { row in
                let slot = row % metrics.sequence
                WallTile(
                    store: store,
                    artworkURL: artworks.isEmpty
                        ? nil
                        : artworks[(column * metrics.sequence + slot) % artworks.count],
                    seed: column * 131 + slot * 17 + 7,
                    side: metrics.tileSide
                )
            }
        }
        .frame(width: metrics.tileSide)
        .offset(y: targetOffset)
        // The drift itself is a composited transform: nothing inside the
        // column re-renders while it runs. The non-drifting animation is the
        // short glide that parks the column when motion is switched off or
        // the scene backgrounds mid-drift.
        .animation(
            drifting
                ? .linear(duration: duration).repeatForever(autoreverses: false)
                : .easeInOut(duration: 0.4),
            value: targetOffset
        )
        // `started` exists so the first frame renders at the resting offset
        // and the drift is a change the animation system can pick up; without
        // it the initial render would already sit at the drifted offset and
        // no animation would ever fire.
        .onAppear { started = true }
    }
}

// MARK: - Tile

/// One rounded-square sleeve: generated art underneath, real cover on top.
private struct WallTile: View {
    let store: WelcomeWallStore
    let artworkURL: URL?
    let seed: Int
    let side: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: PlatformImage?

    var body: some View {
        ZStack {
            RecordSleeveArtwork(seed: seed, side: side)
            if let image {
                platformImage(image)
                    .transition(.opacity)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.23, style: .continuous))
        .shadow(color: Color.black.opacity(0.28), radius: side * 0.07, y: side * 0.025)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: image != nil)
        .task(id: artworkURL) {
            // Drop the previous cover first: while the new one is in flight
            // the generated sleeve underneath is what the tile shows.
            image = nil
            guard let artworkURL else { return }
            image = await store.image(for: artworkURL)
        }
    }

    @ViewBuilder
    private func platformImage(_ image: PlatformImage) -> some View {
        #if os(iOS)
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
        #else
        Image(nsImage: image)
            .resizable()
            .scaledToFill()
        #endif
    }
}

// MARK: - Artwork store

/// The chart feed and the bounded image cache behind the wall.
///
/// Same shape as the app's `ArtworkCache` — an `NSCache` memory tier, decodes
/// on a background queue, `@unchecked Sendable` because `PlatformImage` is not
/// — but deliberately independent of it: the wall's images are public CDN
/// fetches with no playback headers, and its cache is memory-only because a
/// first-launch surface is seen once per install.
private final class WelcomeWallStore: @unchecked Sendable {
    private let memory = NSCache<NSURL, PlatformImage>()
    private let lock = NSLock()
    private var inFlight: [URL: Task<PlatformImage?, Never>] = [:]
    private let session: URLSession
    private let decodeQueue = DispatchQueue(
        label: "app.bitchord.BitChord.welcome-wall-decode",
        qos: .userInitiated
    )

    init() {
        memory.totalCostLimit = 32 * 1024 * 1024
        memory.countLimit = 96
        let configuration = URLSessionConfiguration.ephemeral
        // Bounding lives in this store, not in a shared disk cache.
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)
    }

    /// The decoded cover for [url], coalescing concurrent asks for the same
    /// URL into one download. Nil on any failure — a tile without a cover is
    /// a tile showing its sleeve, never an error surface.
    func image(for url: URL) async -> PlatformImage? {
        if let hit = memory.object(forKey: url as NSURL) { return hit }
        return await taskForImage(at: url).value
    }

    /// Atomically returns the in-flight task for [url], registering a new one
    /// when none exists. The task populates the memory cache and clears itself
    /// when it finishes, so a later caller either hits the cache or joins the
    /// in-flight download — never a duplicate. Synchronous, so the lock never
    /// appears in an async context.
    private func taskForImage(at url: URL) -> Task<PlatformImage?, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let existing = inFlight[url] { return existing }
        let task = Task { [weak self] () -> PlatformImage? in
            guard let self else { return nil }
            defer { self.clearInFlight(for: url) }
            let image = await self.download(url)
            if let image {
                self.memory.setObject(image, forKey: url as NSURL, cost: Self.cost(of: image))
            }
            return image
        }
        inFlight[url] = task
        return task
    }

    private func clearInFlight(for url: URL) {
        lock.lock()
        defer { lock.unlock() }
        inFlight[url] = nil
    }

    private func download(_ url: URL) async -> PlatformImage? {
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              !data.isEmpty,
              data.count <= 8 * 1024 * 1024
        else { return nil }
        return await withCheckedContinuation { continuation in
            decodeQueue.async {
                continuation.resume(returning: Self.decode(data))
            }
        }
    }

    /// Downsampled decode, so a 600×600 fetch can never pin more than a
    /// 512px image in the cache regardless of what the CDN sends.
    private static func decode(_ data: Data) -> PlatformImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        #if os(iOS)
        return UIImage(cgImage: cg)
        #else
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    private static func cost(of image: PlatformImage) -> Int {
        #if os(iOS)
        return (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0)
        #else
        return Int(image.size.width * image.size.height * 4)
        #endif
    }

    // MARK: Chart feed

    /// Artwork URLs from the public Apple Music top-songs chart for the
    /// device's storefront, or empty when the network has no answer. Two
    /// endpoints — the current marketing-tools feed and the legacy iTunes RSS
    /// — because first launch is exactly the moment a captive portal or a
    /// flaky DNS must not matter; either way the sleeves carry the wall.
    func fetchChartArtwork() async -> [URL] {
        let storefront = Locale.current.region?.identifier.lowercased() ?? "us"
        let endpoints = [
            "https://rss.applemarketingtools.com/api/v2/\(storefront)/music/most-played/30/songs.json",
            "https://rss.itunes.apple.com/api/v1/\(storefront)/apple-music/top-songs/all/30/explicit.json",
        ]
        for endpoint in endpoints {
            guard let url = URL(string: endpoint) else { continue }
            if let artwork = await fetchFeed(url: url) { return artwork }
        }
        return []
    }

    private func fetchFeed(url: URL) async -> [URL]? {
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              data.count < 4 * 1024 * 1024,
              let feed = try? JSONDecoder().decode(ChartFeed.self, from: data)
        else { return nil }
        var urls: [URL] = []
        var seen: Set<String> = []
        for entry in feed.feed.results {
            guard let raw = entry.artworkUrl100 else { continue }
            // The feed serves 100×100; mzstatic serves any size by rewriting
            // the WxH token, so ask once for the size the tiles draw at.
            let large = raw.replacingOccurrences(
                of: #"\d+x\d+bb"#,
                with: "600x600bb",
                options: .regularExpression
            )
            guard let url = URL(string: large),
                  url.host?.hasSuffix("mzstatic.com") == true,
                  seen.insert(url.absoluteString).inserted
            else { continue }
            urls.append(url)
            if urls.count >= 30 { break }
        }
        return urls.isEmpty ? nil : urls
    }
}

/// Both chart endpoints share this shape: `feed.results[].artworkUrl100`.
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

/// A procedural record sleeve — the instant, offline face of a tile.
///
/// Everything is derived from the seed, so a slot draws the same sleeve on
/// every pass and the column's periodicity (which the seamless drift relies
/// on) holds for the fallback exactly as it does for real artwork. Six styles
/// over eight palettes, with per-seed variation inside each style.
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
