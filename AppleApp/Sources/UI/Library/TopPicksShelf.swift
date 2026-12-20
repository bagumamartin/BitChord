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
    /// The page a tap opens, for a card that is a release or mix rather than a station.
    var browseId: String?
    /// The seed track a station card starts its radio from.
    var seedVideoId: String?
    /// The seed track's title and artist, for the queue entry.
    var seedTitle: String = ""
    var seedArtist: String = ""
    /// A mood category's params, for a mood card.
    var moodParams: String?
    /// The mood's display name.
    var moodName: String = ""

    var id: String {
        "\(kind.rawValue):\(browseId ?? seedVideoId ?? moodParams ?? title)"
    }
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
        case .energy:      return "Upbeat hits to power through"
        case .relax:       return "Unwind with calm favourites"
        case .feelingBlue: return "Songs for a quiet moment"
        case .feelGood:    return "Happy tunes to lift your mood"
        case .focus:       return "Concentration-friendly picks"
        case .heartbreak:  return "For when you need a good cry"
        case .love:        return "Romantic tracks for two"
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
/// Port of upstream `moodFor` (TopPicks.kt).
func moodForToday(now: Date = Date(), random: inout some RandomNumberGenerator) -> HomeMood {
    let hour = Calendar.current.component(.hour, from: now)
    let suited: [HomeMood]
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
    return HomeMood.allCases.randomElement(using: &random) ?? .feelGood
}

// MARK: - Builder

/// Builds Home's "Top Picks for You" row out of what the home feed and the
/// account's history already tell us.
///
/// Simplified port of upstream `TopPicks.build` (TopPicks.kt). The upstream
/// builder fetches artist landing pages, Apple Music artist photos and the
/// local Replay chart — none of which the Apple shared module exposes as
/// bridges. This builder works from what the feed already carries: the
/// "Mixed for you" shelf for the station cards, the history for the personal
/// station's seed, and a fixed mood category id for the mood card. A card with
/// nothing behind it is left out rather than filled with a placeholder.
@MainActor
enum TopPicksBuilder {

    /// How many picks the row carries at most.
    private static let maxPicks = 6

    /// Builds the row from the home feed shelves and the account's history.
    ///
    /// `recent` names the picks the previous row carried, so the next one
    /// rotates — a mix or release the last row showed is passed over for
    /// another when there is one.
    static func build(
        shelves: [FeedShelf],
        history: [YouTubeSong],
        recent: [String] = [],
        now: Date = Date()
    ) -> [TopPick] {
        var rng = SystemRandomNumberGenerator()
        let shown = Set(recent)
        var picks: [TopPick] = []

        // The mixes off the feed's "Mixed for you" shelf (or any shelf whose
        // items are RDTMAK playlists). All mixes are RDTMAK… playlists, so the
        // id says "a mix" but not which; the title does, in English.
        let mixes = findMixes(in: shelves)

        // 1. Personal station — My Supermix, or a radio off the top history
        //    track when there is no Supermix (signed out, or a feed without
        //    one): the same idea built by hand.
        if let supermix = mixes["supermix"] {
            if !shown.contains("personal:\(supermix.browseId ?? "")") {
                picks.append(TopPick(
                    kind: .personalStation,
                    title: "", subtitle: "",
                    eyebrow: "Made for You",
                    imageUrl: supermix.thumbnailUrl,
                    browseId: supermix.browseId
                ))
            }
        } else if let top = history.first {
            picks.append(TopPick(
                kind: .personalStation,
                title: "", subtitle: "",
                eyebrow: "Made for You",
                imageUrl: top.thumbnailUrl,
                seedVideoId: top.videoId,
                seedTitle: top.title,
                seedArtist: top.artist
            ))
        }

        // 2. Mood card — a fixed category id, costs nothing until tapped.
        let mood = moodForToday(now: now, random: &rng)
        if !shown.contains("mood:\(mood.rawValue)") {
            picks.append(TopPick(
                kind: .mood,
                title: mood.displayName,
                subtitle: mood.line,
                eyebrow: "Mood for You",
                moodParams: mood.params,
                moodName: mood.displayName
            ))
        }

        // 3. New Release Mix — billed by the artists in it.
        if let newRelease = mixes["new release"] {
            if !shown.contains("newrelease:\(newRelease.browseId ?? "")") {
                picks.append(TopPick(
                    kind: .newReleaseMix,
                    title: newRelease.title,
                    subtitle: newRelease.subtitle ?? "",
                    eyebrow: "Made for You",
                    imageUrl: newRelease.thumbnailUrl,
                    browseId: newRelease.browseId
                ))
            }
        }

        // 4. Discovery station — Discover Mix, music the listener hasn't
        //    played yet.
        if let discover = mixes["discover"] {
            if !shown.contains("discover:\(discover.browseId ?? "")") {
                picks.append(TopPick(
                    kind: .discoveryStation,
                    title: "", subtitle: "",
                    eyebrow: "Made for You",
                    imageUrl: discover.thumbnailUrl,
                    browseId: discover.browseId
                ))
            }
        }

        // 5. Latest release — the newest album or single off the feed's
        //    release shelves, as on Apple Music's lead card.
        if let release = latestRelease(in: shelves, shown: shown) {
            picks.insert(release, at: 0)
        }

        // Rotate the non-lead cards so the row changes between builds.
        let lead = picks.first { $0.kind == .latestRelease }
        let rest = picks.filter { $0.kind != .latestRelease }.shuffled(using: &rng)
        return ([lead].compactMap { $0 } + rest).prefix(maxPicks).map { $0 }
    }

    /// The account's mixes, by the kind their title names. All of them are
    /// `RDTMAK…` playlists, so the id says "a mix" but not which; the title
    /// does, in English.
    private static func findMixes(in shelves: [FeedShelf]) -> [String: ShelfCard] {
        let all = shelves.flatMap { $0.items }.filter { item in
            guard let browseId = item.browseId else { return false }
            return browseId.removePrefix("VL").hasPrefix("RDTMAK")
        }
        guard !all.isEmpty else { return [:] }
        var found: [String: ShelfCard] = [:]
        for item in all {
            let title = item.title.lowercased()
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

    /// The newest release off the feed's shelves: the first card of a shelf
    /// whose items are albums (MPRE… pages), newest first.
    private static func latestRelease(in shelves: [FeedShelf], shown: Set<String>) -> TopPick? {
        struct Candidate { let year: Int; let single: Bool; let card: ShelfCard; let shelfTitle: String }
        var candidates: [Candidate] = []
        for shelf in shelves {
            for item in shelf.items {
                guard let browseId = item.browseId, browseId.hasPrefix("MPRE") else { continue }
                let subtitle = item.subtitle ?? ""
                let year = yearOf(subtitle)
                let single = subtitle.range(of: "\\b(Single|EP)\\b", options: .regularExpression) != nil
                candidates.append(Candidate(year: year, single: single, card: item, shelfTitle: shelf.title))
                break // Only the lead card of each shelf is a candidate.
            }
        }
        let ordered = candidates.sorted { a, b in
            if a.year != b.year { return a.year > b.year }
            if a.single != b.single { return a.single }
            return false
        }
        let best = ordered.first { candidate in
            !shown.contains("release:\(candidate.card.browseId ?? "")")
        } ?? ordered.first
        guard let best else { return nil }
        return TopPick(
            kind: .latestRelease,
            title: best.card.title,
            subtitle: best.card.subtitle ?? "",
            eyebrow: "New from \(best.card.subtitle?.components(separatedBy: "•").first?.trimmingCharacters(in: .whitespaces) ?? "")",
            imageUrl: best.card.thumbnailUrl,
            browseId: best.card.browseId
        )
    }

    private static func yearOf(_ subtitle: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: "\\b(19|20)\\d{2}\\b"),
              let match = regex.matches(in: subtitle, range: NSRange(subtitle.startIndex..., in: subtitle)).last,
              let range = Range(match.range, in: subtitle) else { return 0 }
        return Int(subtitle[range]) ?? 0
    }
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

    private static let storeKey = "home_top_picks"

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

    private func persist(_ picks: [TopPick], recent: [String]) {
        let stored = Stored(slot: slot(), picks: picks, recent: recent)
        if let data = try? JSONEncoder().encode(stored),
           let json = String(data: data, encoding: .utf8) {
            PlatformSettings.shared.putString(key: Self.storeKey, value: json)
        }
    }

    private func storedRecent() -> [String] {
        let json = PlatformSettings.shared.getString(key: Self.storeKey, default: "")
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return [] }
        return stored.recent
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
        let currentSlot = slot()
        let sameSession = builtEpoch == nil || builtEpoch == epoch
        if !force, slotShown == currentSlot, !picks.isEmpty, sameSession {
            builtEpoch = epoch
            return
        }
        if picks.isEmpty { isLoading = true }
        defer { isLoading = false }

        let recent = storedRecent()
        let built = TopPicksBuilder.build(shelves: shelves, history: await history(), recent: recent)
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
            case .newReleaseMix:   return "newrelease:\(pick.browseId ?? pick.title)"
            case .discoveryStation: return "discover:\(pick.browseId ?? "")"
            }
        }
        persist(built, recent: Array((signatures + recent).prefix(60)))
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

/// Home's "Top Picks for You": Apple Music's lead row of tall cards, each one
/// a station, a mood, or a new release picked for this listener.
///
/// Port of upstream `TopPicksShelf` (TopPicksShelf.kt), simplified: the
/// upstream draws animated Canvas artwork and Apple Music photos for its
/// cards; this port uses the feed's own artwork and flat colour mood cards,
/// which the available bridges can supply.
struct TopPicksShelf: View {
    let picks: [TopPick]
    /// The account's name, for "Name's Station". Nil shows "Your Station".
    var listenerName: String? = nil
    var inset: CGFloat = 24

    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(ToastCenter.self) private var toast
    @State private var width: CGFloat = 0
    @State private var loadingPickId: String?

    /// Width over height: Apple's cards are a 3:4 portrait.
    private let cardRatio: CGFloat = 0.75
    /// Share of the row a card takes, so the next one shows past it.
    private let cardFraction: CGFloat = 0.60
    /// Held back on a tablet, so a card doesn't blow up into a poster.
    private let cardMaxWidth: CGFloat = 280

    private var cardWidth: CGFloat {
        guard width > 0 else { return 200 }
        return min(width * cardFraction, cardMaxWidth)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            FeedSectionHeader(title: "Top Picks for You")
            ShelfScroller(inset: inset) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(picks) { pick in
                        TopPickCard(
                            pick: pick,
                            listenerName: listenerName,
                            cardWidth: cardWidth,
                            cardRatio: cardRatio,
                            isLoading: loadingPickId == pick.id,
                            onTap: { Task { await handleTap(pick) } }
                        )
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// What a tap does, by the card's kind: a release or mix opens its page, a
    /// station starts playing.
    private func handleTap(_ pick: TopPick) async {
        switch pick.kind {
        case .latestRelease, .newReleaseMix:
            // Navigation is handled by the card's PushLink; nothing to do here.
            break

        case .personalStation, .discoveryStation:
            if let browseId = pick.browseId, !browseId.isEmpty {
                // A mix playlist: fetch its songs and play them shuffled.
                await playMix(browseId: browseId, title: pick.title.isEmpty ? "Station" : pick.title)
            } else if let videoId = pick.seedVideoId, !videoId.isEmpty {
                // A radio off a seed track.
                controller.playRadio(QueueEntry.youtube(
                    videoId: videoId,
                    title: pick.seedTitle,
                    artist: pick.seedArtist,
                    thumbnailUrl: pick.imageUrl
                ), context: "Top Picks")
            }

        case .mood:
            await playMood(pick)
        }
    }

    /// Fetches a mix playlist's songs and plays them shuffled, the way
    /// upstream's station cards do.
    private func playMix(browseId: String, title: String) async {
        loadingPickId = browseId
        defer { loadingPickId = nil }
        do {
            let page = try await InnertubeDetail.shared.browse(browseId: browseId)
            let entries = page.songs.map { $0.asEntry(fallbackArt: page.thumbnailUrl) }
            guard !entries.isEmpty else {
                toast.show("This mix is empty right now")
                return
            }
            controller.play(entries, context: title, contextID: browseId, shuffleRequested: true, shuffleStart: true)
        } catch {
            AuthController.reportIfSessionExpired(error)
            toast.show("Couldn't play this mix")
        }
    }

    /// A mood card's queue: the mood category's own playlists, the top shelf's
    /// first playlist fetched and played shuffled.
    private func playMood(_ pick: TopPick) async {
        guard let params = pick.moodParams else { return }
        loadingPickId = pick.id
        defer { loadingPickId = nil }
        do {
            let shelves = try await InnertubeFeed.shared.moodGenreShelves(
                browseId: HomeMood.categoryBrowseId, params: params
            )
            // Find the first shelf with playlists and play its first one.
            for shelf in shelves {
                for item in shelf.items {
                    guard let browseId = item.browseId, browseId.hasPrefix("VL") else { continue }
                    let page = try await InnertubeDetail.shared.browse(browseId: browseId)
                    let entries = page.songs.map { $0.asEntry(fallbackArt: page.thumbnailUrl) }
                    guard !entries.isEmpty else { continue }
                    controller.play(entries, context: pick.moodName, contextID: browseId, shuffleRequested: true, shuffleStart: true)
                    return
                }
            }
            toast.show("No playlists for this mood right now")
        } catch {
            AuthController.reportIfSessionExpired(error)
            toast.show("Couldn't play this mood")
        }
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
    let cardRatio: CGFloat
    let isLoading: Bool
    let onTap: () -> Void

    @Environment(PlaybackController.self) private var controller
    @State private var hovering = false

    private var cardHeight: CGFloat { cardWidth / cardRatio }

    /// The card's title, with the personal station named for the listener.
    private var displayTitle: String {
        if pick.kind == .personalStation {
            if let name = listenerName?.split(separator: " ").first, !name.isEmpty {
                return "\(name)'s Station"
            }
            return "Your Station"
        }
        if pick.kind == .discoveryStation { return "Discovery Station" }
        return pick.title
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
    }

    private var cardContent: some View {
        ZStack(alignment: .bottom) {
            // Artwork or flat colour behind.
            Group {
                if pick.kind == .mood {
                    moodArtwork
                } else if let url = pick.imageUrl {
                    ArtworkView(url: url, data: nil, side: cardWidth)
                        .frame(width: cardWidth, height: cardHeight)
                } else {
                    Rectangle()
                        .fill(.quaternary)
                        .frame(width: cardWidth, height: cardHeight)
                }
            }
            .frame(width: cardWidth, height: cardHeight)
            .clipped()

            // Scrim + caption.
            LinearGradient(
                colors: [.clear, .black.opacity(0.08), .black.opacity(0.72)],
                startPoint: .center,
                endPoint: .bottom
            )
            .frame(height: cardHeight * 0.55)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

            VStack(alignment: .leading, spacing: 2) {
                Text(pick.eyebrow)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(eyebrowColor)
                    .lineLimit(1)
                Text(displayTitle)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                if !pick.subtitle.isEmpty {
                    Text(pick.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(2)
                }
            }
            .padding(12)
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
        .modifier(MacCardHoverLift())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(pick.eyebrow), \(displayTitle)")
        .accessibilityHint(pick.subtitle)
    }

    private var eyebrowColor: Color {
        switch pick.kind {
        case .mood:
            if let mood = HomeMood.allCases.first(where: { $0.displayName == pick.moodName }) {
                return mood.strokeColor
            }
            return .white.opacity(0.62)
        case .personalStation:
            return Color(red: 1.0, green: 0.82, blue: 0.85)
        case .discoveryStation:
            return Color(red: 0.80, green: 0.74, blue: 1.0)
        default:
            return .white.opacity(0.62)
        }
    }

    /// A mood card's artwork: a flat colour with a pale outline emblem,
    /// in the hand of Apple Music's mood tiles.
    @ViewBuilder
    private var moodArtwork: some View {
        if let mood = HomeMood.allCases.first(where: { $0.displayName == pick.moodName }) {
            ZStack {
                mood.backgroundColor
                moodEmblem(mood)
                    .frame(width: cardWidth * 0.42, height: cardWidth * 0.42)
                    .foregroundStyle(mood.strokeColor)
                    .offset(y: -cardHeight * 0.08)
            }
            .frame(width: cardWidth, height: cardHeight)
        } else {
            Rectangle().fill(.quaternary)
        }
    }

    @ViewBuilder
    private func moodEmblem(_ mood: HomeMood) -> some View {
        switch mood {
        case .energy:
            Image(systemName: "bolt.fill")
        case .relax:
            Image(systemName: "leaf.fill")
        case .feelingBlue:
            Image(systemName: "cloud.rain.fill")
        case .feelGood:
            Image(systemName: "sun.max.fill")
        case .focus:
            Image(systemName: "circle.circle.fill")
        case .heartbreak:
            Image(systemName: "heart.slash.fill")
        case .love:
            Image(systemName: "heart.fill")
        }
    }
}

// MARK: - Skeleton

/// Stands in for the row while it is being built, at the same size, so the
/// feed doesn't jump.
struct TopPicksSkeleton: View {
    var inset: CGFloat = 24
    @State private var width: CGFloat = 0

    private let cardRatio: CGFloat = 0.75
    private let cardFraction: CGFloat = 0.60
    private let cardMaxWidth: CGFloat = 280

    private var cardWidth: CGFloat {
        guard width > 0 else { return 200 }
        return min(width * cardFraction, cardMaxWidth)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SkeletonBlock(height: 22, cornerRadius: 6)
                .frame(width: 160)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(0..<2, id: \.self) { _ in
                        SkeletonBlock(height: cardWidth / cardRatio, cornerRadius: 12)
                            .frame(width: cardWidth, height: cardWidth / cardRatio)
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollDisabled(true)
            .contentMargins(.horizontal, inset, for: .scrollContent)
            .padding(.horizontal, -inset)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityHidden(true)
    }
}
