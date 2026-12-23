import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Models

/// The kind of a Top Picks card, matching upstream `TopPickKind`.
/// Each kind has its own artwork treatment and its own line above the title.
enum TopPickKind: String, Codable, Hashable {
    /// The newest single or album from one of the listener's top artists.
    case latestRelease
    /// The account's own station — YouTube's My Supermix.
    case personalStation
    /// A mood station, chosen for the time of day.
    case mood
    /// An artist's Mix: the artist and the people their fans also play.
    case artistAndSimilar
    /// One artist on their own, their catalogue shuffled.
    case featuredArtist
    /// YouTube's New Release Mix, billed by the artists in it.
    case newReleaseMix
    /// Music the listener hasn't played yet — YouTube's Discover Mix.
    case discoveryStation
}

/// One card of the Top Picks row.
///
/// Holds only what the card shows and what a tap needs. The queue behind a
/// station is fetched when the card is tapped, never ahead of time, so the row
/// costs nothing beyond the requests that built it.
struct TopPick: Codable, Hashable, Identifiable {
    let kind: TopPickKind
    /// The release, artist or mix name. Empty where the card names itself.
    var title: String = ""
    /// The line under the title: the release's artist, or the artists a mix is made of.
    var subtitle: String = ""
    /// The small coloured line above the title — "Made for You", "Featuring …".
    var eyebrow: String = ""
    /// The artwork URL for photo cards.
    var imageUrl: String?
    /// The page a tap opens or fetches for a release, mix, or artist card.
    var browseId: String?
    /// The real track a station or artist card starts its radio from.
    var seedVideoId: String?
    /// The seed track's title and artist, for the queue entry.
    var seedTitle: String = ""
    var seedArtist: String = ""
    /// A mood category's params, for a mood card.
    var moodParams: String?
    /// The mood's identifier: a FindYourMood rawValue for new picks, or a
    /// HomeMood display name on rows stored by the previous port.
    var moodName: String = ""
    /// The listener's own genres, as hints steering a mood station toward
    /// their scene. Port of upstream TopPick.hints.
    var moodGenreHints: [String]? = nil
    /// The artist a release or artist card is billed under.
    /// Optional so rows written by the previous port remain decodable.
    var artistName: String? = nil
    /// The artist's channel, for fetching the catalogue when a card is tapped.
    var artistBrowseId: String? = nil
    /// Related artists' artwork for an artist-and-similar collage.
    var relatedImageUrls: [String]? = nil
    /// History to leave out of a discovery station's queue.
    var excludeVideoIds: [String]? = nil

    var id: String {
        "\(kind.rawValue):\(browseId ?? seedVideoId ?? moodParams ?? title)"
    }

    // The row is kept between launches, and its captions with it, so the
    // app's own words are looked up when a card is drawn. A saved row then
    // follows a change of language.

    /// The line above the title, in the language in use now.
    var displayEyebrow: String {
        switch kind {
        case .personalStation, .newReleaseMix, .discoveryStation:
            return String(localized: "Made for You")
        case .mood:
            return String(localized: "Mood for You")
        case .artistAndSimilar, .featuredArtist:
            return String(localized: "Featuring \(artistName ?? title)")
        case .latestRelease:
            guard let artistName, !artistName.isEmpty else { return String(localized: "New release") }
            return String(localized: "New from \(artistName)")
        }
    }

    /// The line under the title, in the language in use now.
    var displaySubtitle: String {
        if let fym = findYourMood { return fym.line }
        if let hm = homeMood { return hm.line }
        return subtitle
    }

    /// The mood behind a mood card, from the full Find Your Mood set. New
    /// picks store the rawValue; rows stored by the previous port carry a
    /// HomeMood display name, which is matched as a fallback.
    var findYourMood: FindYourMood? {
        guard kind == .mood else { return nil }
        if let direct = FindYourMood.allCases.first(where: { $0.rawValue == moodName }) {
            return direct
        }
        // Backward compatibility: a stored HomeMood display name ("Energize",
        // "Feel Good", ...) maps to the FindYourMood case with the same rawValue.
        if let hm = HomeMood.allCases.first(where: { $0.displayName == moodName }) {
            return FindYourMood(rawValue: hm.rawValue)
        }
        return nil
    }

    /// The mood behind a mood card, in the old seven-mood set. Kept so rows
    /// stored by the previous port still decode and draw.
    var homeMood: HomeMood? {
        kind == .mood ? HomeMood.allCases.first { $0.displayName == moodName } : nil
    }

    /// The mood behind a mood card. Prefers the full FindYourMood set; falls
    /// back to HomeMood for rows stored by the previous port.
    var mood: HomeMood? { homeMood }
}

// MARK: - Mood categories

/// YouTube Music's mood category ids, by the Apple Music mood they back.
/// Port of upstream `TopPickMood` params (TopPicks.kt). The id is the same in
/// every interface language — the label beside it is not — so a mood is found
/// by this alone.
enum HomeMood: String, CaseIterable, Codable {
    case energy, relax, feelingBlue, feelGood, focus, heartbreak, love

    var params: String {
        switch self {
        case .energy:     return "ggMPOg1uX2lRZUZiMnNrQnJW" // Energize
        case .relax:      return "ggMPOg1uX1JOQWZFeDByc2Jm" // Chill
        case .feelingBlue: return "ggMPOg1uX0JLQ0gySWZKZVY1" // Sad
        case .feelGood:   return "ggMPOg1uXzZQbDB5eThLRTQ3" // Feel good
        case .focus:      return "ggMPOg1uX0NvNGNhWThMYWRh" // Focus
        case .heartbreak: return "ggMPOg1uX0JLQ0gySWZKZVY1" // Sad
        case .love:       return "ggMPOg1uX0FzQ2FhZWtUY211" // Romance
        }
    }

    var displayName: String {
        switch self {
        case .energy:      return "Energize"
        case .relax:       return "Relax"
        case .feelingBlue: return "Feeling Blue"
        case .feelGood:    return "Feel Good"
        case .focus:       return "Focus"
        case .heartbreak:  return "Heartbreak"
        case .love:        return "Love"
        }
    }

    var line: String {
        switch self {
        case .energy:      return String(localized: "Upbeat hits to power through")
        case .relax:       return String(localized: "Unwind with calm favourites")
        case .feelingBlue: return String(localized: "Songs for a quiet moment")
        case .feelGood:    return String(localized: "Happy tunes to lift your mood")
        case .focus:       return String(localized: "Concentration-friendly picks")
        case .heartbreak:  return String(localized: "For when you need a good cry")
        case .love:        return String(localized: "Romantic tracks for two")
        }
    }

    var backgroundColor: Color {
        switch self {
        case .energy:      return Color(red: 0.12, green: 0.74, blue: 0.22)
        case .relax:       return Color(red: 0.19, green: 0.69, blue: 0.95)
        case .feelingBlue: return Color(red: 0.15, green: 0.23, blue: 0.70)
        case .feelGood:    return Color(red: 0.95, green: 0.66, blue: 0.00)
        case .focus:       return Color(red: 0.95, green: 0.52, blue: 0.00)
        case .heartbreak:  return Color(red: 0.92, green: 0.21, blue: 0.13)
        case .love:        return Color(red: 0.95, green: 0.30, blue: 0.63)
        }
    }

    var strokeColor: Color {
        switch self {
        case .energy:      return Color(red: 0.89, green: 0.96, blue: 0.64)
        case .relax:       return Color(red: 0.71, green: 0.91, blue: 1.00)
        case .feelingBlue: return Color(red: 0.42, green: 0.77, blue: 1.00)
        case .feelGood:    return Color(red: 1.00, green: 0.91, blue: 0.63)
        case .focus:       return Color(red: 1.00, green: 0.84, blue: 0.64)
        case .heartbreak:  return Color(red: 1.00, green: 0.65, blue: 0.56)
        case .love:        return Color(red: 1.00, green: 0.72, blue: 0.86)
        }
    }

    /// The browse id for YouTube Music's Moods & moments category page.
    static let categoryBrowseId = "FEmusic_moods_and_genres_category"
}

/// A mood at random, leaning on the hour: most of the time one that suits it
/// (Focus mid-morning, Love late in the evening), sometimes any of them.
/// Uses the full Find Your Mood set — all 28 values, not just the seven core
/// moods — as upstream's `moodFor` draws from the full TopPickMood enum.
/// Port of upstream `moodFor` (TopPicks.kt).
func moodForToday(now: Date = Date(), random: inout some RandomNumberGenerator) -> FindYourMood {
    let hour = Calendar.current.component(.hour, from: now)
    let suited: [FindYourMood]
    switch hour {
    case 5...8:   suited = [.energy, .feelGood, .focus]
    case 9...11:  suited = [.focus, .feelGood, .energy]
    case 12...16: suited = [.feelGood, .focus, .energy, .relax]
    case 17...19: suited = [.energy, .feelGood, .relax]
    case 20...22: suited = [.love, .relax, .heartbreak, .feelGood]
    default:      suited = [.relax, .feelingBlue, .heartbreak, .love]
    }
    if Double.random(in: 0..<1, using: &random) < 0.7 {
        return suited.randomElement(using: &random) ?? .feelGood
    }
    return FindYourMood.allCases.randomElement(using: &random) ?? .feelGood
}

// MARK: - Builder

/// Builds Home's "Top Picks for You" row out of the home feed, the account's
/// history, and real artist landing pages.
///
/// Port of upstream `TopPicks.build` (TopPicks.kt), using the bridges available
/// to the Apple app: artist pages supply releases, artwork, related artists,
/// stats and top-song seeds; Home or Mixed for You supplies the stations; the
/// local Replay chart supplies taste when signed out; and a fixed mood category
/// id costs nothing until tapped. Apple Music photo lookups are not invented
/// here — a card with no real action behind it is left out rather than filled
/// with a placeholder.
@MainActor
enum TopPicksBuilder {

    /// How many picks the row carries at most.
    private static let maxPicks = 8
    /// How many artist pages get fetched — and so can supply a card.
    private static let artistCount = 3
    /// How far down the listener's chart those artists are drawn from.
    private static let artistPool = 10

    // Affinity: the long memory of what the listener actually plays, decayed
    // each build so a burst fades and steady taste stays. Port of upstream
    // TopPicks.kt AFFINITY_DECAY / AFFINITY_WEIGHT / AFFINITY_LIMIT.
    private static let affinityDecay = 0.6
    private static let affinityWeight = 1.5
    private static let affinityLimit = 200
    private static let playsCap = 50

    private struct ArtistCandidate: Hashable {
        let name: String
        let browseId: String
        let thumbnailUrl: String?
    }

    private struct ArtistCard {
        let candidate: ArtistCandidate
        let page: DetailPageModel

        var name: String { page.title.isEmpty ? candidate.name : page.title }
        var imageUrl: String? { page.thumbnailUrl ?? candidate.thumbnailUrl }
        var topSong: DetailPageModel.SongPayload? { page.songs.first }

        /// "Fans might also like" is a shelf of UC pages on the artist landing
        /// page. Keep the names distinct so a Topic channel cannot become a
        /// second face for the same artist.
        var related: [ShelfCard] {
            var seen = Set<String>([normalizedArtistName(name)])
            let items = page.sections.flatMap { $0.items }.filter { item in
                guard let browseId = item.browseId,
                      browseId.hasPrefix("UC"), browseId != candidate.browseId else { return false }
                let key = normalizedArtistName(item.title)
                return !key.isEmpty && seen.insert(key).inserted
            }
            return Array(items.prefix(4))
        }
    }

    /// Builds the row from the home feed, the account's history, and the
    /// landing pages of the listener's highest-ranked artists. The latter are
    /// real YouTube pages: their releases, photos, related artists, stats and
    /// top songs supply both the caption and the action behind each card.
    ///
    /// `recent` remembers releases and artists from earlier rows. Fresh
    /// artists and releases win when available, but stations and the mood are
    /// not dropped just because they were shown before; that is what used to
    /// leave a row with only two cards on a sparse feed.
    /// What one build produces: the row, plus the learned affinity the next
    /// build reads. Port of upstream `TopPicks.Build`.
    struct BuildResult {
        let picks: [TopPick]
        let affinity: [String: Double]
    }

    static func build(
        shelves: [FeedShelf],
        history: [YouTubeSong],
        recent: [String] = [],
        affinity: [String: Double] = [:],
        now: Date = Date()
    ) async -> BuildResult {
        var rng = SystemRandomNumberGenerator()
        let shown = Set(recent)
        // This month's Replay chart: the app's own taste signal, second to the
        // account's history when signed in and all there is signed out. Port
        // of upstream `localTaste` (MainViewModel.kt).
        let month = ListeningStore.shared.summary(period: .thisMonth, includeGenres: true)
        let local = month
        let mixes = await loadMixes(shelves: shelves)
        // Learn first, then rank against what was learned, so today's listening
        // moves the row even when the history request came back empty.
        let learned = updateAffinity(previous: affinity, history: history, local: local)
        let ranked = rankArtists(history: history, shelves: shelves, local: local, affinity: learned)
        let recentArtists = Set(recent.compactMap { signature -> String? in
            guard signature.hasPrefix("artist:") else { return nil }
            return String(signature.dropFirst("artist:".count))
        })
        let picked = selectArtists(
            Array(ranked.prefix(artistPool)),
            count: artistCount,
            recent: recentArtists,
            random: &rng
        )
        let pages = await fetchArtistPages(for: picked)
        var seenNames = Set<String>()
        let artists = picked.indices.compactMap { index -> ArtistCard? in
            guard let page = pages[index] else { return nil }
            let artist = ArtistCard(candidate: picked[index], page: page)
            return seenNames.insert(normalizedArtistName(artist.name)).inserted ? artist : nil
        }

        // The lead is always a real release when one is available. The rest
        // follow Android's card mix: personal, mood, two artist treatments,
        // New Release Mix, and discovery, with one card per artist.
        let lead = latestRelease(in: shelves, artists: artists, shown: shown)
        var preUsed = Set<String>()
        if let lead = lead, let artist = lead.artistName {
            preUsed.insert(normalizedArtistName(artist))
        }
        let cards: [TopPick?] = [
            personalStation(mixes: mixes, history: history, shelves: shelves, local: local, artists: artists),
            moodPick(now: now, local: local, random: &rng),
            artists.first.flatMap { andSimilar($0) },
            artists.dropFirst().first.flatMap { featured($0) },
            mixes["new release"].map { newReleaseMix($0) },
            artists.dropFirst(2).first.flatMap { andSimilar($0) },
            discoveryStation(mixes: mixes, artists: artists, history: history, shelves: shelves, local: local),
        ]
        let rest = onePerArtist(cards: cards, preUsed: preUsed).shuffled(using: &rng)
        let picks = Array(([lead].compactMap { $0 } + rest).prefix(maxPicks))
        return BuildResult(picks: picks, affinity: learned)
    }

    /// The next build's affinity map: yesterday's scores decayed, then each
    /// artist in [history] credited by recency and each artist in the local
    /// chart credited by position and play count. Port of upstream
    /// `updateAffinity` (TopPicks.kt).
    ///
    /// Decaying before crediting is what makes it learn rather than total: a
    /// month of steady listening stays near the top, a burst of one album fades
    /// back over a few builds, and the row follows.
    static func updateAffinity(
        previous: [String: Double],
        history: [YouTubeSong],
        local: ReplaySummary
    ) -> [String: Double] {
        var next: [String: Double] = [:]
        for (id, score) in previous {
            if id.hasPrefix("UC"), score > 0 {
                next[id] = score * affinityDecay
            }
        }
        for (index, song) in history.enumerated() {
            guard let id = song.artistId, id.hasPrefix("UC") else { continue }
            let recency = 1.0 - Double(index) / Double(max(history.count, 1))
            next[id] = (next[id] ?? 0) + 1.0 + recency * 0.75
        }
        for (index, artist) in local.artists.enumerated() {
            guard let id = artist.browseId, id.hasPrefix("UC") else { continue }
            let position = Double(local.artists.count - index)
            let plays = Double(min(artist.plays, playsCap))
            next[id] = (next[id] ?? 0) + position * 0.5 + plays * 0.2
        }
        return next
            .filter { $0.value > 0.01 }
            .sorted { $0.value > $1.value }
            .prefix(affinityLimit)
            .reduce(into: [String: Double]()) { $0[$1.key] = $1.value }
    }

    /// Home's mixes first, then the Mixed for You page when Home did not carry
    /// any. This is the same fallback as Android's `findMixes` and gives a
    /// signed-in account its stations even on a sparse Home response.
    private static func loadMixes(shelves: [FeedShelf]) async -> [String: ShelfCard] {
        // Which mix is which is only in its English name.
        var names: [String: String] = [:]
        if Innertube.shared.currentLanguage != "en" {
            let english = (try? await InnertubeFeed.shared.inEnglish(mixes: true)) ?? []
            for card in english.flatMap(\.items) {
                if let id = card.browseId { names[id.removePrefix("VL")] = card.title }
            }
        }
        let onHome = findMixes(in: shelves, names: names)
        if onHome.count == 3 { return onHome }
        let madeForYou = (try? await InnertubeFeed.shared.madeForYou()) ?? []
        return onHome.merging(findMixes(in: madeForYou, names: names)) { current, _ in current }
    }

    /// The account's mixes, by the kind their title names. All of them are
    /// `RDTMAK…` playlists, so the id says "a mix" but not which. `names` holds
    /// the English titles by id, where the page itself is in another language.
    private static func findMixes(in shelves: [FeedShelf], names: [String: String]) -> [String: ShelfCard] {
        let all = shelves.flatMap { $0.items }.filter { item in
            guard let browseId = item.browseId else { return false }
            return browseId.removePrefix("VL").hasPrefix("RDTMAK")
        }
        guard !all.isEmpty else { return [:] }
        var found: [String: ShelfCard] = [:]
        for item in all {
            let title = (item.browseId.flatMap { names[$0.removePrefix("VL")] } ?? item.title).lowercased()
            let kind: String?
            if title.contains("supermix") { kind = "supermix" }
            else if title.contains("discover") { kind = "discover" }
            else if title.contains("new release") { kind = "new release" }
            else { kind = nil }
            if let kind, found[kind] == nil { found[kind] = item }
        }
        if found.isEmpty, let first = all.first { found["supermix"] = first }
        return found
    }

    /// Rank channel-backed artists from history, the local Replay chart, Home's
    /// own artist cards, and learned affinity. A bare name is not enough: a
    /// card needs a UC page to open and a real seed or catalogue to play.
    private static func rankArtists(
        history: [YouTubeSong],
        shelves: [FeedShelf],
        local: ReplaySummary,
        affinity: [String: Double] = [:]
    ) -> [ArtistCandidate] {
        struct Scored {
            let candidate: ArtistCandidate
            var score: Double
        }
        var scores: [String: Scored] = [:]

        func credit(_ id: String?, _ name: String, _ thumbnailUrl: String?, _ weight: Double) {
            guard let id = id, id.hasPrefix("UC") else { return }
            let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned.caseInsensitiveCompare("Various Artists") != .orderedSame else { return }
            if var existing = scores[id] {
                existing.score += weight
                scores[id] = existing
            } else {
                scores[id] = Scored(
                    candidate: ArtistCandidate(name: cleaned, browseId: id, thumbnailUrl: thumbnailUrl),
                    score: weight
                )
            }
        }

        for (index, song) in history.enumerated() {
            let recency = 1.0 - Double(index) / Double(max(history.count, 1))
            credit(song.artistId, song.artist, song.thumbnailUrl, 1.0 + recency * 0.5)
        }
        // Replay is the second opinion when signed in and the primary taste
        // signal when there is no account history, just as Android's LocalTaste.
        for (index, artist) in local.artists.enumerated() {
            let position = Double(local.artists.count - index)
            let plays = Double(min(artist.plays, playsCap))
            credit(artist.browseId, artist.name, artist.art, position * 0.5 + plays * 0.2)
        }
        for item in shelves.flatMap({ $0.items }) {
            credit(item.browseId, item.title, item.thumbnailUrl, 0.35)
        }
        // Affinity is the long memory: built from past history and charts,
        // decayed each build, and only reinforces artists still present in one
        // of today's signals.
        if !affinity.isEmpty {
            for (id, var scored) in scores {
                if let bonus = affinity[id], bonus > 0 {
                    scored.score += bonus * affinityWeight
                    scores[id] = scored
                }
            }
        }
        return scores.values.sorted { $0.score > $1.score }.map { $0.candidate }
    }

    /// Draw fresh artists first, weighted toward the top of the chart, and
    /// only fall back to recently shown names when the fresh pool is too small.
    private static func selectArtists(
        _ ranked: [ArtistCandidate],
        count: Int,
        recent: Set<String>,
        random: inout some RandomNumberGenerator
    ) -> [ArtistCandidate] {
        guard count > 0, !ranked.isEmpty else { return [] }
        let fresh = ranked.filter { !recent.contains($0.browseId) }
        let stale = ranked.filter { recent.contains($0.browseId) }
        var picked = weightedSample(fresh, count: count, random: &random)
        if picked.count < count {
            picked.append(contentsOf: weightedSample(stale, count: count - picked.count, random: &random))
        }
        return picked
    }

    private static func weightedSample(
        _ ranked: [ArtistCandidate],
        count: Int,
        random: inout some RandomNumberGenerator
    ) -> [ArtistCandidate] {
        var pool = ranked
        var picked: [ArtistCandidate] = []
        while picked.count < count, !pool.isEmpty {
            let total = Double(pool.count * (pool.count + 1) / 2)
            var roll = Double.random(in: 0..<total, using: &random)
            var selected = pool.count - 1
            for index in pool.indices {
                roll -= Double(pool.count - index)
                if roll <= 0 {
                    selected = index
                    break
                }
            }
            picked.append(pool.remove(at: selected))
        }
        return picked
    }

    /// Fetch the selected landing pages together; a failed page simply loses
    /// its cards while the other real pages still fill the row.
    private static func fetchArtistPages(for candidates: [ArtistCandidate]) async -> [DetailPageModel?] {
        guard !candidates.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, DetailPageModel?).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask { @MainActor in
                    let page = try? await InnertubeDetail.shared.browseArtist(browseId: candidate.browseId)
                    return (index, page)
                }
            }
            var pages: [DetailPageModel?] = Array(repeating: nil, count: candidates.count)
            for await (index, page) in group {
                pages[index] = page
            }
            return pages
        }
    }

    private static func personalStation(
        mixes: [String: ShelfCard],
        history: [YouTubeSong],
        shelves: [FeedShelf],
        local: ReplaySummary,
        artists: [ArtistCard]
    ) -> TopPick? {
        if let supermix = mixes["supermix"] {
            return TopPick(
                kind: .personalStation,
                title: "", subtitle: "",
                eyebrow: String(localized: "Made for You"),
                imageUrl: supermix.thumbnailUrl,
                browseId: supermix.browseId
            )
        }
        if let top = local.songs.first(where: { !$0.id.isEmpty }) {
            return seedStation(
                kind: .personalStation,
                videoId: top.id,
                title: top.title,
                artist: top.artist,
                imageUrl: top.art
            )
        }
        if let top = history.first(where: { !$0.videoId.isEmpty }) {
            return seedStation(
                kind: .personalStation,
                videoId: top.videoId,
                title: top.title,
                artist: top.artist,
                imageUrl: top.thumbnailUrl
            )
        }
        if let track = firstTrack(in: shelves), let videoId = track.videoId {
            return seedStation(
                kind: .personalStation,
                videoId: videoId,
                title: track.title,
                artist: track.subtitle ?? "",
                imageUrl: track.thumbnailUrl
            )
        }
        if let seed = artists.first?.topSong {
            return seedStation(
                kind: .personalStation,
                videoId: seed.videoId,
                title: seed.title,
                artist: seed.artist,
                imageUrl: artists.first?.imageUrl
            )
        }
        return nil
    }

    /// A mood at random, leaning on the hour, from the full Find Your Mood set
    /// (all 28 values, not just the seven core moods). The listener's own
    /// genres ride along as hints so the station steers toward their scene.
    /// Port of upstream `moodPick` (TopPicks.kt).
    private static func moodPick(now: Date, local: ReplaySummary, random: inout some RandomNumberGenerator) -> TopPick {
        let mood = moodForToday(now: now, random: &random)
        let genreHints = local.genres.prefix(3).map { $0.name.lowercased() }
        return TopPick(
            kind: .mood,
            title: mood.displayName.localizedLabel,
            subtitle: mood.line,
            eyebrow: String(localized: "Mood for You"),
            moodParams: mood.params,
            moodName: mood.rawValue,
            moodGenreHints: genreHints.isEmpty ? nil : Array(genreHints)
        )
    }

    private static func newReleaseMix(_ mix: ShelfCard) -> TopPick {
        TopPick(
            kind: .newReleaseMix,
            title: mix.title,
            subtitle: mix.subtitle ?? "",
            eyebrow: String(localized: "Made for You"),
            imageUrl: mix.thumbnailUrl,
            browseId: mix.browseId
        )
    }

    /// An artist radio with up to two related faces from the same real page.
    private static func andSimilar(_ artist: ArtistCard) -> TopPick? {
        guard let seed = artist.topSong else { return nil }
        let relatedImages = artist.related.compactMap { $0.thumbnailUrl }.prefix(2)
        return TopPick(
            kind: .artistAndSimilar,
            title: artist.name,
            subtitle: "",
            eyebrow: String(localized: "Featuring \(artist.name)"),
            imageUrl: artist.imageUrl,
            browseId: artist.candidate.browseId,
            seedVideoId: seed.videoId,
            seedTitle: seed.title,
            seedArtist: seed.artist,
            artistName: artist.name,
            artistBrowseId: artist.candidate.browseId,
            relatedImageUrls: relatedImages.isEmpty ? nil : Array(relatedImages)
        )
    }

    /// One artist's own catalogue, shuffled when tapped.
    private static func featured(_ artist: ArtistCard) -> TopPick? {
        guard let seed = artist.topSong else { return nil }
        return TopPick(
            kind: .featuredArtist,
            title: artist.name,
            subtitle: artist.page.monthlyListenerCount ?? artist.page.subscriberCountText ?? "",
            eyebrow: String(localized: "Featuring \(artist.name)"),
            imageUrl: artist.imageUrl,
            browseId: artist.candidate.browseId,
            seedVideoId: seed.videoId,
            seedTitle: seed.title,
            seedArtist: seed.artist,
            artistName: artist.name,
            artistBrowseId: artist.candidate.browseId
        )
    }

    private static func discoveryStation(
        mixes: [String: ShelfCard],
        artists: [ArtistCard],
        history: [YouTubeSong],
        shelves: [FeedShelf],
        local: ReplaySummary
    ) -> TopPick? {
        let heard = history.map { $0.videoId } + local.songs.map { $0.id }
        let excluded = Array(heard.prefix(200))
        if let discover = mixes["discover"] {
            return TopPick(
                kind: .discoveryStation,
                title: "", subtitle: "",
                eyebrow: String(localized: "Made for You"),
                imageUrl: discover.thumbnailUrl,
                browseId: discover.browseId,
                excludeVideoIds: excluded.isEmpty ? nil : excluded
            )
        }
        if let artist = artists.first, let seed = artist.topSong {
            return TopPick(
                kind: .discoveryStation,
                title: "", subtitle: "",
                eyebrow: String(localized: "Made for You"),
                imageUrl: artist.imageUrl,
                seedVideoId: seed.videoId,
                seedTitle: seed.title,
                seedArtist: seed.artist,
                artistName: artist.name,
                artistBrowseId: artist.candidate.browseId,
                excludeVideoIds: excluded.isEmpty ? nil : excluded
            )
        }
        // A signed-out feed can still offer a real track radio even when it
        // has no artist channel or Discover Mix. Do not reuse the personal
        // station's seed or a track the listener already has in history.
        var unavailable = Set(heard)
        if let personal = local.songs.first(where: { !$0.id.isEmpty }) {
            unavailable.insert(personal.id)
        } else if let personal = history.first(where: { !$0.videoId.isEmpty }) {
            unavailable.insert(personal.videoId)
        } else if let first = firstTrack(in: shelves), let videoId = first.videoId {
            unavailable.insert(videoId)
        }
        if let track = local.songs.first(where: { !$0.id.isEmpty && !unavailable.contains($0.id) }) {
            return seedStation(
                kind: .discoveryStation,
                videoId: track.id,
                title: track.title,
                artist: track.artist,
                imageUrl: track.art,
                excludeVideoIds: excluded.isEmpty ? nil : excluded
            )
        }
        if let track = firstTrack(in: shelves, excluding: unavailable), let videoId = track.videoId {
            return seedStation(
                kind: .discoveryStation,
                videoId: videoId,
                title: track.title,
                artist: track.subtitle ?? "",
                imageUrl: track.thumbnailUrl,
                excludeVideoIds: excluded.isEmpty ? nil : excluded
            )
        }
        return nil
    }

    private static func seedStation(
        kind: TopPickKind,
        videoId: String,
        title: String,
        artist: String,
        imageUrl: String?,
        excludeVideoIds: [String]? = nil
    ) -> TopPick {
        TopPick(
            kind: kind,
            title: "", subtitle: "",
            eyebrow: String(localized: "Made for You"),
            imageUrl: imageUrl,
            seedVideoId: videoId,
            seedTitle: title,
            seedArtist: artist,
            excludeVideoIds: excludeVideoIds
        )
    }

    private static func firstTrack(in shelves: [FeedShelf], excluding: Set<String> = []) -> ShelfCard? {
        shelves.flatMap { $0.items }.first { item in
            guard let videoId = item.videoId, !videoId.isEmpty else { return false }
            return !excluding.contains(videoId)
        }
    }

    /// Keep the first card for each normalized artist name. Cards without an
    /// artist (moods and stations) always pass.
    private static func onePerArtist(cards: [TopPick?], preUsed: Set<String>) -> [TopPick] {
        var used = preUsed
        return cards.compactMap { card in
            guard let card = card else { return nil }
            guard let artist = card.artistName else { return card }
            let key = normalizedArtistName(artist)
            guard !key.isEmpty else { return card }
            return used.insert(key).inserted ? card : nil
        }
    }

    /// The newest release on the selected artist pages, with Home's release
    /// shelves as a fallback when no artist page was available.
    private static func latestRelease(
        in shelves: [FeedShelf],
        artists: [ArtistCard],
        shown: Set<String>
    ) -> TopPick? {
        struct Candidate {
            let year: Int
            let single: Bool
            let card: ShelfCard
            let artist: String
            let artistBrowseId: String?
            let rank: Int
        }
        var candidates: [Candidate] = []

        func append(_ item: ShelfCard, artist: String, artistBrowseId: String?, rank: Int) {
            guard let browseId = item.browseId, browseId.hasPrefix("MPRE") else { return }
            let subtitle = item.subtitle ?? ""
            candidates.append(Candidate(
                year: yearOf(subtitle),
                single: subtitleParts(subtitle).contains { ["single", "ep"].contains(PageWords.shared.kind(segment: $0)) },
                card: item,
                artist: artist,
                artistBrowseId: artistBrowseId,
                rank: rank
            ))
        }

        for (rank, artist) in artists.enumerated() {
            for shelf in artist.page.sections {
                if let item = shelf.items.first(where: { $0.browseId?.hasPrefix("MPRE") == true }) {
                    append(item, artist: artist.name, artistBrowseId: artist.candidate.browseId, rank: rank)
                }
            }
        }
        if candidates.isEmpty {
            for (rank, shelf) in shelves.enumerated() {
                if let item = shelf.items.first(where: { $0.browseId?.hasPrefix("MPRE") == true }) {
                    append(item, artist: artistFromSubtitle(item.subtitle), artistBrowseId: nil, rank: rank)
                }
            }
        }

        let ordered = candidates.sorted { a, b in
            if a.year != b.year { return a.year > b.year }
            if a.single != b.single { return a.single }
            return a.rank < b.rank
        }
        let best = ordered.first { candidate in
            !shown.contains("release:\(candidate.card.browseId ?? candidate.card.title)")
        } ?? ordered.first
        guard let best = best else { return nil }
        let artist = best.artist
        return TopPick(
            kind: .latestRelease,
            title: best.card.title,
            subtitle: best.card.subtitle ?? "",
            eyebrow: artist.isEmpty ? String(localized: "New release") : String(localized: "New from \(artist)"),
            imageUrl: best.card.thumbnailUrl,
            browseId: best.card.browseId,
            artistName: artist.isEmpty ? nil : artist,
            artistBrowseId: best.artistBrowseId
        )
    }

    private static func artistFromSubtitle(_ subtitle: String?) -> String {
        // Home writes "Album • Artist": the kind of release comes first.
        subtitleParts(subtitle ?? "").first { !PageWords.shared.isRelease(segment: $0) } ?? ""
    }

    private static func subtitleParts(_ subtitle: String) -> [String] {
        subtitle.components(separatedBy: "•")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func yearOf(_ subtitle: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: "(?<!\\d)(19|20)\\d{2}(?!\\d)"),
              let match = regex.matches(in: subtitle, range: NSRange(subtitle.startIndex..., in: subtitle)).last,
              let range = Range(match.range, in: subtitle) else { return 0 }
        return Int(subtitle[range]) ?? 0
    }
}

/// Pure normalization shared by the actor-isolated builder and its value-type
/// artist cards; it deliberately has no MainActor isolation.
private func normalizedArtistName(_ name: String) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: " - Topic", with: "", options: .caseInsensitive)
        .lowercased()
}

private extension String {
    func removePrefix(_ prefix: String) -> String {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : self
    }
}

// MARK: - Persistence

/// The day's Top Picks row as stored on disk, so Home can paint it before any
/// request. Rebuilt when the hour changes, as upstream's `topPicksSlot`.
@MainActor @Observable
final class TopPicksStore {
    static let shared = TopPicksStore()

    /// Bumped to v3: the stored row now carries learned affinity, and the key
    /// includes the app language so a row built for one language is never
    /// painted over another language's feed.
    private static let storeKeyPrefix = "home_top_picks_v3"

    private static var storeKey: String {
        let lang = PlatformSettings.shared.getString(key: "app_language", default: "")
        let tag = lang.isEmpty ? Locale.autoupdatingCurrent.identifier : lang
        return "\(storeKeyPrefix):\(tag)"
    }

    private(set) var picks: [TopPick] = []
    private(set) var isLoading = false

    /// The hour the row on screen was built in, e.g. `2026-10-21T15`.
    private var slotShown: String?

    /// The session the row on screen was built under, held in memory only: a
    /// sign-in or sign-out rebuilds the row even inside the same hour,
    /// because the account's own mixes only exist in the new session's feed.
    /// Nil after a launch, when the stored row is still painted and the
    /// first load adopts the caller's session without rebuilding.
    private(set) var builtEpoch: Int?

    private struct Stored: Codable {
        let slot: String
        let picks: [TopPick]
        let recent: [String]
        /// Learned artist affinity, decayed each build. Optional so rows
        /// stored before affinity existed still decode.
        let affinity: [String: Double]?
    }

    private init() { loadStored() }

    /// Which hour of the clock `now` falls in: the date and the hour, 00 to 23.
    private func slot(now: Date = Date()) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour], from: now)
        return String(format: "%04d-%02d-%02dT%02d",
            comps.year ?? 0, comps.month ?? 0, comps.day ?? 0, comps.hour ?? 0)
    }

    private func loadStored() {
        let json = PlatformSettings.shared.getString(key: Self.storeKey, default: "")
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        picks = stored.picks
        slotShown = stored.slot
    }

    private func persist(_ picks: [TopPick], recent: [String], affinity: [String: Double]) {
        let stored = Stored(slot: slot(), picks: picks, recent: recent, affinity: affinity)
        if let data = try? JSONEncoder().encode(stored),
           let json = String(data: data, encoding: .utf8) {
            PlatformSettings.shared.putString(key: Self.storeKey, value: json)
        }
    }

    private func storedMemory() -> (recent: [String], affinity: [String: Double]) {
        let json = PlatformSettings.shared.getString(key: Self.storeKey, default: "")
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
            return ([], [:])
        }
        return (stored.recent, stored.affinity ?? [:])
    }

    /// Loads the row: paints the stored one first, then rebuilds when the
    /// hour has turned or the session has changed. Called when Home appears
    /// and on refresh.
    ///
    /// `history` is a closure rather than a value so the account's history is
    /// only fetched when the row actually rebuilds — Home reappears often
    /// (the Mac rebuilds the page on every sidebar switch) and the row is
    /// usually still current.
    func load(
        shelves: [FeedShelf],
        history: @MainActor () async -> [YouTubeSong],
        force: Bool = false,
        epoch: Int? = nil
    ) async {
        ArtistFacts.learnGenres()
        let currentSlot = slot()
        let sameSession = builtEpoch == nil || builtEpoch == epoch
        if !force, slotShown == currentSlot, !picks.isEmpty, sameSession {
            builtEpoch = epoch
            return
        }
        if picks.isEmpty { isLoading = true }
        defer { isLoading = false }

        let memory = storedMemory()
        let songs = await history()
        let result = await TopPicksBuilder.build(
            shelves: shelves,
            history: songs,
            recent: memory.recent,
            affinity: memory.affinity
        )
        let built = result.picks
        guard !built.isEmpty else { return }
        picks = built
        slotShown = currentSlot
        builtEpoch = epoch

        // Remember what this row carried, so the next build rotates.
        let signatures = built.map { pick in
            switch pick.kind {
            case .latestRelease:  return "release:\(pick.browseId ?? pick.title)"
            case .personalStation: return "personal:\(pick.browseId ?? pick.seedVideoId ?? "")"
            case .mood:            return "mood:\(pick.moodName)"
            case .artistAndSimilar, .featuredArtist:
                return "artistpick:\(pick.artistBrowseId ?? pick.browseId ?? pick.title)"
            case .newReleaseMix:   return "newrelease:\(pick.browseId ?? pick.title)"
            case .discoveryStation: return "discover:\(pick.browseId ?? pick.seedVideoId ?? "")"
            }
        }
        let artistSignatures = built.compactMap { pick -> String? in
            guard let id = pick.artistBrowseId, !id.isEmpty else { return nil }
            return "artist:\(id)"
        }
        let remembered = (signatures + artistSignatures + memory.recent).reduce(into: [String]()) { result, signature in
            if !result.contains(signature) { result.append(signature) }
        }
        persist(built, recent: Array(remembered.prefix(60)), affinity: result.affinity)
    }

    /// Called when the app comes back to the foreground: if the clock has
    /// crossed into a new hour since the row on screen was built, rebuild.
    func refreshIfStale(
        shelves: [FeedShelf],
        history: @MainActor () async -> [YouTubeSong]
    ) async {
        guard slotShown != slot() else { return }
        await load(shelves: shelves, history: history)
    }
}

// MARK: - View

/// The single geometry source for loaded, loading, and skeleton tiles on both
/// iOS and macOS. Keeping this out of the individual views prevents an
/// artwork branch or a placeholder from negotiating a different size.
private enum TopPickMetrics {
    static let ratio: CGFloat = 0.75
    static let fraction: CGFloat = 0.60
    static let maxWidth: CGFloat = 280
    static let spacing: CGFloat = 14
    static let fallbackWidth: CGFloat = 200

    static func width(for available: CGFloat) -> CGFloat {
        guard available > 0 else { return fallbackWidth }
        return min(available * fraction, maxWidth)
    }

    static func height(for width: CGFloat) -> CGFloat {
        width / ratio
    }
}

/// Home's "Top Picks for You": Apple Music's lead row of tall cards, each one
/// a station, a mood, an artist, or a new release picked for this listener.
///
/// Port of upstream `TopPicksShelf` (TopPicksShelf.kt). The upstream draws
/// animated Canvas artwork and Apple Music photos; this port uses the real
/// YouTube artwork and flat colour mood cards supplied by the Apple bridges.
struct TopPicksShelf: View {
    let picks: [TopPick]
    /// The account's name, for "Name's Station". Nil shows "Your Station".
    var listenerName: String? = nil
    var inset: CGFloat = 24

    @State private var width: CGFloat = 0

    private var cardWidth: CGFloat {
        TopPickMetrics.width(for: width)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            FeedSectionHeader(
                title: String(localized: "Top Picks for You"),
                showAll: picks.count > 3 ? { TopPicksPage(picks: picks, listenerName: listenerName) } : nil
            )
            ShelfScroller(inset: inset) {
                LazyHStack(alignment: .top, spacing: TopPickMetrics.spacing) {
                    ForEach(picks) { pick in
                        TopPickButton(pick: pick, listenerName: listenerName, cardWidth: cardWidth)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

/// Every Top Pick at once: the page behind the row's "Show all".
private struct TopPicksPage: View {
    let picks: [TopPick]
    let listenerName: String?

    @State private var width: CGFloat = 0

    private var count: Int {
        max(2, Int((width + TopPickMetrics.spacing) / (220 + TopPickMetrics.spacing)))
    }
    private var side: CGFloat {
        max(1, (width - CGFloat(count - 1) * TopPickMetrics.spacing) / CGFloat(count))
    }

    var body: some View {
        ScrollView {
            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(side), spacing: TopPickMetrics.spacing), count: count),
                spacing: TopPickMetrics.spacing
            ) {
                ForEach(picks) { pick in
                    TopPickButton(pick: pick, listenerName: listenerName, cardWidth: side)
                }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .navigationTitle("Top Picks for You")
    }
}

/// A Top Pick and what tapping it does, shared by the row and its page.
private struct TopPickButton: View {
    let pick: TopPick
    let listenerName: String?
    let cardWidth: CGFloat

    @Environment(PlaybackController.self) private var controller
    @Environment(ToastCenter.self) private var toast
    @State private var loading = false

    var body: some View {
        TopPickCard(
            pick: pick,
            listenerName: listenerName,
            cardWidth: cardWidth,
            isLoading: loading,
            onTap: { Task { await handleTap(pick) } }
        )
    }

    /// What a tap does, by the card's kind: a release or New Release Mix opens
    /// its page, while stations and artist cards start a real queue.
    private func handleTap(_ pick: TopPick) async {
        switch pick.kind {
        case .latestRelease, .newReleaseMix:
            // Navigation is handled by the card's PushLink; nothing to do here.
            break

        case .artistAndSimilar:
            // The landing page's top song is a real radio seed. This is the
            // Apple bridge's equivalent of Android's artist Mix target.
            if let entry = seedEntry(for: pick) {
                controller.playRadio(entry, context: String(localized: "Top Picks"))
            } else {
                await playArtist(pick)
            }

        case .featuredArtist:
            await playArtist(pick)

        case .personalStation:
            if let browseId = pick.browseId, !browseId.isEmpty {
                // A mix playlist: fetch its songs and play them shuffled.
                await playMix(pick, browseId: browseId)
            } else if let entry = seedEntry(for: pick) {
                // A radio off a seed track.
                controller.playRadio(entry, context: String(localized: "Top Picks"))
            }

        case .discoveryStation:
            if let browseId = pick.browseId, !browseId.isEmpty {
                await playMix(pick, browseId: browseId)
            } else {
                await playDiscovery(pick)
            }

        case .mood:
            await playMood(pick)
        }
    }

    private func seedEntry(for pick: TopPick) -> QueueEntry? {
        guard let videoId = pick.seedVideoId, !videoId.isEmpty else { return nil }
        return QueueEntry.youtube(
            videoId: videoId,
            title: pick.seedTitle,
            artist: pick.seedArtist,
            thumbnailUrl: pick.imageUrl,
            artistId: pick.artistBrowseId
        )
    }

    /// A Made for You station that sounds different on every tap. Port of
    /// upstream `freshStation` (TopPicks.kt): a random 30 of the mix, blended
    /// with the radios of 3 random seeds from the last 40 history songs, the
    /// whole thing shuffled to 60. A discovery station drops everything in
    /// the history and the seed artist.
    ///
    /// The mix, the history and the radios are fetched concurrently — a tap
    /// should not wait for three sequential round-trips. If the mix request
    /// fails but there are history seeds, the radios still play.
    private func playMix(_ pick: TopPick, browseId: String) async {
        loading = true
        defer { loading = false }

        let discovery = pick.kind == .discoveryStation

        // Fetch the mix and the history concurrently, as upstream's
        // coroutineScope does. The mix is the core; the history supplies both
        // the radio seeds and the discovery exclusion set.
        async let mixPage: DetailPageModel? = try? await InnertubeDetail.shared.browse(browseId: browseId)
        async let history: [YouTubeSong] = (try? await InnertubeFeed.shared.history()) ?? []

        let historySongs = await history
        let seeds = Array(historySongs.prefix(40).shuffled().prefix(3))

        // Radios fetch concurrently with the mix, sequentially within
        // themselves (three seeds; the parallelism that matters is mix ∥
        // history ∥ radios, not radio ∥ radio).
        async let radioResults: [DetailPageModel.SongPayload] = {
            var all: [DetailPageModel.SongPayload] = []
            for seed in seeds {
                all.append(contentsOf: await PlaylistSuggestions.radio(videoId: seed.videoId))
            }
            return all
        }()

        let mixPageResult = await mixPage
        let mixSongs = mixPageResult?.songs ?? []
        let around = await radioResults

        // If the mix failed and there are no seeds either, there is nothing
        // to play.
        guard !mixSongs.isEmpty || !seeds.isEmpty else {
            toast.show(String(localized: "This mix is empty right now"))
            return
        }

        // Discovery drops everything in the history, not only the card's
        // exclude list — upstream: `history.mapTo(HashSet()) { it.videoId } + pick.exclude`.
        var heard = Set<String>()
        if discovery {
            heard = Set(historySongs.map { $0.videoId })
            heard.formUnion(pick.excludeVideoIds ?? [])
        }
        let seedArtist = discovery ? pick.artistName?.lowercased() : nil

        func keep(_ song: DetailPageModel.SongPayload) -> Bool {
            if discovery {
                if heard.contains(song.videoId) { return false }
                if let seedArtist, song.artist.lowercased().contains(seedArtist) { return false }
            }
            return true
        }

        // The mix is the core: a random 30 of it, filtered for discovery.
        let core = mixSongs.filter(keep).shuffled().prefix(30)
        let coreIds = Set(core.map { $0.videoId })

        // Blend in the radios, de-duplicated against the core and each other.
        var seen = coreIds
        var extra: [DetailPageModel.SongPayload] = []
        for song in around.shuffled() {
            guard extra.count < 60 - core.count else { break }
            guard keep(song), seen.insert(song.videoId).inserted else { continue }
            extra.append(song)
        }

        var station = Array((core + extra).shuffled().prefix(60))

        // Upstream's fallback, for both station kinds: below twelve tracks a
        // filtered station is over before it got going; the whole shuffled mix
        // beats a dead card. (The previous port had this condition inverted,
        // so a Discovery station could play as a handful of songs.)
        if station.count < 12, !mixSongs.isEmpty {
            station = Array(mixSongs.shuffled().prefix(60))
        }
        guard !station.isEmpty else {
            toast.show(String(localized: "This mix is empty right now"))
            return
        }

        let art = mixPageResult?.thumbnailUrl
        let entries = station.map { $0.asEntry(fallbackArt: art) }
        let title = pick.title.isEmpty ? String(localized: "Station") : pick.title
        controller.play(entries, context: title, contextID: browseId, shuffleRequested: true, shuffleStart: true)
    }

    /// Builds a discovery radio from the real seed and leaves out the history
    /// carried by the card. The seed remains a fallback when YouTube returns
    /// no unheard tracks.
    private func playDiscovery(_ pick: TopPick) async {
        guard let videoId = pick.seedVideoId, !videoId.isEmpty else { return }
        loading = true
        defer { loading = false }
        let excluded = Set(pick.excludeVideoIds ?? [])
        let songs = await PlaylistSuggestions.radio(videoId: videoId)
        let entries = songs.filter { !excluded.contains($0.videoId) }.map {
            $0.asEntry(fallbackArt: pick.imageUrl)
        }
        if entries.isEmpty {
            if let entry = seedEntry(for: pick) {
                controller.playRadio(entry, context: String(localized: "Top Picks"))
            } else {
                toast.show(String(localized: "Couldn't play this station"))
            }
            return
        }
        controller.play(
            entries,
            context: String(localized: "Discovery Station"),
            contextID: pick.id,
            shuffleRequested: true,
            shuffleStart: true
        )
    }

    /// Fetches the artist's own top songs and shuffles them. If a page has no
    /// songs, the stored real seed remains a usable radio fallback.
    private func playArtist(_ pick: TopPick) async {
        guard let browseId = pick.artistBrowseId ?? pick.browseId, !browseId.isEmpty else {
            if let entry = seedEntry(for: pick) {
                controller.playRadio(entry, context: String(localized: "Top Picks"))
            }
            return
        }
        loading = true
        defer { loading = false }
        do {
            let page = try await InnertubeDetail.shared.browseArtist(browseId: browseId)
            let entries = page.songs.map { $0.asEntry(fallbackArt: page.thumbnailUrl) }
            if entries.isEmpty {
                if let entry = seedEntry(for: pick) {
                    controller.playRadio(entry, context: String(localized: "Top Picks"))
                } else {
                    toast.show(String(localized: "This artist has no playable songs right now"))
                }
                return
            }
            controller.play(
                entries,
                context: pick.artistName ?? page.title,
                contextID: browseId,
                shuffleRequested: true,
                shuffleStart: true
            )
        } catch {
            AuthController.reportIfSessionExpired(error)
            if let entry = seedEntry(for: pick) {
                controller.playRadio(entry, context: String(localized: "Top Picks"))
            } else {
                toast.show(String(localized: "Couldn't play this artist"))
            }
        }
    }

    private func playMood(_ pick: TopPick) async {
        guard let mood = pick.findYourMood else { return }
        loading = true
        defer { loading = false }
        await MoodStation.play(mood, controller: controller, toast: toast, genreHints: pick.moodGenreHints ?? [])
    }
}

// MARK: - Card

/// One Top Picks card: a tall 3:4 tile with the artwork or a flat colour
/// behind, and the eyebrow, title and subtitle captioned over a scrim at its
/// foot.
private struct TopPickCard: View {
    let pick: TopPick
    let listenerName: String?
    let cardWidth: CGFloat
    let isLoading: Bool
    let onTap: () -> Void

    @Environment(PlaybackController.self) private var controller
    @State private var hovering = false

    private var cardHeight: CGFloat { TopPickMetrics.height(for: cardWidth) }

    /// The card's title, with the personal station named for the listener and
    /// the artist treatment spelled out as on Android.
    private var displayTitle: String {
        if pick.kind == .personalStation {
            if let name = listenerName?.split(separator: " ").first, !name.isEmpty {
                return String(localized: "\(name)'s Station")
            }
            return String(localized: "Your Station")
        }
        if pick.kind == .discoveryStation { return String(localized: "Discovery Station") }
        if pick.kind == .artistAndSimilar {
            return String(localized: "\(pick.artistName ?? pick.title) & Similar Artists")
        }
        if pick.kind == .featuredArtist {
            return pick.artistName ?? pick.title
        }
        return pick.findYourMood?.displayName.localizedLabel ?? pick.title
    }

    var body: some View {
        Group {
            if let browseId = pick.browseId, pick.kind == .latestRelease || pick.kind == .newReleaseMix {
                PushLink(destination: DetailView(browseId: browseId, initialTitle: pick.title)) {
                    cardContent
                }
                .buttonStyle(.plain)
            } else {
                Button(action: onTap) { cardContent }
                    .buttonStyle(.plain)
                    .disabled(isLoading)
            }
        }
        .frame(width: cardWidth, height: cardHeight)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var cardContent: some View {
        ZStack(alignment: .bottom) {
            // Every artwork branch fills the same fixed tile. In particular,
            // a square thumbnail must not make a photo card shorter than a
            // mood, collage, loading, or skeleton card.
            Group {
                if pick.kind == .mood {
                    moodArtwork
                } else if pick.kind == .artistAndSimilar {
                    artistCollage
                } else {
                    photoArtwork
                }
            }
            .frame(width: cardWidth, height: cardHeight)
            .clipped()

            // Scrim + caption.
            LinearGradient(
                colors: [.clear, .black.opacity(0.55), .black.opacity(0.85)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: cardHeight * 0.5)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

            VStack(alignment: .leading, spacing: 2) {
                Text(pick.displayEyebrow)
                    .font(Theme.Fonts.tileEyebrow)
                    .foregroundStyle(eyebrowColor)
                    .lineLimit(1)
                Text(displayTitle)
                    .font(Theme.Fonts.tileTitle)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if !pick.displaySubtitle.isEmpty {
                    Text(pick.displaySubtitle)
                        .font(Theme.Fonts.itemSubtitle)
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(2)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)

            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.06) : .clear)
                .padding(-6)
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(pick.displayEyebrow), \(displayTitle)")
        .accessibilityHint(pick.displaySubtitle)
    }

    private var eyebrowColor: Color {
        switch pick.kind {
        case .mood:
            if let mood = pick.findYourMood {
                return mood.strokeColor
            }
            return .white.opacity(0.62)
        case .personalStation:
            return Color(red: 1.0, green: 0.82, blue: 0.85)
        case .discoveryStation:
            return Color(red: 0.80, green: 0.74, blue: 1.0)
        case .artistAndSimilar:
            return Color(red: 0.80, green: 0.74, blue: 1.0)
        default:
            return .white.opacity(0.62)
        }
    }

    /// A photo card fills the tall tile rather than preserving the
    /// thumbnail's square aspect ratio inside it.
    @ViewBuilder
    private var photoArtwork: some View {
        if let url = pick.imageUrl {
            ArtworkView(url: url, data: nil, side: cardWidth, fill: true)
                .frame(width: cardWidth, height: cardHeight)
        } else {
            Rectangle()
                .fill(.quaternary)
                .frame(width: cardWidth, height: cardHeight)
        }
    }

    /// The primary artist photo stays full-bleed; related faces are real
    /// thumbnails from the artist page's related-artist shelf.
    private var artistCollage: some View {
        ZStack(alignment: .topTrailing) {
            photoArtwork
            if let related = pick.relatedImageUrls, !related.isEmpty {
                HStack(spacing: 5) {
                    ForEach(Array(related.prefix(2).enumerated()), id: \.offset) { _, url in
                        ArtworkView(url: url, data: nil, side: cardWidth * 0.28, fill: true)
                            .frame(width: cardWidth * 0.28, height: cardWidth * 0.28)
                            .clipShape(Circle())
                    }
                }
                .padding(10)
            }
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipped()
    }

    /// A mood card's artwork: the same drawing Find Your Mood uses, raised a
    /// little to leave the caption its room.
    @ViewBuilder
    private var moodArtwork: some View {
        if let mood = pick.findYourMood {
            MoodTileArtwork(mood: mood)
                .frame(width: cardWidth, height: cardWidth)
                .frame(width: cardWidth, height: cardHeight, alignment: .top)
                .background(mood.backgroundColor)
        } else {
            Rectangle()
                .fill(.quaternary)
                .frame(width: cardWidth, height: cardHeight)
        }
    }
}

// MARK: - Skeleton

/// Stands in for the row while it is being built, at the same size, so the
/// feed doesn't jump.
struct TopPicksSkeleton: View {
    var inset: CGFloat = 24
    @State private var width: CGFloat = 0

    private var cardWidth: CGFloat {
        TopPickMetrics.width(for: width)
    }

    private var cardHeight: CGFloat {
        TopPickMetrics.height(for: cardWidth)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            SectionTitleSkeleton(width: 160)
            // Use the same cross-platform scroller and metrics as the loaded
            // row, so the placeholder occupies exactly the same geometry on
            // iPhone, iPad, and Mac.
            ShelfScroller(inset: inset) {
                LazyHStack(alignment: .top, spacing: TopPickMetrics.spacing) {
                    ForEach(0..<6, id: \.self) { _ in
                        SkeletonBlock(height: cardHeight, cornerRadius: 12)
                            .frame(width: cardWidth, height: cardHeight)
                            .fixedSize(horizontal: true, vertical: true)
                    }
                }
                .padding(.vertical, 2)
            }
            .allowsHitTesting(false)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityHidden(true)
    }
}
