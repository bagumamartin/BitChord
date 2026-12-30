import SwiftUI

/// Who performed, wrote and produced a song, as the shared parser hands it over.
struct SongCreditsPayload: Decodable {
    let performers: [String]
    let writers: [String]
    let producers: [String]
    let source: String?
    let year: String?

    enum CodingKeys: String, CodingKey { case performers, writers, producers, source, year }

    // The bridge leaves out what is empty.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        performers = try c.decodeIfPresent([String].self, forKey: .performers) ?? []
        writers = try c.decodeIfPresent([String].self, forKey: .writers) ?? []
        producers = try c.decodeIfPresent([String].self, forKey: .producers) ?? []
        source = try c.decodeIfPresent(String.self, forKey: .source)
        year = try c.decodeIfPresent(String.self, forKey: .year)
    }
}

/// One person behind a song, with everything they did on it.
struct SongMaker: Identifiable, Equatable {
    enum Role: Int, CaseIterable {
        case performer, writer, producer

        var label: String {
            switch self {
            case .performer: String(localized: "Performer")
            case .writer: String(localized: "Writer")
            case .producer: String(localized: "Producer")
            }
        }
    }

    let name: String
    var roles: [Role]
    var browseId: String?
    var photo: String?
    var channelId: String?
    var subscribed = false

    var id: String { Self.key(name) }
    var roleText: String { roles.map(\.label).joined(separator: " · ") }
    var initials: String {
        String(name.split(separator: " ").prefix(2).compactMap(\.first)).uppercased()
    }

    static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespaces)
    }

    /// One entry a person, performers first, in the order each list has them.
    static func merge(performers: [String], writers: [String], producers: [String]) -> [SongMaker] {
        var makers: [SongMaker] = []
        for (role, names) in [(Role.performer, performers), (.writer, writers), (.producer, producers)] {
            for name in names {
                if let known = makers.firstIndex(where: { $0.id == key(name) }) {
                    if !makers[known].roles.contains(role) { makers[known].roles.append(role) }
                } else {
                    makers.append(SongMaker(name: name, roles: [role]))
                }
            }
        }
        return makers
    }
}

/// The cards on the player's page.
enum PlayerCard: Hashable {
    case artist, together, makers, samples, hands, next, videos, podcasts, explore
}

/// The people behind one song, for the player's page and for Song Info alike.
struct SongPeople {
    var makers: [SongMaker]
    var source: String?
    var year: String?
    var samples: [SampledSong] = []
    /// Who else's work this is, producers first.
    var hands: [GeniusSong.Person] = []

    /// YouTube Music knows the performers, the label and the year. It names
    /// writers as their contracts do and has no pictures of them, so those come
    /// from Genius wherever it has the song.
    @MainActor
    static func of(_ entry: QueueEntry) async -> SongPeople {
        let byline = CreditedArtists.split(entry.artist, primaryArtistId: entry.artistId).map(\.name)
        guard let videoId = entry.videoId else {
            return SongPeople(makers: SongMaker.merge(performers: byline, writers: [], producers: []))
        }
        async let asked = InnertubeDetail.shared.credits(videoId: videoId)
        async let named = GeniusSong.credits(title: entry.title, artist: byline.first ?? "")
        let credits = try? await asked
        let genius = await named

        func names(_ theirs: [GeniusSong.Person]?, or ours: [String]?) -> [String] {
            guard let theirs, !theirs.isEmpty else { return ours ?? [] }
            return theirs.map(\.name)
        }
        var makers = SongMaker.merge(
            performers: credits.flatMap { $0.performers.isEmpty ? nil : $0.performers } ?? byline,
            writers: names(genius?.writers, or: credits?.writers),
            producers: names(genius?.producers, or: credits?.producers)
        )
        if let genius {
            var photos: [String: String] = [:]
            for person in genius.writers + genius.producers + genius.artists {
                if let photo = person.photo { photos[SongMaker.key(person.name)] = photo }
            }
            for index in makers.indices { makers[index].photo = photos[makers[index].id] }
        }
        let performers = Set(makers.filter { $0.roles.contains(.performer) }.map(\.id))
        var seen = performers
        let hands = ((genius?.producers ?? []) + (genius?.writers ?? []))
            .filter { $0.photo != nil && seen.insert(SongMaker.key($0.name)).inserted }
        return SongPeople(
            makers: makers, source: credits?.source, year: credits?.year, samples: genius?.samples ?? [], hands: hands
        )
    }
}

/// What the player's page shows under the player for the song playing. Nothing
/// is asked for until the listener starts to scroll.
@MainActor
@Observable
final class PlayerFeedModel {
    /// Kept while the player is closed: opening it again is not a reason to ask
    /// for the same song's cards again.
    static let shared = PlayerFeedModel()

    @ObservationIgnored private var loading: Task<Void, Never>?

    private(set) var songId: String?
    private(set) var artist: DetailPageModel?
    private(set) var makers: [SongMaker] = []
    private(set) var source: String?
    private(set) var year: String?
    /// Songs this one samples, with the entry that plays each where it is found.
    private(set) var samples: [Sample] = []
    private(set) var episodes: [PodcastEpisode] = []
    /// Somebody behind the song, with other songs of theirs.
    private(set) var hands: Hands?
    private(set) var together: ListeningStore.Together?
    private(set) var loadingArtist = false
    /// The artist's own picture. YouTube's is whatever the channel wears, which
    /// can be a record's cover; Apple's is a portrait, where it has one.
    private(set) var portrait: String?
    private(set) var loadingPortrait = false
    private(set) var loadingMakers = false
    struct Hands: Equatable {
        let person: GeniusSong.Person
        let songs: [QueueEntry]
        static func == (a: Hands, b: Hands) -> Bool { a.person == b.person && a.songs.map(\.id) == b.songs.map(\.id) }
    }

    /// The cards that can come up at the foot of the player by themselves: the
    /// ones with a picture or a story to tell.
    var showpieces: [PlayerCard] {
        var cards: [PlayerCard] = []
        if artist?.thumbnailUrl != nil { cards.append(.artist) }
        if together != nil { cards.append(.together) }
        if videos != nil { cards.append(.videos) }
        if samples.contains(where: { $0.entry != nil }) { cards.append(.samples) }
        if hands != nil { cards.append(.hands) }
        if similarArtists != nil || playlists != nil { cards.append(.explore) }
        return cards
    }

    struct Sample: Identifiable, Equatable {
        let song: SampledSong
        var entry: QueueEntry?
        var id: String { song.id }
    }

    /// Subscribing here, until the pages themselves are asked for again.
    private var changed: [String: Bool] = [:]
    private var busy: Set<String> = []

    /// One performer and nothing else is what the artist's card already says.
    var hasMakers: Bool {
        loadingMakers || makers.count > 1 || makers.contains { $0.roles != [.performer] }
    }

    /// The few there is room for, with every role among them: a song with six
    /// writers still names its producer.
    var leadMakers: [SongMaker] {
        let shown = 5
        guard makers.count > shown else { return makers }
        var picked = Array(makers.filter { $0.roles.contains(.performer) }.prefix(3))
        let rest = makers.filter { maker in !picked.contains { $0.id == maker.id } }
        let producer = rest.first { $0.roles.contains(.producer) }
        for maker in rest where maker.id != producer?.id && picked.count < shown - (producer == nil ? 0 : 1) {
            picked.append(maker)
        }
        if let producer { picked.append(producer) }
        return makers.filter { maker in picked.contains { $0.id == maker.id } }
    }

    var videos: FeedShelf? {
        artist?.sections.first { $0.layout == "VIDEO" && !$0.items.isEmpty }
    }

    /// Told apart by what they hold: YouTube names the shelves in the
    /// listener's own language.
    var similarArtists: FeedShelf? { shelf { $0.hasPrefix("UC") } }
    var playlists: FeedShelf? { shelf { $0.hasPrefix("VL") || $0.hasPrefix("PL") || $0.hasPrefix("RD") } }

    private func shelf(of matches: (String) -> Bool) -> FeedShelf? {
        artist?.sections.first { shelf in
            shelf.items.count > 1 && shelf.items.allSatisfy { $0.browseId.map(matches) ?? false }
        }
    }

    /// Loads to the end whatever the page does meanwhile; only another song
    /// stops it.
    func want(_ entry: QueueEntry, signedIn: Bool) {
        guard songId != entry.id else { return }
        loading?.cancel()
        loading = Task { await load(entry, signedIn: signedIn) }
    }

    private func load(_ entry: QueueEntry, signedIn: Bool) async {
        guard songId != entry.id else { return }
        songId = entry.id
        makers = []
        samples = []
        episodes = []
        hands = nil
        together = nil
        source = nil
        year = nil
        guard SongInfoLoader.supports(entry) else {
            artist = nil
            portrait = nil
            loadingPortrait = false
            loadingArtist = false
            loadingMakers = false
            return
        }
        let byline = CreditedArtists.split(entry.artist, primaryArtistId: entry.artistId)
        artist = nil
        portrait = nil
        loadingPortrait = true
        loadingArtist = true
        loadingMakers = true

        async let asked = SongPeople.of(entry)
        let page = await Self.artistPage(byline.first)
        // Left for another song on the way: that one asks for itself, and this
        // one has to be able to ask again.
        guard current(entry) else { return }
        artist = page
        loadingArtist = false
        Task { await findPortrait(page, for: entry) }
        let history = ListeningStore.shared.together(with: byline.first?.name ?? entry.artist, songId: entry.videoId)
        // Below this it is not much of a story.
        together = history.plays >= 5 && history.seconds >= 600 ? history : nil

        let people = await asked
        guard current(entry) else { return }
        source = people.source
        year = people.year
        var found = people.makers
        if let page, let lead = found.firstIndex(where: { $0.id == SongMaker.key(page.title) }) {
            found[lead].browseId = page.browseId
            found[lead].photo = page.thumbnailUrl ?? found[lead].photo
            found[lead].channelId = page.subscription?.channelId
            found[lead].subscribed = page.subscription?.subscribed ?? false
        }
        makers = found
        loadingMakers = false

        // The rest of the performers have only their names.
        for maker in found.filter({ $0.roles.contains(.performer) && $0.browseId == nil }).prefix(3) {
            let known = await Self.lookUp(maker, signedIn: signedIn)
            guard current(entry) else { return }
            if let known, let index = makers.firstIndex(where: { $0.id == maker.id }) { makers[index] = known }
        }

        // The slower services last: what they add is at the foot of things.
        let name = page?.title ?? byline.first?.name ?? ""
        let heard = name.isEmpty ? [] : await ArtistPodcasts.episodes(for: name)
        guard current(entry) else { return }
        episodes = heard
        var sampled = people.samples
        if sampled.isEmpty {
            sampled = await SongSamples.of(
                title: entry.title, artist: byline.first?.name ?? name, seconds: entry.durationSeconds
            )
        }
        guard current(entry) else { return }
        for song in sampled {
            let found = await Self.play(song)
            guard current(entry) else { return }
            samples.append(Sample(song: song, entry: found))
        }
        // Not always the same one of them for the same song.
        guard let person = people.hands.prefix(4).randomElement() else { return }
        var songs: [QueueEntry] = []
        for song in await GeniusSong.songs(
            by: person, besides: entry.title, of: people.makers.first { $0.roles.contains(.performer) }?.name ?? entry.artist
        ).prefix(8) where songs.count < 4 {
            let found = await Self.play(song)
            guard current(entry) else { return }
            if let found { songs.append(found) }
        }
        if songs.count >= 2 { hands = Hands(person: person, songs: songs) }
    }

    private func current(_ entry: QueueEntry) -> Bool {
        guard songId == entry.id else { return false }
        if Task.isCancelled { songId = nil; return false }
        return true
    }

    /// On its own, as nothing else waits for it.
    private func findPortrait(_ page: DetailPageModel?, for entry: QueueEntry) async {
        var art: AppleArtistArt?
        if let page {
            art = await AppleArtistArtRepository.shared.cached(page.browseId)
            if art == nil, !NetworkQuality.shared.constrained {
                let releases = page.sections.flatMap(\.items).filter { $0.browseId?.hasPrefix("MPRE") == true }
                art = await AppleArtistArtRepository.shared.art(
                    browseId: page.browseId, name: page.title, titles: page.songs.map(\.title) + releases.map(\.title)
                )
            }
        }
        guard songId == entry.id else { return }
        portrait = art?.hero.url(width: 1200, format: "jpg") ?? page?.thumbnailUrl
        loadingPortrait = false
    }

    private static func artistPage(_ credit: ArtistCredit?) async -> DetailPageModel? {
        guard let credit else { return nil }
        var id = credit.browseId
        if id == nil { id = await match(credit.name)?.browseId }
        guard let id, let page = try? await InnertubeDetail.shared.browseArtist(browseId: id),
              !page.title.isEmpty else { return nil }
        return page
    }

    private static func match(_ name: String) async -> SearchHitDTO? {
        let hits = (try? await InnertubeSearch.shared.search(name, scope: "artists")) ?? []
        return AppModel.artistMatch(name, in: hits)
    }

    /// The sampled song as YouTube Music has it: same title, same artist, or
    /// none, since a cover in its place would be the wrong recording.
    private static func play(_ song: SampledSong) async -> QueueEntry? {
        let hits = (try? await InnertubeSearch.shared.search("\(song.title) \(song.artist)", scope: "songs")) ?? []
        let title = AppleArtistArtRepository.matchKey(song.title), artist = AppleArtistArtRepository.matchKey(song.artist)
        return hits.first { hit in
            hit.videoId != nil && AppleArtistArtRepository.matchKey(hit.title).hasPrefix(title)
                && AppleArtistArtRepository.matchKey(hit.asEntry().artist).contains(artist)
        }?.asEntry()
    }

    private static func lookUp(_ maker: SongMaker, signedIn: Bool) async -> SongMaker? {
        guard let hit = await match(maker.name), let id = hit.browseId else { return nil }
        var known = maker
        known.browseId = id
        known.photo = hit.thumbnailUrl ?? maker.photo
        if signedIn, let page = try? await InnertubeDetail.shared.browseArtist(browseId: id) {
            known.channelId = page.subscription?.channelId
            known.subscribed = page.subscription?.subscribed ?? false
        }
        return known
    }

    // MARK: Subscribing

    func subscribed(_ channelId: String, _ asLoaded: Bool) -> Bool { changed[channelId] ?? asLoaded }
    func isBusy(_ channelId: String) -> Bool { busy.contains(channelId) }

    func toggle(_ channelId: String, name: String, asLoaded: Bool, toast: ToastCenter) async {
        guard busy.insert(channelId).inserted else { return }
        defer { busy.remove(channelId) }
        let was = subscribed(channelId, asLoaded)
        changed[channelId] = !was
        if let failure = await LibraryActions.setSubscribed(channelId: channelId, subscribed: !was) {
            changed[channelId] = was
            toast.show(String(localized: "Couldn’t update subscription: \(failure)"), kind: .failure)
        } else {
            toast.show(was ? String(localized: "Unsubscribed from \(name)") : String(localized: "Subscribed to \(name)"))
        }
    }
}
