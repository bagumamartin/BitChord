import Foundation
import BitChordShared

/// The offline stand-in for a collection saved to this device: the download
/// store's entries under the title the download recorded, so a page opened
/// with no network shows the songs the listener already has (upstream's
/// `downloadedCopyOf`).
extension DetailPageModel {
    init(
        browseId: String,
        title: String,
        subtitle: String,
        thumbnailUrl: String?,
        songs: [SongPayload],
        sections: [FeedShelf],
        description: String?,
        subscriberCountText: String?,
        monthlyListenerCount: String?,
        subscription: ArtistSubscriptionPayload?,
        continuation: String?,
        suggestedSongs: [SongPayload],
        libraryPlaylistId: String?,
        librarySaved: Bool?,
        playlistOwned: Bool?,
        type: String?,
        url: String?,
        isExplicit: Bool? = nil
    ) {
        self.browseId = browseId
        self.title = title
        self.subtitle = subtitle
        self.thumbnailUrl = thumbnailUrl
        self.songs = songs
        self.sections = sections
        self.description = description
        self.subscriberCountText = subscriberCountText
        self.monthlyListenerCount = monthlyListenerCount
        self.subscription = subscription
        self.continuation = continuation
        self.suggestedSongs = suggestedSongs
        self.libraryPlaylistId = libraryPlaylistId
        self.librarySaved = librarySaved
        self.playlistOwned = playlistOwned
        self.type = type
        self.url = url
        self.isExplicit = isExplicit
    }

    @MainActor
    static func downloadedCopy(browseId: String, from store: DownloadStore) -> DetailPageModel? {
        let entries = store.savedEntries(for: browseId)
        guard !entries.isEmpty else { return nil }
        let songs = entries.map { entry in
            DetailPageModel.SongPayload(
                videoId: entry.videoId ?? entry.id,
                title: entry.title,
                artist: entry.artist,
                thumbnailUrl: entry.thumbnailUrl,
                durationText: entry.durationText,
                albumName: entry.albumName,
                isVideo: entry.isVideo,
                artistId: entry.artistId,
                albumId: entry.albumId,
                setVideoId: entry.setVideoId,
                isExplicit: entry.isExplicit
            )
        }
        return DetailPageModel(
            browseId: browseId,
            title: store.savedTitle(for: browseId) ?? browseId,
            subtitle: String(localized: "Downloaded"),
            thumbnailUrl: entries.compactMap(\.thumbnailUrl).first,
            songs: songs,
            sections: [],
            description: nil,
            subscriberCountText: nil,
            monthlyListenerCount: nil,
            subscription: nil,
            continuation: nil,
            suggestedSongs: [],
            libraryPlaylistId: nil,
            librarySaved: nil,
            playlistOwned: nil,
            type: "PLAYLIST",
            url: nil
        )
    }

    /// An artist's page made of files on this device, each known by its path.
    static func deviceArtist(name: String, browseId: String, tracks: [LocalTrack]) -> DetailPageModel {
        DetailPageModel(
            browseId: browseId,
            title: name,
            subtitle: "",
            thumbnailUrl: tracks.lazy.compactMap(\.artworkURL).first,
            songs: tracks.map {
                SongPayload(
                    videoId: $0.path, title: $0.title, artist: $0.artist,
                    thumbnailUrl: $0.artworkURL, durationText: nil, albumName: $0.album,
                    isVideo: false, artistId: nil, albumId: nil, setVideoId: nil
                )
            },
            sections: [],
            description: nil,
            subscriberCountText: nil,
            monthlyListenerCount: nil,
            subscription: nil,
            continuation: nil,
            suggestedSongs: [],
            libraryPlaylistId: nil,
            librarySaved: nil,
            playlistOwned: nil,
            type: "ARTIST",
            url: nil
        )
    }
}

struct DetailPageModel: Codable {
    let browseId: String
    let title: String
    let subtitle: String
    let thumbnailUrl: String?
    var songs: [SongPayload]
    let sections: [FeedShelf]
    let description: String?
    let subscriberCountText: String?
    let monthlyListenerCount: String?
    let subscription: ArtistSubscriptionPayload?
    var continuation: String?
    var suggestedSongs: [SongPayload]
    let libraryPlaylistId: String?
    let librarySaved: Bool?
    let playlistOwned: Bool?
    let type: String?
    let url: String?
    let isExplicit: Bool?

    enum CodingKeys: String, CodingKey {
        case browseId, title, subtitle, thumbnailUrl, songs, sections, description, subscriberCountText, monthlyListenerCount, subscription, continuation, type, suggestedSongs, libraryPlaylistId, librarySaved, playlistOwned, url, isExplicit
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        browseId = try c.decodeIfPresent(String.self, forKey: .browseId) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        subtitle = try c.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        thumbnailUrl = try c.decodeIfPresent(String.self, forKey: .thumbnailUrl)
        songs = try c.decodeIfPresent([SongPayload].self, forKey: .songs) ?? []
        sections = try c.decodeIfPresent([FeedShelf].self, forKey: .sections) ?? []
        description = try c.decodeIfPresent(String.self, forKey: .description)
        subscriberCountText = try c.decodeIfPresent(String.self, forKey: .subscriberCountText)
        monthlyListenerCount = try c.decodeIfPresent(String.self, forKey: .monthlyListenerCount)
        subscription = try c.decodeIfPresent(ArtistSubscriptionPayload.self, forKey: .subscription)
        continuation = try c.decodeIfPresent(String.self, forKey: .continuation)
        type = try c.decodeIfPresent(String.self, forKey: .type)
        suggestedSongs = try c.decodeIfPresent([SongPayload].self, forKey: .suggestedSongs) ?? []
        libraryPlaylistId = try c.decodeIfPresent(String.self, forKey: .libraryPlaylistId)
        librarySaved = try c.decodeIfPresent(Bool.self, forKey: .librarySaved)
        playlistOwned = try c.decodeIfPresent(Bool.self, forKey: .playlistOwned)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        isExplicit = try c.decodeIfPresent(Bool.self, forKey: .isExplicit)
    }

    struct SongPayload: Codable {
        let videoId: String
        let title: String
        let artist: String
        let thumbnailUrl: String?
        let durationText: String?
        let albumName: String?
        let isVideo: Bool
        let artistId: String?
        let albumId: String?
        let setVideoId: String?
        let isExplicit: Bool?

        enum CodingKeys: String, CodingKey {
            case videoId, title, artist, thumbnailUrl, durationText, albumName, isVideo, artistId, albumId, setVideoId, isExplicit
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            videoId = try c.decode(String.self, forKey: .videoId)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            artist = try c.decodeIfPresent(String.self, forKey: .artist) ?? "Unknown artist"
            thumbnailUrl = try c.decodeIfPresent(String.self, forKey: .thumbnailUrl)
            durationText = try c.decodeIfPresent(String.self, forKey: .durationText)
            albumName = try c.decodeIfPresent(String.self, forKey: .albumName)
            isVideo = try c.decodeIfPresent(Bool.self, forKey: .isVideo) ?? false
            artistId = try c.decodeIfPresent(String.self, forKey: .artistId)
            albumId = try c.decodeIfPresent(String.self, forKey: .albumId)
            setVideoId = try c.decodeIfPresent(String.self, forKey: .setVideoId)
            isExplicit = try c.decodeIfPresent(Bool.self, forKey: .isExplicit)
        }

        init(
            videoId: String,
            title: String,
            artist: String,
            thumbnailUrl: String?,
            durationText: String?,
            albumName: String?,
            isVideo: Bool,
            artistId: String?,
            albumId: String?,
            setVideoId: String?,
            isExplicit: Bool? = nil
        ) {
            self.videoId = videoId
            self.title = title
            self.artist = artist
            self.thumbnailUrl = thumbnailUrl
            self.durationText = durationText
            self.albumName = albumName
            self.isVideo = isVideo
            self.artistId = artistId
            self.albumId = albumId
            self.setVideoId = setVideoId
            self.isExplicit = isExplicit
        }

        /// A playlist may hold the same song twice.
        var rowID: String { setVideoId ?? videoId }

        func asEntry(fallbackArt: String? = nil) -> QueueEntry {
            QueueEntry.youtube(
                videoId: videoId, title: title, artist: artist,
                thumbnailUrl: thumbnailUrl ?? fallbackArt, durationText: durationText,
                albumName: albumName, artistId: artistId, albumId: albumId, setVideoId: setVideoId,
                isExplicit: isExplicit
            )
        }
    }
}

struct ArtistSubscriptionPayload: Codable {
    let channelId: String
    let subscribed: Bool
}

final class InnertubeDetail: Sendable {
    static let shared = InnertubeDetail()

    @MainActor
    func browse(browseId: String, params: String? = nil, force: Bool = false) async throws -> DetailPageModel {
        try await PageRequests.load("detail:browse:\(browseId):\(params ?? "")", force: force) {
            try await self.raw_browse(browseId: browseId, params: params)
        }
    }

    private func raw_browse(browseId: String, params: String? = nil) async throws -> DetailPageModel {
        try await withCheckedThrowingContinuation { cont in
            DetailBridge.shared.browse(browseId: browseId, params: params, callback: DetailCallback { json, msg in
                if let json {
                    do {
                        // Log JSON for diagnostics then decode leniently
                        // print("[Detail] json \(json.prefix(500))")
                        let page = try JSONDecoder().decode(DetailPageModel.self, from: Data(json.utf8))
                        if let note = try? JSONDecoder().decode(PageNote.self, from: Data(json.utf8)).note {
                            PlaybackDebugLog.shared.record("page \(browseId): \(note)")
                            // No page is not an empty one: it can be asked for
                            // again, and nothing keeps it.
                            if page.title.isEmpty, page.songs.isEmpty {
                                cont.resume(throwing: DetailError(String(localized: "Couldn’t reach YouTube Music. Check your connection and try again.")))
                                return
                            }
                        }
                        cont.resume(returning: page)
                    } catch {
                        print("[Detail] response could not be decoded")
                        cont.resume(throwing: error)
                    }
                } else {
                    cont.resume(throwing: DetailError(msg ?? "browse failed"))
                }
            })
        }
    }

    @MainActor
    func browseArtist(browseId: String, force: Bool = false) async throws -> DetailPageModel {
        try await PageRequests.load("detail:browseArtist:\(browseId)", force: force) { try await self.raw_browseArtist(browseId: browseId) }
    }

    private func raw_browseArtist(browseId: String) async throws -> DetailPageModel {
        try await withCheckedThrowingContinuation { cont in
            DetailBridge.shared.browseArtist(browseId: browseId, callback: DetailCallback { json, msg in
                if let json {
                    do {
                        let page = try JSONDecoder().decode(DetailPageModel.self, from: Data(json.utf8))
                        cont.resume(returning: page)
                    } catch {
                        print("[Detail] decode artist failed: \(error)")
                        cont.resume(throwing: error)
                    }
                } else {
                    cont.resume(throwing: DetailError(msg ?? "browse failed"))
                }
            })
        }
    }

    @MainActor
    func credits(videoId: String) async throws -> SongCreditsPayload {
        try await PageRequests.load("detail:credits:\(videoId)", force: false) {
            try await withCheckedThrowingContinuation { cont in
                DetailBridge.shared.credits(videoId: videoId, callback: DetailCallback { json, msg in
                    guard let json else { return cont.resume(throwing: DetailError(msg ?? "credits failed")) }
                    cont.resume(with: Result { try JSONDecoder().decode(SongCreditsPayload.self, from: Data(json.utf8)) })
                })
            }
        }
    }

    func more(token: String) async throws -> DetailPageModel {
        try await withCheckedThrowingContinuation { cont in
            DetailBridge.shared.more(token: token, callback: DetailCallback { json, msg in
                if let json {
                    do {
                        let page = try JSONDecoder().decode(DetailPageModel.self, from: Data(json.utf8))
                        cont.resume(returning: page)
                    } catch {
                        cont.resume(throwing: error)
                    }
                } else {
                    cont.resume(throwing: DetailError(msg ?? "continuation failed"))
                }
            })
        }
    }

    /// What it took to get a page, when YouTube first answered with none.
    private struct PageNote: Decodable { let note: String? }

    struct DetailError: Error, LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }
}

private final class DetailCallback: DetailBridgeDetailCallback {
    let onResult: (String?, String?) -> Void
    init(_ cb: @escaping (String?, String?) -> Void) { onResult = cb }
    func onResult(json: String?, message: String?) { onResult(json, message) }
}
