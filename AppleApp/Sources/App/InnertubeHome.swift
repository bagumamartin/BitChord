import Foundation
import BitChordShared

/// One shelf of the signed-out Home/Explore feeds, decoded from the shared
/// module's serialized `HomeFeed` (the bridge crosses FFI as JSON, same
/// contract as search).
struct FeedShelf: Codable, Identifiable, Hashable {
    let title: String
    let items: [ShelfCard]
    let subtitle: String?

    let layout: String?
    /// The browse target behind the shelf's "More"/"Show all" control, when
    /// YouTube supplied one. Carried separately from the id because YouTube's
    /// browse endpoint takes the id and params as two fields.
    let moreBrowseId: String?
    let moreParams: String?
    var id: String {
        let target = moreBrowseId.flatMap { $0.isEmpty ? nil : $0 }
        return [title, target ?? items.prefix(3).map(\.id).joined(separator: ","), moreParams ?? ""]
            .joined(separator: "|")
    }

    enum CodingKeys: String, CodingKey { case title, items, subtitle, layout, moreBrowseId, moreParams }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        items = try c.decodeIfPresent([ShelfCard].self, forKey: .items) ?? []
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        layout = try c.decodeIfPresent(String.self, forKey: .layout)
        moreBrowseId = try c.decodeIfPresent(String.self, forKey: .moreBrowseId)
        moreParams = try c.decodeIfPresent(String.self, forKey: .moreParams)
    }
    init(
        title: String,
        items: [ShelfCard],
        subtitle: String? = nil,
        layout: String? = nil,
        moreBrowseId: String? = nil,
        moreParams: String? = nil
    ) {
        self.layout = layout
        self.title = title; self.items = items; self.subtitle = subtitle
        self.moreBrowseId = moreBrowseId
        self.moreParams = moreParams
    }
}

struct YouTubeSong: Codable, Identifiable, Hashable {
    let videoId: String
    let title: String
    let artist: String
    let thumbnailUrl: String?
    let durationText: String?
    let artistId: String?
    let albumId: String?
    let albumName: String?
    let isVideo: Bool?
    let setVideoId: String?
    let isExplicit: Bool?
    let feedbackToken: String?
    var id: String { videoId }
}

/// A shelf card: a track (videoId) or an album/playlist/artist (browseId).
struct ShelfCard: Codable, Identifiable, Hashable {
    let title: String
    let subtitle: String?
    let thumbnailUrl: String?
    let videoId: String?
    let browseId: String?
    let isExplicit: Bool?

    let isVideo: Bool?
    var id: String { videoId ?? browseId ?? title }

    enum CodingKeys: String, CodingKey { case title, subtitle, thumbnailUrl, videoId, browseId, isExplicit, isVideo }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle)
        thumbnailUrl = try c.decodeIfPresent(String.self, forKey: .thumbnailUrl)
        videoId = try c.decodeIfPresent(String.self, forKey: .videoId)
        browseId = try c.decodeIfPresent(String.self, forKey: .browseId)
        isExplicit = try c.decodeIfPresent(Bool.self, forKey: .isExplicit)
        isVideo = try c.decodeIfPresent(Bool.self, forKey: .isVideo)
    }
    init(title: String, subtitle: String? = nil, thumbnailUrl: String? = nil, videoId: String? = nil, browseId: String? = nil, isExplicit: Bool? = nil, isVideo: Bool? = nil) {
        self.isVideo = isVideo
        self.title = title; self.subtitle = subtitle; self.thumbnailUrl = thumbnailUrl; self.videoId = videoId; self.browseId = browseId; self.isExplicit = isExplicit
    }
}

private struct FeedPage: Codable {
    let shelves: [FeedShelf]
    let continuation: String?
}



/// Swift bridge over the shared module's Home/Explore/library feeds
/// (upstream's `YtMusicRepository` browse pairing).
struct HomeChip: Codable, Hashable, Identifiable, Sendable {
    let title: String
    let params: String
    var id: String { params }
}

/// One editorial panel in YouTube Music's real "Your Recap" header.
struct RecapPanel: Codable, Hashable, Identifiable {
    let title: String
    let strapline: String
    let description: String
    let thumbnailUrl: String?
    let backgroundUrl: String?
    let browseId: String?
    let params: String?
    let videoId: String?
    let ctaTitle: String?
    var id: String { [browseId, videoId, title].compactMap { $0 }.joined(separator: "|") }

    enum CodingKeys: String, CodingKey {
        case title, strapline, description, thumbnailUrl, backgroundUrl, browseId, params, videoId, ctaTitle
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        strapline = try c.decodeIfPresent(String.self, forKey: .strapline) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        thumbnailUrl = try c.decodeIfPresent(String.self, forKey: .thumbnailUrl)
        backgroundUrl = try c.decodeIfPresent(String.self, forKey: .backgroundUrl)
        browseId = try c.decodeIfPresent(String.self, forKey: .browseId)
        params = try c.decodeIfPresent(String.self, forKey: .params)
        videoId = try c.decodeIfPresent(String.self, forKey: .videoId)
        ctaTitle = try c.decodeIfPresent(String.self, forKey: .ctaTitle)
    }
}

/// YouTube Music's real "Your Recap" page (`FEmusic_listening_review`).
/// Multiple recaps and the current year's recap arrive in the panels and
/// shelves exactly as the service sent them — nothing is synthesized locally.
struct RecapPage: Codable, Hashable {
    let title: String
    let subtitle: String
    let description: String
    let coverUrl: String?
    let panels: [RecapPanel]
    let shelves: [FeedShelf]

    var isEmpty: Bool {
        title.isEmpty && subtitle.isEmpty && description.isEmpty &&
            coverUrl == nil && panels.isEmpty && shelves.isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case title, subtitle, description, coverUrl, panels, shelves
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        coverUrl = try c.decodeIfPresent(String.self, forKey: .coverUrl)
        panels = try c.decodeIfPresent([RecapPanel].self, forKey: .panels) ?? []
        shelves = try c.decodeIfPresent([FeedShelf].self, forKey: .shelves) ?? []
    }
}

struct FeedResult: Codable, Sendable {
    var chips: [HomeChip]? = nil
    let shelves: [FeedShelf]
    let continuation: String?
    var recap: RecapPage? = nil
}

/// A grid of mood/genre buttons, as YouTube Music groups them. Decoded from the
/// shared module's serialized `MoodGenreSection` list, same JSON contract as
/// every other bridge here.
struct MoodGenreSection: Codable, Identifiable {
    let title: String
    /// Not a `let`, for the same reason [MoodGenre.thumbnailUrl] is not: the
    /// grid is published again as each section's covers arrive.
    var items: [MoodGenre]
    var id: String { title }
}

/// A category button. [params] travels with the id rather than being folded into
/// it — YouTube's `browseEndpoint` takes the two separately, and a mood category
/// without its own params answers with a different, generic page rather than an
/// error, so a lost `params` looks like a working feature returning the wrong
/// thing.
struct MoodGenre: Codable, Identifiable, Hashable {
    let title: String
    let browseId: String
    let params: String?
    /// Not a `let`: the category grid paints first and the artwork is filled in
    /// afterwards, one section at a time, so the first covers to arrive are on
    /// screen while the rest are still being asked for.
    var thumbnailUrl: String?
    /// YouTube Music's own stripe colour for the button, as ARGB; nil when the
    /// button carries none and the tile falls back to its muted palette.
    let stripeColor: Int64?
    var id: String { "\(browseId)?\(params ?? "")" }
}

final class InnertubeFeed: Sendable {
    static let shared = InnertubeFeed()

    init() {
        // Push the listener's language and region into the shared module before
        // any request can go out. BitChordApp.init also calls this; doing it
        // here too means the first feed request is never sent with the wrong
        // locale even if the app delegate path was skipped.
        InnertubeLocaleSync.syncFromSettings()
    }

    func progressive(home: Bool) -> AsyncThrowingStream<FeedResult, Error> {
        AsyncThrowingStream { stream in
            let callback = ProgressiveFeedAdapter { payload, complete, message in
                if let payload {
                    do {
                        let result = try JSONDecoder().decode(FeedResult.self, from: Data(payload.utf8))
                        stream.yield(result)
                        if complete { stream.finish() }
                    } catch { stream.finish(throwing: error) }
                } else if complete { stream.finish(throwing: FeedError(message: message ?? String(localized: "Feed unavailable"))) }
            }
            let requestId = home ? HomeBridge.shared.homeProgressive(callback: callback)
                : HomeBridge.shared.exploreProgressive(callback: callback)
            stream.onTermination = { _ in HomeBridge.shared.cancelFeed(requestId: requestId) }
        }
    }

    func home() async throws -> FeedResult {
        try await fetch { HomeBridge.shared.home(callback: $0) }
    }

    func homeChip(params: String) async throws -> FeedResult {
        try await fetch { HomeBridge.shared.homeChip(params: params, callback: $0) }
    }

    func collection(browseId: String, params: String?, token: String?) async throws -> FeedResult {
        try await fetch {
            HomeBridge.shared.collection(browseId: browseId, params: params, token: token, callback: $0)
        }
    }

    func moreHome(token: String) async throws -> FeedResult {
        try await fetch { HomeBridge.shared.moreHome(token: token, callback: $0) }
    }

    /// Only the dedicated Recents shelf, for the in-place refresh.
    func recents() async throws -> FeedResult {
        try await fetch { HomeBridge.shared.recents(callback: $0) }
    }

    /// YouTube Music's real "Your Recap" page (empty when there is none).
    @MainActor
    func recap(force: Bool = false) async throws -> RecapPage? {
        try await PageRequests.load("recap", force: force) {
            try await self.fetch { HomeBridge.shared.recap(callback: $0) }.recap
        }
    }

    func explore() async throws -> FeedResult {
        try await fetch { HomeBridge.shared.explore(callback: $0) }
    }

    func moreExplore(token: String) async throws -> FeedResult {
        try await fetch { HomeBridge.shared.moreExplore(token: token, callback: $0) }
    }

    /// The mood and genre categories behind Explore.
    @MainActor
    func moodAndGenres(force: Bool = false) async throws -> [MoodGenreSection] {
        try await PageRequests.load("moodAndGenres", force: force) { try await self.raw_moodAndGenres() }
    }

    private func raw_moodAndGenres() async throws -> [MoodGenreSection] {
        try await withCheckedThrowingContinuation { continuation in
            HomeBridge.shared.moodAndGenres(callback: MoodCallbackAdapter { json, message in
                guard let json else {
                    continuation.resume(throwing: InnertubeFeed.FeedError(
                        message: message ?? "no mood or genre categories"
                    ))
                    return
                }
                do {
                    continuation.resume(returning: try JSONDecoder().decode(
                        [MoodGenreSection].self, from: Data(json.utf8)
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            })
        }
    }

    /// One category's playlist shelves.
    @MainActor
    func moodGenreShelves(browseId: String, params: String?, force: Bool = false) async throws -> [FeedShelf] {
        try await PageRequests.load("mood:\(browseId):\(params ?? "")", force: force) {
            try await self.fetch {
                HomeBridge.shared.moodGenreShelves(browseId: browseId, params: params, callback: $0)
            }.shelves
        }
    }

    /// A category's tile artwork — the first real cover from the playlists it
    /// opens, fetched after the grid has painted.
    @MainActor
    func moodGenreArtwork(browseId: String, params: String?) async -> String? {
        guard let shelves = try? await moodGenreShelves(browseId: browseId, params: params) else { return nil }
        return shelves.lazy.flatMap(\.items).compactMap(\.thumbnailUrl).first
    }

    @MainActor
    func history(force: Bool = false) async throws -> [YouTubeSong] {
        try await PageRequests.load("history", force: force) { try await self.raw_history() }
    }

    private func raw_history() async throws -> [YouTubeSong] {
        try await withCheckedThrowingContinuation { continuation in
            HomeBridge.shared.history(callback: FeedCallbackAdapter { json, message in
                if let json {
                    do {
                        let songs = try JSONDecoder().decode([YouTubeSong].self, from: Data(json.utf8))
                        continuation.resume(returning: songs)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume(throwing: FeedError(message: message ?? "history failed"))
                }
            })
        }
    }

    @MainActor
    func madeForYou(force: Bool = false) async throws -> [FeedShelf] {
        try await PageRequests.load("madeForYou", force: force) { try await self.raw_madeForYou() }
    }

    /// Home or Mixed for You with English titles, for telling apart what
    /// YouTube only distinguishes by name. Match on ids, never on order.
    @MainActor
    func inEnglish(mixes: Bool) async throws -> [FeedShelf] {
        try await PageRequests.load("inEnglish:\(mixes)") {
            try await withCheckedThrowingContinuation { continuation in
                LibraryBridge.shared.inEnglish(mixes: mixes, callback: LibraryFeedAdapter { json, message in
                    guard let json else {
                        continuation.resume(throwing: FeedError(message: message ?? "no English titles"))
                        return
                    }
                    continuation.resume(with: Result {
                        try JSONDecoder().decode(FeedPage.self, from: Data(json.utf8)).shelves
                    })
                })
            }
        }
    }

    private func raw_madeForYou() async throws -> [FeedShelf] {
        try await withCheckedThrowingContinuation { continuation in
            LibraryBridge.shared.madeForYou(callback: LibraryFeedAdapter { json, message in
                if let json {
                    do {
                        let page = try JSONDecoder().decode(FeedPage.self, from: Data(json.utf8))
                        continuation.resume(returning: page.shelves)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume(throwing: FeedError(message: message ?? "made for you failed"))
                }
            })
        }
    }

    @MainActor
    func library(force: Bool = false) async throws -> [FeedShelf] {
        try await PageRequests.load("library", force: force) { try await self.raw_library() }
    }

    private func raw_library() async throws -> [FeedShelf] {
        try await withCheckedThrowingContinuation { continuation in
            LibraryBridge.shared.library(callback: LibraryFeedAdapter { json, message in
                if let json {
                    do {
                        let page = try JSONDecoder().decode(FeedPage.self, from: Data(json.utf8))
                        continuation.resume(returning: page.shelves)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume(throwing: FeedError(message: message ?? "library failed"))
                }
            })
        }
    }

    /// Songs explicitly added to the library (`FEmusic_liked_videos`) —
    /// distinct from Liked Music, which is a rating. Same `[YouTubeSong]`
    /// contract as `history()`.
    @MainActor
    func librarySongs(force: Bool = false) async throws -> [YouTubeSong] {
        try await PageRequests.load("librarySongs", force: force) { try await self.raw_librarySongs() }
    }

    private func raw_librarySongs() async throws -> [YouTubeSong] {
        try await withCheckedThrowingContinuation { continuation in
            LibraryBridge.shared.librarySongs(callback: LibraryFeedAdapter { json, message in
                if let json {
                    do {
                        let songs = try JSONDecoder().decode([YouTubeSong].self, from: Data(json.utf8))
                        continuation.resume(returning: songs)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume(throwing: FeedError(message: message ?? "library songs failed"))
                }
            })
        }
    }

    private func fetch(_ call: @escaping (HomeBridgeFeedCallback) -> Void) async throws -> FeedResult {
        try await withCheckedThrowingContinuation { continuation in
            call(FeedCallbackAdapter { json, message in
                if let json {
                    do {
                        let page = try JSONDecoder().decode(FeedPage.self, from: Data(json.utf8))
                        continuation.resume(returning: FeedResult(
                            shelves: page.shelves,
                            continuation: page.continuation
                        ))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume(throwing: FeedError(message: message ?? "feed failed"))
                }
            })
        }
    }

    struct FeedError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}

private final class FeedCallbackAdapter: HomeBridgeFeedCallback {
    private let onResult: (String?, String?) -> Void
    init(onResult: @escaping (String?, String?) -> Void) { self.onResult = onResult }
    func onResult(json: String?, message: String?) { onResult(json, message) }
}

private final class MoodCallbackAdapter: HomeBridgeMoodCallback {
    private let onResult: (String?, String?) -> Void
    init(onResult: @escaping (String?, String?) -> Void) { self.onResult = onResult }
    func onResult(json: String?, message: String?) { onResult(json, message) }
}

private final class ArtworkCallbackAdapter: HomeBridgeArtworkCallback {
    private let onResult: (String?, String?) -> Void
    init(onResult: @escaping (String?, String?) -> Void) { self.onResult = onResult }
    func onResult(url: String?, message: String?) { onResult(url, message) }
}

private final class LibraryFeedAdapter: LibraryBridgeFeedCallback {
    private let onResult: (String?, String?) -> Void
    init(onResult: @escaping (String?, String?) -> Void) { self.onResult = onResult }
    func onResult(json: String?, message: String?) { onResult(json, message) }
}

private final class ProgressiveFeedAdapter: HomeBridgeProgressiveCallback {
    let result: (String?, Bool, String?) -> Void
    init(_ result: @escaping (String?, Bool, String?) -> Void) { self.result = result }
    func onResult(json: String?, complete: Bool, message: String?) { result(json, complete, message) }
}

// MARK: - Locale sync

/// Pushes the app's language and the device region into the shared module's
/// `Innertube`, so browse, search and next requests carry the listener's real
/// `hl` and `gl` instead of the hard-coded en/US.
///
/// Call `syncFromSettings()` once from `BitChordApp.init()`, and again from
/// the app-language settings observer (see below). The language is the app's
/// own setting when one is picked, else the system locale; the region always
/// comes from the device locale, since the app language says nothing about
/// where the listener is.
enum InnertubeLocaleSync {
    /// Reads the persisted app language and pushes it with the device region.
    /// Safe to call from any thread; the Kotlin properties are `@Volatile`.
    static func syncFromSettings() {
        let lang = PlatformSettings.shared.getString(key: "app_language", default: "")
        sync(appLanguage: lang)
    }

    /// Pushes an explicit app language tag with the device region.
    static func sync(appLanguage: String) {
        let languageTag = appLanguage.isEmpty
            ? Locale.autoupdatingCurrent.identifier
            : appLanguage
        Innertube.shared.appLanguageTag = languageTag
        Innertube.shared.appRegionCode = Locale.autoupdatingCurrent.region?.identifier
    }
}
