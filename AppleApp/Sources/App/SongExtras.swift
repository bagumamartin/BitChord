import Foundation

/// Public services that know what YouTube Music does not. None needs a key, and
/// none is told more than an artist's name or a song's title.
private enum PublicLookup {
    static func json<T: Decodable>(_ base: String, _ query: [String: String]) async throws -> T {
        var components = URLComponents(string: base)!
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        // A plus is a space to these services, and URLComponents leaves it alone.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        let url = components.url!
        guard let session = ProxyTransport.shared.session(for: url) else { throw URLError(.cannotConnectToHost) }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("BitChord/1.0 (song details lookup)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "’", with: "'")
    }
}

// MARK: - Podcasts

struct PodcastEpisode: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let show: String
    let audio: URL
    let artwork: String?
    let seconds: Int
    let released: Date?

    var entry: QueueEntry {
        let clock = seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
        return .podcast(id: id, title: title, show: show, audio: audio, thumbnailUrl: artwork, durationText: clock)
    }
}

/// Episodes with an artist as the guest or the subject, from Apple's podcast
/// search. It answers with anything that mentions the words, so most of the
/// work is leaving things out: a wrong episode is worse than no card.
@MainActor
enum ArtistPodcasts {
    private static var known: [String: [PodcastEpisode]] = [:]

    static func episodes(for artist: String) async -> [PodcastEpisode] {
        let key = PublicLookup.folded(artist)
        if let found = known[key] { return found }
        guard let reply: Reply = try? await PublicLookup.json("https://itunes.apple.com/search", [
            "term": artist, "media": "podcast", "entity": "podcastEpisode", "limit": "60",
        ]) else { return [] }
        let found = choose(reply.results, artist: artist)
        known[key] = found
        return found
    }

    struct Reply: Decodable, Sendable { let results: [Row] }

    struct Row: Decodable, Sendable {
        struct Genre: Decodable, Sendable { let id: String? }
        let trackId: Int?
        let trackName: String?
        let collectionName: String?
        let description: String?
        let trackTimeMillis: Int?
        let releaseDate: String?
        let episodeUrl: String?
        let artworkUrl600: String?
        let genres: [Genre]?
    }

    /// Music, and its commentary, history and interviews.
    private static let musicGenres: Set<String> = ["1310", "1523", "1524", "1525"]
    /// Shows a machine reads out, sets of songs, and roundups that only name them.
    private static let unwanted = #"biography flash|audio biograph|news tracker|biosnap|ai[- ]generated|\btrailer\b|\bteaser\b|\bmix(es|x|tape)?\b|\bdjs?\b|best of|top \d+|full show|highlights|\brecap\b|\breview\b"#
    private static let musical = #"\b(singer|songwriter|rapper|albums?|songs?|music|musician|recording artist|grammys?|r&b|hip[- ]hop|afrobeats|vocalist)\b"#

    static func choose(_ rows: [Row], artist: String) -> [PodcastEpisode] {
        let name = NSRegularExpression.escapedPattern(for: PublicLookup.folded(artist))
        // The title opens with them, or a part of it does, or somebody is with them.
        let about = #"(^|[|:\-–—(\[]\s*|\b(with|w/|ft\.?|feat\.?|featuring|interview|meet|presents)\s+(\w+\s+)?)"# + name + #"(?!'s|\w)"#
        var shows = Set<String>()
        return rows.compactMap { row -> PodcastEpisode? in
            guard let id = row.trackId, let title = row.trackName, let show = row.collectionName,
                  let audio = row.episodeUrl.flatMap(URL.init(string:)), audio.scheme == "https",
                  let length = row.trackTimeMillis, length >= 480_000 else { return nil }
            let heading = PublicLookup.folded(title)
            let all = [title, show, row.description ?? ""].joined(separator: " ")
            // A title of many parts is a roundup, whoever one of them names.
            guard has(about, in: heading), title.filter({ $0 == "|" }).count < 4,
                  !has(unwanted, in: PublicLookup.folded(title + " " + show)),
                  !has(#"biography flash|biosnap|ai[- ]generated"#, in: PublicLookup.folded(all)),
                  (row.genres ?? []).contains(where: { musicGenres.contains($0.id ?? "") }) || has(musical, in: PublicLookup.folded(all)),
                  shows.insert(show).inserted else { return nil }
            return PodcastEpisode(
                id: String(id), title: title, show: show, audio: audio, artwork: row.artworkUrl600,
                seconds: length / 1000, released: row.releaseDate.flatMap { try? Date($0, strategy: .iso8601) }
            )
        }.prefix(8).map { $0 }
    }

    private static func has(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

// MARK: - Samples

struct SampledSong: Identifiable, Hashable, Sendable {
    let title: String
    let artist: String
    var id: String { "\(title)|\(artist)" }
}

/// The recordings a song samples, from MusicBrainz.
///
/// The samples are noted on one or two of a song's many recordings, seldom the
/// one a search puts first, so the search is only the way to the composition
/// they share, and every recording of that is asked for at once.
@MainActor
enum SongSamples {
    private static var known: [String: [SampledSong]] = [:]
    private static var lastAsked = ContinuousClock.now - .seconds(5)

    static func of(title: String, artist: String, seconds: Double) async -> [SampledSong] {
        let title = plain(title)
        let key = PublicLookup.folded("\(title)|\(artist)")
        guard !title.isEmpty, !artist.isEmpty else { return [] }
        if let found = known[key] { return found }
        do {
            let hits: Hits = try await ask("recording", [
                "query": "recording:\"\(quoted(title))\" AND artist:\"\(quoted(artist))\"", "limit": "6",
            ])
            var recordings: [Recording] = []
            for hit in hits.recordings.filter({ matches($0, title, artist) }).prefix(2) {
                let one: Recording = try await ask("recording/\(hit.id)", ["inc": "recording-rels+work-rels+artist-credits"])
                recordings.append(one)
                guard let work = one.relations?.compactMap(\.work?.id).first else { continue }
                let all: Hits = try await ask("recording", [
                    "work": work, "inc": "recording-rels+artist-credits", "limit": "100",
                ])
                recordings = all.recordings
                break
            }
            let found = samples(in: recordings, title: title, artist: artist, seconds: seconds)
            known[key] = found
            return found
        } catch { return [] }
    }

    struct Hits: Decodable, Sendable { let recordings: [Recording] }
    struct Credit: Decodable, Sendable { let name: String; let joinphrase: String? }
    struct Recording: Decodable, Sendable {
        let id: String
        let title: String
        let length: Double?
        let disambiguation: String?
        let credits: [Credit]?
        let relations: [Relation]?
        enum CodingKeys: String, CodingKey { case id, title, length, disambiguation, relations, credits = "artist-credit" }
    }
    struct Relation: Decodable, Sendable {
        struct Work: Decodable, Sendable { let id: String }
        struct Target: Decodable, Sendable {
            let title: String
            let credits: [Credit]?
            enum CodingKeys: String, CodingKey { case title, credits = "artist-credit" }
        }
        let type: String
        let direction: String?
        let work: Work?
        let recording: Target?
    }

    static func samples(in recordings: [Recording], title: String, artist: String, seconds: Double) -> [SampledSong] {
        let own = PublicLookup.folded(plain(title))
        /// The recording playing first, where more than one has samples noted.
        func distance(_ recording: Recording) -> Double { abs((recording.length ?? 0) / 1000 - seconds) }
        let ordered = recordings.filter { matches($0, title, artist) }.sorted { distance($0) < distance($1) }

        var seen = Set<String>()
        var found: [SampledSong] = []
        for relation in ordered.flatMap({ $0.relations ?? [] })
        where relation.type == "samples material" && relation.direction == "forward" {
            guard let target = relation.recording else { continue }
            let folded = PublicLookup.folded(target.title)
            guard folded != own, seen.insert(folded).inserted else { continue }
            let by = (target.credits ?? []).map { $0.name + ($0.joinphrase ?? "") }.joined()
            found.append(SampledSong(title: target.title, artist: by))
        }
        return Array(found.prefix(3))
    }

    /// The song itself by this artist, not a concert's medley or a mashup.
    private static func matches(_ recording: Recording, _ title: String, _ artist: String) -> Bool {
        PublicLookup.folded(recording.title) == PublicLookup.folded(title)
            && (recording.credits ?? []).contains { PublicLookup.folded($0.name) == PublicLookup.folded(artist) }
            && recording.disambiguation?.lowercased().hasPrefix("live") != true
    }

    /// Without what the services write differently: guests, editions, remasters.
    static func plain(_ title: String) -> String {
        var text = title
        for mark in [" (", " [", " - "] {
            if let cut = text.range(of: mark) { text = String(text[..<cut.lowerBound]) }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private static func quoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// One question a second is what MusicBrainz asks for, and a busy server is
    /// given another chance.
    private static func ask<T: Decodable>(_ path: String, _ query: [String: String]) async throws -> T {
        var query = query
        query["fmt"] = "json"
        for turn in 0..<3 {
            let next = max(lastAsked + .milliseconds(1100), .now)
            lastAsked = next
            try await Task.sleep(until: next)
            do { return try await PublicLookup.json("https://musicbrainz.org/ws/2/\(path)", query) }
            catch let error as URLError where error.code == .badServerResponse && turn < 2 {
                try await Task.sleep(for: .seconds(2 * (turn + 1)))
            }
        }
        throw URLError(.badServerResponse)
    }
}

// MARK: - People

/// Who wrote and produced a song, from Genius: the names people go by rather
/// than the ones on their contracts, nearly always with a picture.
@MainActor
enum GeniusSong {
    struct Person: Hashable, Sendable {
        let id: Int
        let name: String
        let photo: String?
    }

    struct Credits: Sendable {
        /// The song's own artists, for their pictures.
        let artists: [Person]
        let writers: [Person]
        let producers: [Person]
        let samples: [SampledSong]
    }

    private static var known: [String: Credits] = [:]

    static func credits(title: String, artist: String) async -> Credits? {
        let title = SongSamples.plain(title)
        let key = PublicLookup.folded("\(title)|\(artist)")
        guard !title.isEmpty, !artist.isEmpty else { return nil }
        if let found = known[key] { return found }
        guard let search: Reply<Search> = try? await PublicLookup.json(
            "https://genius.com/api/search/song", ["q": "\(artist) \(title)", "per_page": "10"]
        ) else { return nil }
        let hits = search.response.sections.flatMap(\.hits).map(\.result)
        // Translations and remixes are filed under the same words: only the very
        // title by the very artist is this song.
        guard let hit = hits.first(where: {
            PublicLookup.folded(SongSamples.plain($0.title)) == PublicLookup.folded(title)
                && PublicLookup.folded($0.primary_artist.name) == PublicLookup.folded(artist)
                && !isOther($0.title)
        }), let page: Reply<Page> = try? await PublicLookup.json("https://genius.com/api/songs/\(hit.id)", [:])
        else { return nil }

        let song = page.response.song
        let samples = (song.song_relationships ?? [])
            .filter { ($0.relationship_type ?? $0.type) == "samples" }
            .flatMap { $0.songs ?? [] }
            .map { SampledSong(title: $0.title, artist: $0.primary_artist.name) }
        let found = Credits(
            artists: ([song.primary_artist] + (song.featured_artists ?? [])).map(\.person),
            writers: (song.writer_artists ?? []).map(\.person),
            producers: (song.producer_artists ?? []).map(\.person),
            samples: Array(samples.prefix(3))
        )
        known[key] = found
        return found
    }

    /// The best known songs somebody had a hand in, one of each, those for
    /// other artists first.
    static func songs(by person: Person, besides title: String, of artist: String) async -> [SampledSong] {
        guard let reply: Reply<Songs> = try? await PublicLookup.json(
            "https://genius.com/api/artists/\(person.id)/songs", ["sort": "popularity", "per_page": "20"]
        ) else { return [] }
        var seen: Set<String> = [PublicLookup.folded(SongSamples.plain(title))]
        let songs: [SampledSong] = reply.response.songs.compactMap { song in
            guard !isOther(song.title), seen.insert(PublicLookup.folded(SongSamples.plain(song.title))).inserted else { return nil }
            return SampledSong(title: SongSamples.plain(song.title), artist: song.primary_artist.name)
        }
        let own = PublicLookup.folded(artist)
        return songs.filter { !PublicLookup.folded($0.artist).contains(own) } + songs.filter { PublicLookup.folded($0.artist).contains(own) }
    }

    private static func isOther(_ title: String) -> Bool {
        title.range(of: #"[(\[].*\b(remix|live|version|mix|demo|translation)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private struct Reply<T: Decodable & Sendable>: Decodable, Sendable { let response: T }
    private struct Search: Decodable, Sendable {
        struct Section: Decodable, Sendable { let hits: [Hit] }
        struct Hit: Decodable, Sendable { let result: Song }
        let sections: [Section]
    }
    private struct Page: Decodable, Sendable { let song: Song }
    private struct Songs: Decodable, Sendable { let songs: [Song] }
    private struct Artist: Decodable, Sendable {
        let id: Int
        let name: String
        let image_url: String?
        var person: Person {
            // Their stand-in for somebody without a picture.
            Person(id: id, name: name, photo: image_url.flatMap { $0.contains("default_cover") || $0.contains("default_avatar") ? nil : $0 })
        }
    }
    private struct Song: Decodable, Sendable {
        struct Relation: Decodable, Sendable {
            let relationship_type: String?
            let type: String?
            let songs: [Song]?
        }
        let id: Int
        let title: String
        let primary_artist: Artist
        let featured_artists: [Artist]?
        let writer_artists: [Artist]?
        let producer_artists: [Artist]?
        let song_relationships: [Relation]?
    }
}
