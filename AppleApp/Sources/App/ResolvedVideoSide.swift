import Foundation

/// One ready AVC/MP4 rendition of a video side: a URL the CDN serves at line
/// rate, with the shape and cost the adaptive playlist announces.
struct VideoRendition: Sendable, Equatable {
    let url: String
    let width: Int
    let height: Int
    let itag: Int?
    let codecs: String?
    let bitrate: Int?
}

/// The track's AVC/MP4 video side: one rendition the Apple picture player can
/// decode, or nil fields when the track has no usable video stream.
struct ResolvedVideoSide: Sendable {
    /// Signed and short-lived: report whether it exists, never print it.
    let url: String?
    let width: Int?
    let height: Int?
    let itag: Int?
    let mimeType: String?
    let codecs: String?
    let bitrate: Int?
    let headers: [String: String]
    let availableVideoHeights: [Int]
    /// The extractor's readiness rule rejects a URL carrying YouTube's `n`
    /// throttle parameter; the side reports it instead of hiding the reason.
    let hasNParameter: Bool
    let clientName: String
    let profileId: String
    let musicVideoType: String?
    /// Every ready AVC/MP4 rendition up to 1080p, best bitrate per height.
    /// Empty on payloads minted before renditions existed: the side still
    /// plays, as one whole file or one segment index.
    let renditions: [VideoRendition]

    /// The default keeps call sites that predate renditions compiling.
    init(url: String?, width: Int?, height: Int?, itag: Int?, mimeType: String?, codecs: String?,
         bitrate: Int?, headers: [String: String], availableVideoHeights: [Int], hasNParameter: Bool,
         clientName: String, profileId: String, musicVideoType: String?,
         renditions: [VideoRendition] = []) {
        self.url = url
        self.width = width
        self.height = height
        self.itag = itag
        self.mimeType = mimeType
        self.codecs = codecs
        self.bitrate = bitrate
        self.headers = headers
        self.availableVideoHeights = availableVideoHeights
        self.hasNParameter = hasNParameter
        self.clientName = clientName
        self.profileId = profileId
        self.musicVideoType = musicVideoType
        self.renditions = renditions
    }

    var hasVideoURL: Bool { !(url ?? "").isEmpty }
    var aspectRatio: Double? {
        guard let width, let height, height > 0 else { return nil }
        return Double(width) / Double(height)
    }
    /// A square picture is an art track, not a music video (upstream's
    /// `MIN_VIDEO_ASPECT = 1.2`, engine.ts:47).
    var looksLikeMusicVideo: Bool { (aspectRatio ?? 0) >= 1.2 }
    /// AVC bitrate helps identify a still upload, but low-motion official videos
    /// can also be cheap: The Night We Met is about 120 kbps/MP, while an actual
    /// still upload measured 328 kbps/MP. Search OMVs use the much lower static
    /// threshold; non-OMV search results keep the more conservative gate.
    var isStillImage: Bool {
        guard let kbpsPerMegapixel else { return false }
        return kbpsPerMegapixel < 700
    }
    /// Counterparts are authoritative, except for a genuinely static picture.
    /// A still AVC image costs a few tens of kbps/MP; do not reject low-motion
    /// music videos in the hundreds of kbps/MP.
    var isTrulyStatic: Bool {
        guard let kbpsPerMegapixel else { return false }
        return kbpsPerMegapixel < 50
    }
    var kbpsPerMegapixel: Double? {
        guard let bitrate, let width, let height, width > 0, height > 0 else { return nil }
        return Double(bitrate) / 1000 / (Double(width * height) / 1_000_000)
    }
    var isAuthoritativeMusicVideo: Bool {
        musicVideoType == "MUSIC_VIDEO_TYPE_OMV"
    }
    func qualifiesAsCounterpartVideo() -> Bool {
        hasVideoURL && isAVCInMP4 && !isTrulyStatic
    }
    func qualifiesAsSearchVideo(isOfficialMusicVideo: Bool) -> Bool {
        let hasMovingPicture = (isOfficialMusicVideo || isAuthoritativeMusicVideo) ? !isTrulyStatic : !isStillImage
        return hasVideoURL && isAVCInMP4 && looksLikeMusicVideo && hasMovingPicture
    }
    /// AVC in MP4 is the only container/codec pair AVFoundation decodes here.
    var isAVCInMP4: Bool {
        let mime = mimeType?.lowercased() ?? ""
        return mime.contains("video/mp4") && !mime.contains("mp4a")
            && (codecs?.lowercased().contains("avc1") ?? false)
    }

    /// The renditions the master playlist offers, in play order. Within
    /// `maxHeight` (the smallest rendition when none fits). With a held height
    /// (the listener's pick) that variant comes first — resolved to the nearest
    /// available height not above it, else the smallest — and the lower ones
    /// follow as fallback; without one (Automatic) the variant closest to 480p
    /// comes first so the first frame is small and quick.
    static func orderedVariants(_ renditions: [VideoRendition], maxHeight: Int?, heldHeight: Int?) -> [VideoRendition] {
        guard !renditions.isEmpty else { return [] }
        let pool: [VideoRendition]
        if let maxHeight {
            let within = renditions.filter { $0.height <= maxHeight }
            pool = within.isEmpty ? [renditions.min(by: { $0.height < $1.height })!] : within
        } else {
            pool = renditions
        }
        if let heldHeight {
            let held = pool.filter { $0.height <= heldHeight }.max(by: { $0.height < $1.height })
                ?? pool.min(by: { $0.height < $1.height })!
            return [held] + pool.filter { $0 != held }.sorted { $0.height > $1.height }
        }
        return pool.sorted { a, b in
            let da = abs(a.height - 480), db = abs(b.height - 480)
            if da != db { return da < db }
            return a.height < b.height
        }
    }

    func orderedVariants(maxHeight: Int?, heldHeight: Int?) -> [VideoRendition] {
        Self.orderedVariants(renditions, maxHeight: maxHeight, heldHeight: heldHeight)
    }

    /// The rendition the master playlist starts on: the first of
    /// `orderedVariants`.
    func firstVariant(maxHeight: Int?, heldHeight: Int?) -> VideoRendition? {
        orderedVariants(maxHeight: maxHeight, heldHeight: heldHeight).first
    }

    /// The rendition the master playlist starts on: within `maxHeight` (the
    /// smallest rendition when none fits), the held height when the listener
    /// chose one, else the one closest to 480p so the first frame is small
    /// and quick.
    func startRendition(maxHeight: Int?, heldHeight: Int? = nil) -> VideoRendition? {
        firstVariant(maxHeight: maxHeight, heldHeight: heldHeight)
    }

    /// The best single rendition within `maxHeight` (the smallest when none
    /// fits), for the segmented fallback when the master playlist fails.
    func bestRendition(maxHeight: Int?) -> VideoRendition? {
        guard !renditions.isEmpty else { return nil }
        if let maxHeight {
            let within = renditions.filter { $0.height <= maxHeight }
            if within.isEmpty { return renditions.min(by: { $0.height < $1.height }) }
            return within.max(by: { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) })
        }
        return renditions.max(by: { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) })
    }

    /// Heights the listener can pick, tallest first; empty when there are
    /// fewer than two, because there is no choice to offer.
    var qualityHeights: [Int] {
        let heights = Set(renditions.map(\.height)).sorted(by: >)
        return heights.count >= 2 ? heights : []
    }
}
