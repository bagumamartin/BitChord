import Foundation
import BitChordShared

/// Songs to round out a playlist YouTube offered nothing for — the listener's
/// own playlists whose page carried no suggestion shelf. Port of upstream
/// `PlaylistSuggestions`.
///
/// Built from YouTube Music's radio for a few of the playlist's own tracks:
/// the most recently added one, which says most about where the playlist is
/// going, and a couple from elsewhere in it so a long playlist is not summed
/// up by its last song. The stations are interleaved so no single seed takes
/// the list, and anything already in the playlist is left out.
enum PlaylistSuggestions {
    /// How many suggestions a page shows. Upstream's `MAX`.
    static let maxCount = 10
    /// How many of the playlist's tracks seed a station.
    private static let seedCount = 3
    private static let youtubeIDLength = 11

    /// One station's tracks — the watch queue `next` answers for a seed.
    /// Videos are already filtered out by the bridge.
    static func radio(videoId: String) async -> [DetailPageModel.SongPayload] {
        await withCheckedContinuation { continuation in
            AutoPlayBridge.shared.related(videoId: videoId, followsVideo: false, callback: AutoPlayAdapter { json, _ in
                guard let json, let data = json.data(using: .utf8),
                      let songs = try? JSONDecoder().decode([RadioSongDTO].self, from: data) else {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: songs.map { $0.payload })
            })
        }
    }

    /// What an id on its own names: a song or a video.
    static func song(videoId: String) async -> DetailPageModel.SongPayload? {
        await withCheckedContinuation { continuation in
            AutoPlayBridge.shared.song(videoId: videoId, callback: AutoPlayAdapter { json, _ in
                let song = json.flatMap { try? JSONDecoder().decode(RadioSongDTO.self, from: Data($0.utf8)) }
                continuation.resume(returning: song?.payload)
            })
        }
    }

    /// Picks the suggestions for one playlist page.
    static func pick(playlist: [DetailPageModel.SongPayload]) async -> [DetailPageModel.SongPayload] {
        let seeds = seedTracks(playlist)
        guard !seeds.isEmpty else { return [] }
        let stations = await withTaskGroup(of: [DetailPageModel.SongPayload].self) { group in
            for seed in seeds {
                group.addTask { await radio(videoId: seed.videoId) }
            }
            var out: [[DetailPageModel.SongPayload]] = []
            for await station in group { out.append(station) }
            return out
        }
        return merge(stations: stations, playlist: playlist)
    }

    /// The newest playable track, then others picked at random. Only tracks
    /// YouTube can start a station from: a file on the device or a source
    /// module's track has an id `next` has never heard of.
    static func seedTracks(_ playlist: [DetailPageModel.SongPayload]) -> [DetailPageModel.SongPayload] {
        var seen = Set<String>()
        let playable = playlist.filter { song in
            song.videoId.count == youtubeIDLength && seen.insert(song.videoId).inserted
        }
        guard !playable.isEmpty else { return [] }
        let newest = playable[playable.count - 1]
        let others = Array(playable.dropLast(1).shuffled().prefix(seedCount - 1))
        return [newest] + others
    }

    /// The stations taken in turn, a track from each, skipping anything the
    /// playlist holds already — by id, and by title and artist, since the same
    /// recording is often filed under a second id — and anything that is not a
    /// song to add.
    static func merge(
        stations: [[DetailPageModel.SongPayload]],
        playlist: [DetailPageModel.SongPayload]
    ) -> [DetailPageModel.SongPayload] {
        var ids = Set(playlist.map { $0.videoId })
        var names = Set(playlist.map { nameOf($0) })
        var out: [DetailPageModel.SongPayload] = []
        let longest = stations.map { $0.count }.max() ?? 0
        for index in 0..<longest {
            for station in stations {
                guard index < station.count else { continue }
                let song = station[index]
                if song.isVideo { continue }
                if !ids.insert(song.videoId).inserted { continue }
                if !names.insert(nameOf(song)).inserted { continue }
                out.append(song)
                if out.count == maxCount { return out }
            }
        }
        return out
    }

    /// "Beautiful (feat. Colby O'Donis)" by "Akon, Kardinal" → "beautiful|akon".
    /// Upstream's `nameOf`: the same recording filed under a second id still
    /// reads as the same song.
    private static func nameOf(_ song: DetailPageModel.SongPayload) -> String {
        let title = song.title.lowercased()
            .components(separatedBy: " (").first?
            .components(separatedBy: " [").first?
            .trimmingCharacters(in: .whitespaces) ?? song.title.lowercased()
        let artist = song.artist.lowercased()
            .components(separatedBy: ",").first?
            .components(separatedBy: " & ").first?
            .components(separatedBy: " x ").first?
            .components(separatedBy: " feat").first?
            .components(separatedBy: " ft.").first?
            .trimmingCharacters(in: .whitespaces) ?? song.artist.lowercased()
        return "\(title)|\(artist)"
    }
}

/// The watch queue's song JSON, decoded leniently — the bridge omits fields
/// left at their default.
private struct RadioSongDTO: Codable {
    let videoId: String
    let title: String?
    let artist: String?
    let thumbnailUrl: String?
    let durationText: String?
    let albumName: String?
    let artistId: String?
    let albumId: String?
    let setVideoId: String?
    let isVideo: Bool?
    let isExplicit: Bool?

    var payload: DetailPageModel.SongPayload {
        DetailPageModel.SongPayload(
            videoId: videoId,
            title: title ?? "",
            artist: artist ?? "Unknown artist",
            thumbnailUrl: thumbnailUrl,
            durationText: durationText,
            albumName: albumName,
            isVideo: isVideo ?? false,
            artistId: artistId,
            albumId: albumId,
            setVideoId: setVideoId,
            isExplicit: isExplicit
        )
    }
}
