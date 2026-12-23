import Foundation
import BitChordShared

/// Shared Find Your Mood playback: the one path a Home shelf tile, the Show
/// All grid and the Top Picks "Mood for You" card all take to start a station,
/// instead of each carrying its own copy of the fetch-and-play routine.
///
/// Port of upstream `playMood` and `TopPicks.moodQueue` (MainActivity.kt,
/// TopPicks.kt). The mood category's playlist shelves are scored against the
/// mood's scene words and the listener's region; the best-scoring shelf's
/// playlists are fetched together on the tap, mixed into one shuffled station
/// and handed to the player. Not a playlist *radio* — a radio wanders off to
/// whatever sounds like the seed, and a Love station drifted into plain
/// feel-good pop within a few tracks. The queue is fetched only on the tap,
/// so a failed request leaves the current queue playing.
@MainActor
enum MoodStation {
    /// Starts `mood`'s station on `controller`, reporting a failure on
    /// `toast`. Returns once the queue is with the player.
    ///
    /// [genreHints] are the listener's own top genres, steering the station
    /// toward their scene alongside the region hints.
    static func play(_ mood: FindYourMood, controller: PlaybackController, toast: ToastCenter, genreHints: [String] = []) async {
        do {
            let entries = try await stationQueue(for: mood, genreHints: genreHints)
            guard !entries.isEmpty else {
                toast.show(String(localized: "No playlists for this mood right now"))
                return
            }
            controller.play(
                entries,
                context: mood.displayName.localizedLabel,
                contextID: mood.rawValue,
                shuffleRequested: true,
                shuffleStart: true
            )
        } catch {
            DebugLog.shared.d(message: "mood station \(mood.displayName) failed: \(error)")
            AuthController.reportIfSessionExpired(error)
            toast.show(String(localized: "Couldn't play this mood"))
        }
    }

    /// The category grid's params for this mood's category, resolved live.
    /// YouTube rotates the category ids — the Sad id this app once shipped
    /// with now answers 404 — while the category names are stable, so the
    /// station resolves its category by name and falls back to the baked-in
    /// id only when the grid cannot be read.
    private static func currentCategoryParams(for mood: FindYourMood) async -> String? {
        guard let sections = try? await InnertubeFeed.shared.moodAndGenres() else { return nil }
        let wanted = mood.categoryName.lowercased()
        for section in sections {
            if let match = section.items.first(where: { $0.title.lowercased() == wanted }) {
                return match.params
            }
        }
        return nil
    }

    /// The mood's station: up to `playlistsPerStation` of the best-scoring
    /// shelf's playlists, fetched together, de-duplicated by video and
    /// shuffled into one queue of at most `stationSize` tracks.
    ///
    /// The score blends the mood's scene words, the listener's region hints,
    /// and the listener's own top genres from this month's Replay — upstream's
    /// `moodQueue` scores `pick.hints` the same way.
    private static func stationQueue(for mood: FindYourMood, genreHints: [String] = []) async throws -> [QueueEntry] {
        let shelves = try await InnertubeFeed.shared.moodGenreShelves(
            browseId: FindYourMood.categoryBrowseId,
            params: await currentCategoryParams(for: mood) ?? mood.params
        )
        let playlists: (FeedShelf) -> [ShelfCard] = { shelf in
            shelf.items.filter { $0.browseId?.hasPrefix("VL") == true }
        }
        let candidates = shelves.filter { !playlists($0).isEmpty }
        let hints = (regionHints + genreHints.map { $0.lowercased() }).distinct()
        let score: (FeedShelf) -> Int = { shelf in
            let title = shelf.title.lowercased()
            let scene = shelfWords[mood] ?? []
            return 2 * scene.filter { title.contains($0) }.count
                + hints.filter { !$0.isEmpty && title.contains($0) }.count
        }
        guard let best = candidates.map(score).max() else { return [] }
        // With no scene in common, any shelf of the mood will do.
        let shelf = candidates.filter { score($0) == best }.randomElement() ?? candidates[0]
        let chosen = playlists(shelf).prefix(6).shuffled().prefix(playlistsPerStation)

        // Fetch the chosen playlists together; one that fails simply stays
        // out of the station, as upstream's getOrNull does.
        let pages = await withTaskGroup(
            of: (Int, DetailPageModel?).self, returning: [DetailPageModel].self
        ) { group in
            for (index, item) in chosen.enumerated() {
                let browseId = item.browseId
                group.addTask { @MainActor in
                    guard let browseId else { return (index, nil) }
                    let page = try? await InnertubeDetail.shared.browse(browseId: browseId)
                    return (index, page)
                }
            }
            var pages: [DetailPageModel?] = Array(repeating: nil, count: chosen.count)
            for await (index, page) in group {
                pages[index] = page
            }
            return pages.compactMap { $0 }
        }

        var seen: Set<String> = []
        var entries: [QueueEntry] = []
        for page in pages {
            for song in page.songs {
                let entry = song.asEntry(fallbackArt: page.thumbnailUrl)
                // A row YouTube couldn't pair stays the video, and plays as
                // one; the player menu's version switch turns it into the song.
                guard let videoId = entry.videoId, seen.insert(videoId).inserted else { continue }
                entries.append(entry)
            }
        }
        return Array(entries.shuffled().prefix(stationSize))
    }

    /// Scene words steering each mood to the shelves inside its category that
    /// fit it (Heartbreak to "Breakups & heartbreak", Wellbeing to
    /// "Mindfulness & meditation" and "Yoga", …) — upstream `TopPickMood.shelfWords`
    /// (TopPicks.kt). Kept here rather than on `FindYourMood` so the existing
    /// enum stays untouched.
    private static let shelfWords: [FindYourMood: [String]] = [
        .energy: [],
        .relax: ["unwind", "peaceful", "relaxing", "laidback"],
        .feelingBlue: ["sad", "melanchol", "lonely"],
        .feelGood: [],
        .focus: [],
        .heartbreak: ["heartbreak", "breakup", "break-up", "broken", "heartache"],
        .love: [],
        .afterHours: ["deep grooves", "electronic", "jazz", "r&b"],
        .aloneTime: ["mellow", "acoustic", "laidback"],
        .chill: ["chill", "chilled"],
        .commuting: [],
        .eatingCooking: ["coffee", "soul", "jazz", "r&b"],
        .evening: ["unwind", "acoustic", "laidback", "jazz"],
        .fitness: ["gym", "cardio", "essentials"],
        .gaming: [],
        .home: ["coffee shop", "chill pop", "laidback"],
        .morning: ["happy", "confident", "pop"],
        .motivation: ["motivation", "power", "beast"],
        .outdoors: ["outdoor", "running"],
        .party: [],
        .sleep: [],
        .social: ["party today", "chill party", "throwback"],
        .sports: ["beast", "power", "hip-hop"],
        .summertime: ["dance", "kicking back", "feel-good pop"],
        .holiday: ["throwback", "happy"],
        .weekend: ["party today", "dance"],
        .wellbeing: ["mindfulness", "meditation", "yoga"],
        .work: ["flow", "instrumental", "reading"],
    ]

    /// Words steering the station toward the listener's own scene, by region
    /// — upstream `TopPicks.regionHints` (TopPicks.kt).
    private static var regionHints: [String] {
        switch Locale.current.region?.identifier {
        case "IN": return ["bollywood", "indian", "hindi", "punjabi", "desi"]
        case "PK": return ["pakistani", "urdu", "punjabi"]
        case "KR": return ["k-pop", "korean"]
        case "JP": return ["j-pop", "japanese"]
        case "BR": return ["brazil", "sertanejo", "funk"]
        case "MX", "ES", "AR", "CO", "CL", "PE": return ["latin", "latino", "reggaeton"]
        default: return []
        }
    }

    /// Upstream `MOOD_PLAYLISTS` and `MOOD_QUEUE` (TopPicks.kt).
    private static let playlistsPerStation = 3
    private static let stationSize = 60
}

private extension Array where Element == String {
    /// Order-preserving distinct, for blending hint lists.
    func distinct() -> [String] {
        var seen = Set<String>()
        return filter { seen.insert($0).inserted }
    }
}
