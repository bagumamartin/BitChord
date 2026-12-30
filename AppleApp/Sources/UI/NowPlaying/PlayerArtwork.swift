import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
import AVKit
import CoreImage
import CoreImage.CIFilterBuiltins
#if os(iOS)
import UIKit
import AVFAudio
#else
import AppKit
#endif

/// Case, accents and punctuation all differ between YouTube Music, Apple and
/// Tidal for the same release — "Beyoncé - CRAZY IN LOVE (feat. JAY-Z)"
/// against "Beyonce Crazy in Love feat Jay Z". Fold all three away before
/// comparing, so a canvas resolved for one formatting of a track's metadata
/// still answers to another formatting of the same track. Mirrors upstream's
/// `CanvasArtwork.normalizeForMatch`.
private func normalizedForMatch(_ raw: String) -> String {
    raw
        .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        .replacingOccurrences(of: "[^a-z0-9\\s]", with: " ", options: .regularExpression)
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
        .lowercased()
}

/// Track identity token for the canvas handover guard: a clip resolved for
/// one track is never shown for another. Built from normalized title and
/// artist rather than raw strings so a metadata refresh that reformats the
/// same track (a featured-artist credit gaining parentheses, an accent
/// folded) does not tear down a playing canvas and restart it — upstream
/// keys the canvas on title and artist for exactly this reason.
private func canvasIdentityToken(for entry: QueueEntry?) -> String? {
    entry.map { "\($0.id)|\(normalizedForMatch($0.title))|\(normalizedForMatch($0.artist))" }
}

/// Square sleeve: still art, motion canvas cropped to fill, Apple Music pause
/// shrink inside a fixed slot so the column does not reflow. Used when the
/// full-bleed banner is off. Prefers the independent square motion cover
/// ([squareCanvasURL]) over the fullscreen canvas ([canvasURL]).
struct SleeveArt: View {
    var entry: QueueEntry?
    var canvasURL: URL?
    var squareCanvasURL: URL? = nil
    var fallbackURL: URL? = nil
    var isPlaying: Bool
    var canvasActive = true
    var side: CGFloat
    /// Another shape for the cover to take, which it fills: a music video's.
    var size: CGSize? = nil
    /// The artist, in the cover's place.
    var artist: ArtistPhoto? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The square header shows the square motion cover when the provider
    /// supplied one; otherwise it falls back to the fullscreen canvas.
    private var effectiveCanvasURL: URL? { squareCanvasURL ?? canvasURL }

    /// Track identity token for the canvas handover guard: a clip resolved
    /// for one track is never shown for another.
    private var canvasToken: String? {
        canvasIdentityToken(for: entry)
    }

    var body: some View {
        ZStack {
            DissolvingArtwork(entry: entry, side: side)
            // Always present so the handover can fade the previous track's
            // clip out to the still art instead of flashing it away.
            CanvasPlayer(
                url: effectiveCanvasURL,
                fallbackURL: fallbackURL,
                identityToken: canvasToken,
                isPlaying: isPlaying && canvasActive && artist?.url == nil
            )
            if let artist { ArtistPhotoLayer(photo: artist, side: side) }
        }
        .frame(width: side, height: side)
        .scaleEffect(max(shape.width, shape.height) / max(side, 1))
        .frame(width: shape.width, height: shape.height)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .artworkDockRest(entry: entry, side: side, radius: 12)
        .shadow(color: .black.opacity(0.45), radius: 24, y: 10)
        .scaleEffect(isPlaying ? 1 : 0.86)
        .animation(
            reduceMotion ? nil : .spring(response: 0.85, dampingFraction: 0.75),
            value: isPlaying
        )
        .frame(width: shape.width, height: shape.height)
    }

    private var shape: CGSize { size ?? CGSize(width: side, height: side) }
}

struct ArtistPhoto: Equatable {
    let name: String
    let url: String?
    /// Still being looked up.
    let waiting: Bool
}

/// The artist's photo over the cover. Between two songs of one artist it stays
/// put, rather than showing the cover for as long as the second is looked up.
private struct ArtistPhotoLayer: View {
    let photo: ArtistPhoto
    let side: CGFloat
    @State private var held: ArtistPhoto?

    private var url: String? {
        photo.url ?? (photo.waiting && held?.name == photo.name ? held?.url : nil)
    }

    var body: some View {
        ZStack {
            if let url {
                ArtworkView(url: url, data: nil, side: side, fill: true)
                    .frame(width: side, height: side)
                    .clipped()
                    .id(url)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: url)
        .onChange(of: photo, initial: true) { _, photo in if photo.url != nil { held = photo } }
    }
}

/// The cover in the full-screen player, for a song without a video: at the size
/// and place the mix leaves it, moving when the song has animated artwork, over
/// its own blur so a wide screen is not mostly black.
struct TheaterCover: View {
    var entry: QueueEntry?
    var canvasURL: URL?
    var fallbackURL: URL?
    var isPlaying: Bool
    var shown: Bool
    var side: CGFloat

    var body: some View {
        ZStack {
            FullArtworkBlurBackdrop(entry: entry)
                .animation(.easeInOut(duration: 0.4)) { $0.opacity(shown ? 1 : 0) }
            ZStack {
                DissolvingArtwork(entry: entry, side: side)
                CanvasPlayer(
                    url: canvasURL, fallbackURL: fallbackURL,
                    identityToken: canvasIdentityToken(for: entry),
                    isPlaying: isPlaying && shown
                )
            }
            .frame(width: side, height: side)
            .clipped()
            .opacity(shown ? 1 : 0)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Constants shared by the now-playing readability scrims. A bright cover —
/// pure white included — leaves the white credits, explicit badge and lyric
/// strip almost unreadable where the artwork dissolves into the lower
/// controls, so the hero's foot and the backdrop beneath it each carry a piece
/// of a single dark scrim. They meet at `handoff`, so they read as one smooth
/// ramp, and it stays invisible on dark artwork.
enum ReadabilityScrim {
    static let handoff = 0.50

    /// The hero's own foot: a smooth ramp from nothing to the handoff over
    /// the bottom ~38% of the artwork, drawn after the dissolve mask so it
    /// also darkens what shows through the faded bottom.
    static let heroFoot: [Gradient.Stop] = [
        .init(color: .black.opacity(0), location: 0),
        .init(color: .black.opacity(0.14), location: 0.45),
        .init(color: .black.opacity(0.32), location: 0.78),
        .init(color: .black.opacity(handoff), location: 1),
    ]

    /// From the hero's foot to the foot of the screen.
    static let underHero: [Gradient.Stop] = [
        .init(color: .black.opacity(handoff), location: 0),
        .init(color: .black.opacity(0.55), location: 0.3),
        .init(color: .black.opacity(0.66), location: 0.75),
        .init(color: .black.opacity(0.72), location: 1),
    ]

    /// The same under a contained sleeve, which has no scrim to continue.
    static let underSleeve: [Gradient.Stop] = [
        .init(color: .black.opacity(0), location: 0),
        .init(color: .black.opacity(handoff), location: 0.25),
        .init(color: .black.opacity(0.66), location: 0.75),
        .init(color: .black.opacity(0.72), location: 1),
    ]
}

/// Upstream's full-bleed banner (`NowPlayingScreen` heroMode): the cover is
/// cropped to fill, and the bottom 42% dissolves into the mesh. That dissolve
/// is the artwork "effect" — not a warp of the pixels. A motion clip, when
/// one exists, plays in the same frame with the same mask.
struct HeroArtwork: View {
    var entry: QueueEntry?
    var canvasURL: URL?
    var fallbackURL: URL? = nil
    var isPlaying: Bool
    var canvasActive = true
    /// Draws the readability scrim over the foot of the hero. On only when
    /// the player sits over the raw mesh rather than the pre-darkened blurred
    /// backdrop — see `NowPlayingView.needsReadabilityScrim`.
    var readabilityScrim = false
    /// Its foot melts into the backdrop. A cover on its way to a video's shape
    /// has edges instead.
    var melted = true

    private let fadeFraction: CGFloat = 0.42
    /// The scrim comes in with the backdrop it runs on into. Ahead of it, the
    /// foot was a dark edge against the blur still up behind.
    @State private var settled = false

    private var canvasToken: String? {
        canvasIdentityToken(for: entry)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                DissolvingArtwork(entry: entry, side: max(geo.size.width, geo.size.height))
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .allowsHitTesting(false)
                CanvasPlayer(
                    url: canvasURL,
                    fallbackURL: fallbackURL,
                    identityToken: canvasToken,
                    isPlaying: isPlaying && canvasActive
                )
                .frame(width: geo.size.width, height: geo.size.height)
                .allowsHitTesting(false)
            }
            .compositingGroup()
            .artworkDockRest(entry: entry, side: max(geo.size.width, geo.size.height), radius: 0)
            .mask {
                ZStack {
                    LinearGradient(
                        stops: [
                            .init(color: .white, location: 0),
                            .init(color: .white, location: 1 - fadeFraction),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    Color.white.opacity(melted ? 0 : 1)
                }
            }
            // After the mask, so the scrim also darkens what shows through
            // the dissolved bottom; under the Best Part pill, which the
            // caller overlays later.
            .overlay(alignment: .bottom) {
                if readabilityScrim {
                    LinearGradient(
                        stops: ReadabilityScrim.heroFoot,
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: geo.size.height * 0.38)
                    .opacity(settled && melted ? 1 : 0)
                    .allowsHitTesting(false)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.25).delay(0.2)) { settled = true }
        }
    }
}

/// Upstream ArtworkMeshBackdrop: preserve the cover's bottom row above the
/// seam, then stretch its inverted, horizontally shifted colour grid below it.
struct ArtworkContinuation: View {
    var entry: QueueEntry?
    var seam: CGFloat
    @State private var texture: Texture?
    @Environment(PlaybackController.self) private var controller: PlaybackController?
    @State private var blend = ArtworkBlendModel()

    private final class Texture {
        let key: String
        let image: CGImage
        init(key: String, image: CGImage) { self.key = key; self.image = image }
    }

    var body: some View {
        GeometryReader { geo in
            DissolveStack(item: texture, key: texture?.key, blendProgress: blend.progress) { texture in
                if let edge = texture.image.cropping(to: CGRect(x: 0, y: 0, width: texture.image.width, height: 1)) {
                    VStack(spacing: 0) {
                        Image(decorative: edge, scale: 1).resizable()
                            .frame(height: min(seam, geo.size.height))
                        Image(decorative: texture.image, scale: 1).resizable()
                            .frame(height: max(0, geo.size.height - seam))
                    }
                    .frame(width: geo.size.width)
                }
            }
        }
        .allowsHitTesting(false)
        .task(id: entry.map(DissolvingArtwork.key)) {
            guard let entry, let made = await Self.texture(for: entry), !Task.isCancelled else { return }
            texture = made
        }
        .artworkBlendWiring(controller: controller, model: blend)
    }

    init(entry: QueueEntry?, seam: CGFloat) {
        self.entry = entry
        self.seam = seam
        _texture = State(initialValue: entry.flatMap { Self.textures.object(forKey: DissolvingArtwork.key($0) as NSString) })
    }

    private static let textures: NSCache<NSString, Texture> = {
        let cache = NSCache<NSString, Texture>()
        cache.countLimit = 12
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    /// Makes a cover's continuation ahead of the player that will draw it.
    static func warm(_ entry: QueueEntry) async { _ = await texture(for: entry) }

    private static func texture(for entry: QueueEntry) async -> Texture? {
        let key = DissolvingArtwork.key(entry)
        if let known = textures.object(forKey: key as NSString) { return known }
        let source: PlatformImage?
        if let data = entry.artworkData {
            source = PlatformImage(data: data)
        } else if let url = entry.thumbnailUrl {
            source = await ArtworkCache.shared.load(SharedArtwork.sized(url, 120) ?? url)
        } else { source = nil }
        guard let source else { return nil }
        let seed = entry.id
        guard let image = await Task.detached(priority: .utility, operation: { makeTexture(source, key: seed) }).value
        else { return nil }
        let made = Texture(key: key, image: image)
        textures.setObject(made, forKey: key as NSString, cost: image.bytesPerRow * image.height)
        return made
    }

    nonisolated private static func makeTexture(_ image: PlatformImage, key: String) -> CGImage? {
        #if os(iOS)
        guard let image = image.cgImage else { return nil }
        #else
        var rect = CGRect(origin: .zero, size: image.size)
        guard let image = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        #endif
        let n = 120, gridSize = 6, size = 32
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data: bytes.baseAddress, width: n, height: n,
                bitsPerComponent: 8, bytesPerRow: n * 4, space: colorSpace, bitmapInfo: info) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drawn else { return nil }
        var grid = [[Double]](repeating: [0, 0, 0], count: 36)
        for y in 0..<n {
            for x in 0..<n {
                let cell = ((n - 1 - y) / 20) * gridSize + x / 20
                for c in 0..<3 { grid[cell][c] += Double(pixels[(y * n + x) * 4 + c]) / 400 }
            }
        }
        // Upstream's small HSL saturation lift and near-black lightness floor.
        for i in grid.indices {
            let rgb = grid[i].map { $0 / 255 }
            let hi = rgb.max()!, lo = rgb.min()!
            let light = (hi + lo) / 2, chroma = hi - lo
            let liftedLight = max(0.045, light)
            let saturation = chroma > 0 ? chroma / max(0.000001, 1 - abs(2 * light - 1)) : 0
            let liftedChroma = (1 - abs(2 * liftedLight - 1)) * min(1, saturation * 1.12)
            grid[i] = rgb.map { value in
                let lifted = liftedLight + (chroma > 0 ? (value - light) * liftedChroma / chroma : 0)
                return min(255, max(0, lifted * 255))
            }
        }
        // Stable per cover; keep neighbouring cells together and the seam intact.
        let seed = key.utf8.reduce(UInt32(0)) { ($0 &* 31) &+ UInt32($1) }
        let shift = Int(seed % 6), mirror = seed & 1 == 1
        var rotated = grid
        for y in 1..<gridSize {
            for x in 0..<gridSize {
                rotated[y * gridSize + x] = grid[y * gridSize + ((mirror ? 5 - x : x) + shift) % gridSize]
            }
        }
        func smooth(_ v: Double) -> Double {
            let t = min(1, max(0, v)); return t * t * (3 - 2 * t)
        }
        var out = [UInt8](repeating: 255, count: size * size * 4)
        for y in 0..<size {
            let fy = (Double(y) + 0.5) / Double(size) * 6 - 0.5
            let y0 = min(5, max(0, Int(floor(fy)))), y1 = min(5, y0 + 1)
            let wy = smooth(fy - Double(y0))
            for x in 0..<size {
                let fx = (Double(x) + 0.5) / Double(size) * 6 - 0.5
                let x0 = min(5, max(0, Int(floor(fx)))), x1 = min(5, x0 + 1)
                let wx = smooth(fx - Double(x0))
                for c in 0..<3 {
                    let top = rotated[y0 * 6 + x0][c] * (1 - wx) + rotated[y0 * 6 + x1][c] * wx
                    let bottom = rotated[y1 * 6 + x0][c] * (1 - wx) + rotated[y1 * 6 + x1][c] * wx
                    out[(y * size + x) * 4 + c] = UInt8(clamping: Int((top * (1 - wy) + bottom * wy).rounded()))
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: size * 4, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: info),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Upstream's `FullArtworkBlurBackdrop` for lyrics, queue, landscape and iPad:
/// a cropped copy of the cover blurred once at thumbnail resolution, then
/// scaled across the screen under a dark readability wash.
struct FullArtworkBlurBackdrop: View {
    let entry: QueueEntry?
    @State private var cover: Cover?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PlaybackController.self) private var controller: PlaybackController?
    @State private var blend = ArtworkBlendModel()

    @Environment(\.scenePhase) private var scenePhase

    private struct Cover { let key: String; let image: PlatformImage }

    /// Nothing is blurred in the background, so a song that began there is
    /// asked for again once the player can be seen.
    private struct Request: Equatable { let key: String?; let visible: Bool }

    /// Starts from the blur already made for this cover, so opening a pane is
    /// one cross-fade and not a dark frame followed by another.
    init(entry: QueueEntry?) {
        self.entry = entry
        _cover = State(initialValue: entry.flatMap { entry in
            let key = Self.cacheKey(entry)
            return PlayerArtworkBlurCache.ready(key: key).map { Cover(key: key, image: $0) }
        })
    }

    private static func cacheKey(_ entry: QueueEntry) -> String {
        entry.thumbnailUrl ?? "embedded:\(entry.id)"
    }

    /// Blurs a cover ahead of the track that needs it.
    static func warm(_ entry: QueueEntry) async {
        _ = await PlayerArtworkBlurCache.image(
            key: cacheKey(entry), url: entry.thumbnailUrl, data: entry.artworkData
        )
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                DissolveStack(item: cover, key: cover?.key, blendProgress: blend.progress) { cover in
                    #if os(iOS)
                    let picture = Image(uiImage: cover.image)
                    #else
                    let picture = Image(nsImage: cover.image)
                    #endif
                    picture
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
                // One wash over both covers, so the text keeps its contrast
                // through the change.
                if cover != nil {
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.34), location: 0),
                            .init(color: .black.opacity(0.48), location: 0.55),
                            .init(color: .black.opacity(0.64), location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: cover != nil)
        }
        .task(id: Request(key: entry.map(Self.cacheKey), visible: scenePhase != .background)) {
            guard let entry else {
                cover = nil
                return
            }
            guard cover?.key != Self.cacheKey(entry) else { return }
            let prepared = await PlayerArtworkBlurCache.image(
                key: Self.cacheKey(entry),
                url: entry.thumbnailUrl,
                data: entry.artworkData
            )
            guard !Task.isCancelled else { return }
            cover = prepared.map { Cover(key: Self.cacheKey(entry), image: $0) }
        }
        .artworkBlendWiring(controller: controller, model: blend)
        .accessibilityHidden(true)
    }
}

/// Fullscreen Spotify Canvas backdrop for the lyrics pane. The square animated
/// cover stays in the lyrics header (SleeveArt); this is the separate
/// full-bleed motion layer behind the lyric text. The blur radius is a
/// persisted listener preference. When no canvas is available, or the network
/// policy forbids it, the static FullArtworkBlurBackdrop takes over so the
/// pane never loses its readability wash.
struct CanvasBackdrop: View {
    let entry: QueueEntry?
    let canvasURL: URL?
    let fallbackURL: URL?
    let isPlaying: Bool
    let blurRadius: Double
    let enabled: Bool

    /// The blur re-renders a full-screen offscreen surface every video frame.
    /// Rendering the player at a fraction of the screen size, blurring there,
    /// and scaling the result back up cuts the Gaussian's pixel count by the
    /// square of this factor (up to 16x) while looking identical after the
    /// upscale. A radius below 3 keeps the full-resolution path.
    private var blurDownscale: CGFloat {
        blurRadius >= 8 ? 4 : (blurRadius >= 3 ? 2 : 1)
    }

    private var canvasToken: String? {
        canvasIdentityToken(for: entry)
    }

    var body: some View {
        GeometryReader { geometry in
            let downscale = blurDownscale
            ZStack {
                // The static blurred cover always sits underneath: the canvas
                // crossfades in only after its first frame has decoded and
                // fades back out to this when the track changes or motion is
                // reduced, so the pane never flashes to a bare gradient.
                FullArtworkBlurBackdrop(entry: entry)
                if enabled {
                    CanvasPlayer(
                        url: canvasURL,
                        fallbackURL: fallbackURL,
                        identityToken: canvasToken,
                        isPlaying: isPlaying
                    )
                    .frame(
                        width: geometry.size.width / downscale,
                        height: geometry.size.height / downscale
                    )
                    .blur(radius: CGFloat(blurRadius) / downscale)
                    .scaleEffect(downscale)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    // Readability wash: the same dark gradient the static
                    // backdrop uses, so lyric text contrast never depends on
                    // what the canvas happens to be showing.
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.34), location: 0),
                            .init(color: .black.opacity(0.48), location: 0.55),
                            .init(color: .black.opacity(0.64), location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Small, pre-blurred cover copies are cached just like upstream's 128px
/// bitmap. The expensive Core Image work runs away from the main thread.
private enum PlayerArtworkBlurCache {
    private static let images: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 24
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let pixelLimit: CGFloat = 256

    static func ready(key: String) -> PlatformImage? { images.object(forKey: key as NSString) }

    static func image(key: String, url: String?, data: Data?) async -> PlatformImage? {
        if let cached = images.object(forKey: key as NSString) { return cached }
        let source: PlatformImage?
        if let data {
            source = PlatformImage(data: data)
        } else if let url {
            source = await ArtworkCache.shared.load(SharedArtwork.sized(url, 256) ?? url)
        } else {
            source = nil
        }
        guard let source else { return nil }
        guard !Task.isCancelled else { return nil }
        #if os(iOS)
        // UI image preparation is expendable when the scene has left the
        // foreground; do not initiate a new Core Image GPU render there.
        guard await MainActor.run(body: { UIApplication.shared.applicationState != .background }) else { return nil }
        #endif
        let prepared = await Task.detached(priority: .utility) {
            renderBlurred(source)
        }.value
        if let prepared {
            images.setObject(prepared, forKey: key as NSString, cost: decodedCost(prepared))
        }
        return prepared
    }

    private static func decodedCost(_ image: PlatformImage) -> Int {
        #if os(iOS)
        guard let cgImage = image.cgImage else { return 0 }
        return cgImage.bytesPerRow * cgImage.height
        #else
        var proposed = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else { return 0 }
        return cgImage.bytesPerRow * cgImage.height
        #endif
    }

    private static func renderBlurred(_ source: PlatformImage) -> PlatformImage? {
        #if os(iOS)
        guard let cgImage = source.cgImage else { return nil }
        #else
        var proposed = CGRect(origin: .zero, size: source.size)
        guard let cgImage = source.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
            return nil
        }
        #endif

        let input = CIImage(cgImage: cgImage)
        let sourceExtent = input.extent
        let scale = min(1, pixelLimit / max(sourceExtent.width, sourceExtent.height))
        let scaled = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let filter = CIFilter.gaussianBlur()
        filter.inputImage = scaled.clampedToExtent()
        filter.radius = 22
        guard let output = filter.outputImage?.cropped(to: scaled.extent),
              let blurred = context.createCGImage(output, from: scaled.extent)
        else { return nil }
        return DisplayImage.make(blurred)
    }
}

#if os(iOS)
/// Reflect the first rows above the sleeve. The material samples the rendered
/// hero (including a moving Canvas) across the join without another decoder.
struct HeroCrown: View {
    let entry: QueueEntry?
    let width: CGFloat
    let inset: CGFloat

    var body: some View {
        let overlap: CGFloat = 38
        ZStack(alignment: .top) {
            DissolvingArtwork(entry: entry, side: width, mixes: false)
                .frame(width: width, height: inset, alignment: .top)
                .clipped()
                .scaleEffect(x: 1, y: -1)
            Rectangle()
                .fill(.ultraThinMaterial)
                .frame(height: inset + overlap)
                .mask {
                    LinearGradient(stops: [
                        .init(color: .white, location: 0),
                        .init(color: .white, location: inset / (inset + overlap)),
                        .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
            LinearGradient(colors: [.black.opacity(0.33), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: inset + overlap)
        }
        .frame(width: width, height: inset + overlap)
        .offset(y: -inset)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif

/// The large cover travelling to and from its place in the lyrics header.
///
/// `progress` is 0 at full size and 1 docked. The cover stays solid for most of
/// the way and gives over to the header's own thumbnail as it arrives.
struct ArtworkDocking: ViewModifier, Animatable {
    var progress: CGFloat
    /// Travels as a plain card. The full-bleed cover's dissolve and scrim
    /// belong to it at rest; in flight they are an edge with nothing beneath.
    let entry: QueueEntry?
    /// The cover's frame in this view, and where this view and the thumbnail
    /// sit in the stage.
    let cover: CGRect
    let viewOrigin: CGPoint
    let target: CGRect

    @Environment(\.layoutDirection) private var layoutDirection

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let end = target.width / max(1, cover.width)
        let scale = 1 + (end - 1) * progress
        let x = (target.minX - viewOrigin.x - cover.minX * end) * progress
        let y = (target.minY - viewOrigin.y - cover.minY * end) * progress
        let ramp = min(1, max(0, progress / 0.12))
        let solid = ramp * ramp * (3 - 2 * ramp)
        content
            .environment(\.layoutDirection, layoutDirection)
            .opacity(solid < 1 ? 1 : 0)
            .overlay(alignment: .topLeading) {
                if progress > 0 {
                    ArtworkView(entry: entry, side: cover.width)
                        .frame(width: cover.width, height: cover.width)
                        // In the cover's own points, to read as 12 on screen.
                        .clipShape(.rect(cornerRadius: 12 * solid / scale, style: .continuous))
                        .offset(x: cover.minX, y: cover.minY)
                        .opacity(Double(solid))
                }
            }
            .scaleEffect(scale, anchor: .topLeading)
            .offset(x: x, y: y)
            .opacity(1 - Double(max(0, min(1, (progress - 0.75) / 0.25))))
            // Measured frames are physical, offsets and anchors mirror.
            .leftToRightAlways()
    }
}
