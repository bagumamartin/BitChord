import SwiftUI
import BitChordShared

/// Home's locally built rows: "Jump Back In", "On Repeat" and "More like
/// <artist>". Each is built from the listener's own Replay data and the
/// feed's own data — nothing is fabricated — and each appears only when
/// there is enough real data behind it.
///
/// These go beyond upstream, which builds no local rows of its own. They are
/// ordinary HomeLayout rows: the editor lists them, the listener reorders and
/// hides them like any feed shelf, and they are skipped when the feed already
/// carries an equivalent. They are built after first paint, so they never
/// delay the feed appearing.
///
/// The rows are held in [HomeLocalRowsStore], a shared observable store, so
/// the Home page and the Customize Home editor always see the same rows.

// MARK: - Store

/// The shared store of Home's locally built rows. Both `HomeView` (for the
/// editor's row list) and `HomeFeedContent` (for drawing) read from here, so
/// they can never disagree about what rows exist.
@MainActor @Observable
final class HomeLocalRowsStore {
    static let shared = HomeLocalRowsStore()

    /// The current local rows, as `(key, shelf)` pairs.
    private(set) var rows: [(key: String, shelf: FeedShelf)] = []

    /// The day the current rows were built for, as `yyyy-MM-dd`.
    private var builtDay: String?
    /// The account generation the current rows were built under.
    private var builtEpoch: Int?
    /// The app language the current rows were built in.
    private var builtLanguage: String?
    /// Monotonic build counter: a slower older build must never overwrite a
    /// newer one's result.
    private var buildGeneration: Int = 0

    private init() {}

    /// The day key for `now`, in the listener's calendar.
    private func dayKey(_ now: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: now)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    /// The current app language tag, for cache separation.
    private var currentLanguage: String {
        let lang = PlatformSettings.shared.getString(key: "app_language", default: "")
        return lang.isEmpty ? Locale.autoupdatingCurrent.identifier : lang
    }

    /// The rows for this feed, rebuilt when the day, account or language has
    /// changed. Another account's or language's rows are never handed out.
    func rowsFor(shelves: [FeedShelf], epoch: Int?, now: Date = Date()) async -> [(key: String, shelf: FeedShelf)] {
        let day = dayKey(now)
        let language = currentLanguage
        if builtLanguage != nil, builtEpoch != epoch || builtLanguage != language { clear() }
        if builtDay == day { return rows }

        buildGeneration += 1
        let generation = buildGeneration
        builtEpoch = epoch
        builtLanguage = language
        let built = await HomeLocalRows.build(shelves: shelves, now: now)

        // Overtaken by a newer build, or cleared by an account change.
        guard generation == buildGeneration else { return rows }
        rows = built.compactMap { key, outcome in
            switch outcome {
            case .shelf(let shelf): (key, shelf)
            case .nothing: nil
            // Offline is no reason to take a row away.
            case .unreachable: rows.first { $0.key == key }
            }
        }
        // A row that could not be fetched is asked for again next time.
        let complete = !built.contains { if case .unreachable = $0.outcome { true } else { false } }
        builtDay = complete ? day : nil
        return rows
    }

    /// Forces a rebuild on the next ask, e.g. after a pull-to-refresh. Keeps
    /// the current rows on screen until the rebuild lands.
    func invalidate() {
        builtDay = nil
    }

    /// Clears everything, e.g. on sign-out. The next `rowsFor` rebuilds from
    /// scratch.
    func clear() {
        // Drops a build still running for the previous account.
        buildGeneration += 1
        rows = []
        builtDay = nil
        builtEpoch = nil
        builtLanguage = nil
    }
}

// MARK: - Builder

@MainActor
enum HomeLocalRows {

    // MARK: - Row keys

    static let jumpBackInKey = "local:jump_back_in"
    static let onRepeatKey = "local:on_repeat"
    static let moreLikeKey = "local:more_like"

    // MARK: - Build

    /// The locally built rows for this feed. Each row is returned only when
    /// there is enough real data behind it, and is skipped when the feed
    /// already carries an equivalent.
    static func build(shelves: [FeedShelf], now: Date = Date()) async -> [(key: String, outcome: Outcome)] {
        let calendar = Calendar.current
        let weekAgo = calendar.date(byAdding: .day, value: -6, to: now) ?? now
        let twoWeeksAgo = calendar.date(byAdding: .day, value: -14, to: now) ?? now
        let (week, fortnight, month) = await Task.detached(priority: .utility) {
            let store = ListeningStore.shared
            return (
                store.tracks(since: weekAgo),
                store.tracks(since: twoWeeksAgo),
                store.summary(period: .thisMonth, includeGenres: false, now: now)
            )
        }.value

        let existingTitles = Set(shelves.map {
            $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        let existingItemIds = Set(shelves.flatMap { $0.items }.compactMap { $0.browseId ?? $0.videoId })
        func unlessCovered(_ shelf: FeedShelf?) -> Outcome {
            guard let shelf, !hasEquivalent(
                shelf, existingTitles: existingTitles, existingItemIds: existingItemIds
            ) else { return .nothing }
            return .shelf(shelf)
        }

        let moreLike = await moreLikeArtist(summary: month, now: now)
        return [
            (onRepeatKey, unlessCovered(onRepeat(tracks: week))),
            (jumpBackInKey, unlessCovered(jumpBackIn(tracks: fortnight, now: now))),
            (moreLikeKey, {
                if case .shelf(let shelf) = moreLike { unlessCovered(shelf) } else { moreLike }
            }()),
        ]
    }

    /// What came of one row.
    enum Outcome {
        case shelf(FeedShelf)
        case nothing
        case unreachable
    }

    /// Whether the feed already carries a shelf that covers what this local
    /// row would show. Two tests, either of which suppresses the local row:
    /// full-title match (case-folded, any language) or at least half the
    /// local row's items sharing a browse/video id with the feed's items.
    private static func hasEquivalent(
        _ shelf: FeedShelf,
        existingTitles: Set<String>,
        existingItemIds: Set<String>
    ) -> Bool {
        let title = shelf.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if existingTitles.contains(title) { return true }
        let localIds = Set(shelf.items.compactMap { $0.browseId ?? $0.videoId })
        guard !localIds.isEmpty, !existingItemIds.isEmpty else { return false }
        let shared = localIds.intersection(existingItemIds).count
        return shared * 2 >= localIds.count
    }

    // MARK: - On Repeat

    /// The most played songs of the last seven days. A song needs two plays:
    /// one is only something heard recently.
    static func onRepeat(tracks: [ListeningStore.Track]) -> FeedShelf? {
        let top = tracks.filter { $0.plays >= 2 }
            .sorted { ($0.plays, $0.ms, $1.id) > ($1.plays, $1.ms, $0.id) }
            .prefix(20)
        guard top.count >= 3 else { return nil }

        let items = top.map { track in
            ShelfCard(
                title: track.title,
                subtitle: track.artist,
                thumbnailUrl: track.art,
                videoId: track.id,
                browseId: nil,
                isExplicit: nil,
                isVideo: nil
            )
        }
        return FeedShelf(
            title: String(localized: "On Repeat"),
            items: items,
            subtitle: String(localized: "Your most played this week"),
            layout: "LIST"
        )
    }

    // MARK: - Jump Back In

    /// Albums the listener played in the last two weeks but not in the last
    /// three days — started, then set aside, and worth returning to. Looks
    /// back fourteen days across a month boundary by filtering on each
    /// track's own `last` timestamp. Nil when no album fits the window.
    static func jumpBackIn(tracks: [ListeningStore.Track], now: Date) -> FeedShelf? {
        let cal = Calendar.current
        guard let threeDaysAgo = cal.date(byAdding: .day, value: -3, to: now),
              let twoWeeksAgo = cal.date(byAdding: .day, value: -14, to: now) else { return nil }
        let recentThreshold = threeDaysAgo.timeIntervalSince1970 * 1000
        let oldThreshold = twoWeeksAgo.timeIntervalSince1970 * 1000

        // Group tracks by album, keeping the most recent play per album.
        var albumLast: [String: Double] = [:]
        var albumMeta: [String: (name: String, artist: String?, art: String?)] = [:]
        for track in tracks {
            guard let albumId = track.albumId, !albumId.isEmpty,
                  let last = track.last else { continue }
            if last > (albumLast[albumId] ?? 0) {
                albumLast[albumId] = last
            }
            if albumMeta[albumId] == nil {
                albumMeta[albumId] = (track.album ?? "", track.artist, track.art)
            }
        }

        let candidates = albumLast.filter { _, last in
            last <= recentThreshold && last >= oldThreshold
        }
        guard candidates.count >= 2 else { return nil }

        let sorted = candidates.sorted { $0.value > $1.value }
        let items = sorted.compactMap { albumId, _ -> ShelfCard? in
            guard albumId.hasPrefix("MPRE"), let meta = albumMeta[albumId] else { return nil }
            return ShelfCard(
                title: meta.name,
                subtitle: meta.artist,
                thumbnailUrl: meta.art,
                videoId: nil,
                browseId: albumId,
                isExplicit: nil,
                isVideo: nil
            )
        }
        guard items.count >= 2 else { return nil }
        return FeedShelf(
            title: String(localized: "Jump Back In"),
            items: Array(items.prefix(10)),
            subtitle: String(localized: "Pick up where you left off"),
            layout: nil
        )
    }

    // MARK: - More like <artist>

    /// "More like <artist>" from the listener's top artist this month,
    /// rotating daily through the top five. The row's cards come from the
    /// artist page's own related-artist section — real YouTube data. One
    /// fixed key; only the title changes daily.
    private static func moreLikeArtist(summary: ReplaySummary, now: Date) async -> Outcome {
        let topArtists = summary.artists.prefix(5).filter { artist in
            guard let id = artist.browseId else { return false }
            return id.hasPrefix("UC")
        }
        guard !topArtists.isEmpty else { return .nothing }

        let dayIndex = Int(now.timeIntervalSince1970 / 86_400) % topArtists.count
        let artist = topArtists[dayIndex]
        guard let browseId = artist.browseId else { return .nothing }

        guard let page = try? await InnertubeDetail.shared.browseArtist(browseId: browseId) else {
            return .unreachable
        }
        let own = normalizedArtistName(page.title.isEmpty ? artist.name : page.title)
        var seen = Set<String>([own])
        let related = page.sections.flatMap { $0.items }.filter { item in
            guard let id = item.browseId, id.hasPrefix("UC"), id != browseId else { return false }
            let key = normalizedArtistName(item.title)
            return !key.isEmpty && seen.insert(key).inserted
        }
        guard related.count >= 2 else { return .nothing }

        let items = related.prefix(10).map { item in
            ShelfCard(
                title: item.title,
                subtitle: item.subtitle,
                thumbnailUrl: item.thumbnailUrl,
                videoId: item.videoId,
                browseId: item.browseId,
                isExplicit: item.isExplicit,
                isVideo: item.isVideo
            )
        }
        let displayName = page.title.isEmpty ? artist.name : page.title
        return .shelf(FeedShelf(
            title: String(localized: "More like \(displayName)"),
            items: items,
            subtitle: nil,
            layout: nil
        ))
    }
}

/// Normalized artist name for deduplication.
private func normalizedArtistName(_ name: String) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: " - Topic", with: "", options: .caseInsensitive)
        .lowercased()
}
