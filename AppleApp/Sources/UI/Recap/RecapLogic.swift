import Foundation

/// Pure logic for the Recap feature, extracted from the views so it can be
/// tested standalone (scripts/check-recap.sh). The views call these functions
/// rather than carrying their own copies.

/// A song as the Recap logic needs it: title, credited artist, artwork.
struct RecapSongInfo {
    var title: String
    var artist: String
    var art: String?
}

// MARK: - Artist counting

/// Artists with the most songs in a Recap, counted from the credited artist
/// on each song. Only artists with 2+ songs are shown — a single song does
/// not make an artist "in" the Recap. Ties are broken by first appearance in
/// the playlist, so the order is stable.
func recapArtistCounts(songs: [RecapSongInfo]) -> [(name: String, count: Int, art: String?)] {
    var counts: [String: (count: Int, art: String?, firstIndex: Int)] = [:]
    for (index, song) in songs.enumerated() {
        let name = song.artist
        if name.isEmpty { continue }
        let current = counts[name] ?? (0, song.art, index)
        counts[name] = (current.count + 1, current.art ?? song.art, current.firstIndex)
    }
    return counts
        .filter { $0.value.count >= 2 }
        .map { (name: $0.key, count: $0.value.count, art: $0.value.art, firstIndex: $0.value.firstIndex) }
        .sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.firstIndex < $1.firstIndex
        }
        .map { (name: $0.name, count: $0.count, art: $0.art) }
}

/// The artist with the most songs, but only when they lead outright — no tie
/// for first place. Returns nil when the top count is shared.
func recapOutrightLeader(songs: [RecapSongInfo]) -> (name: String, count: Int)? {
    let counts = recapArtistCounts(songs: songs)
    guard let first = counts.first else { return nil }
    // Only when the second-place count is strictly lower.
    if counts.count > 1 && counts[1].count == first.count { return nil }
    return (first.name, first.count)
}

// MARK: - Badge year

/// A badge's year: a 4-digit year in its detail or date text, else nil.
func recapBadgeYear(detail: String, date: String) -> Int? {
    for text in [detail, date] {
        if let range = text.range(of: #"\b(19|20)\d{2}\b"#, options: .regularExpression) {
            return Int(text[range])
        }
    }
    return nil
}

/// Badges belonging to a given year, strongest first (YouTube's order kept),
/// capped at five. Returns the indices into the input array.
func recapBadgesForYear(badges: [(detail: String, date: String)], year: Int) -> [Int] {
    badges.enumerated()
        .filter { recapBadgeYear(detail: $0.element.detail, date: $0.element.date) == year }
        .prefix(5)
        .map { $0.offset }
}

// MARK: - Story pages

/// The story page identities in order. Pages are identified by name, not by
/// index, so the list can grow when songs arrive without shifting the page
/// the listener is on.
enum RecapPageId: String, CaseIterable {
    case opening, count, topSong, topFive, artists, badges, seasons, before, playlist, summary

    /// Seconds a page stays, by how much there is to take in.
    var seconds: Double {
        switch self {
        case .opening, .count: 6
        case .topSong: 11
        case .topFive, .artists, .badges, .seasons, .before: 9
        case .playlist, .summary: 10
        }
    }
}

/// Which story pages a Recap has data for, in story order. A season Recap has
/// no badges or seasons page; a Recap with no repeat artists has no artists
/// page; one with no predecessor has nothing to compare with; while songs are
/// still loading only the opening page is known.
func recapStoryPages(
    yearly: Bool,
    songsLoaded: Bool,
    songCount: Int,
    artistCount: Int,
    badgeCount: Int,
    seasonCount: Int,
    hasPrevious: Bool = false
) -> [RecapPageId] {
    guard songsLoaded else { return [.opening] }
    guard songCount > 0 else { return [.opening, .summary] }
    var pages: [RecapPageId] = [.opening]
    if songCount >= 12 { pages.append(.count) }
    pages.append(.topSong)
    if songCount > 1 { pages.append(.topFive) }
    if artistCount > 0 { pages.append(.artists) }
    if yearly && badgeCount > 0 { pages.append(.badges) }
    if yearly && seasonCount > 0 { pages.append(.seasons) }
    if hasPrevious { pages.append(.before) }
    pages.append(.playlist)
    pages.append(.summary)
    return pages
}

/// The song, by rank from zero, whose music goes with a page: the top song on
/// its own page and at the end, the leading artist's best on the artists page,
/// and songs further down the list elsewhere, so each page sounds new. Nil
/// keeps what is playing.
func recapPageSong(_ page: RecapPageId, songs: [RecapSongInfo]) -> Int? {
    guard !songs.isEmpty else { return nil }
    func rank(_ wanted: Int) -> Int { min(wanted, songs.count - 1) }
    switch page {
    case .opening: return rank(2)
    case .count: return nil
    case .topSong: return 0
    case .topFive: return rank(1)
    case .artists:
        guard let leader = recapArtistCounts(songs: songs).first?.name else { return nil }
        let own = songs.indices.filter { songs[$0].artist == leader }
        // Not one the pages before have just played.
        return own.first { $0 > 2 } ?? own.first
    case .badges: return rank(5)
    case .seasons: return rank(3)
    case .before: return rank(6)
    case .playlist: return rank(4)
    case .summary: return 0
    }
}

/// The Recap to compare one with: the same kind, from the latest year before
/// it. A season's kind is its title up to the word they all share.
func recapPrevious(
    of entry: (browseId: String, title: String, year: Int?, yearly: Bool),
    in recaps: [(browseId: String, title: String, year: Int?, yearly: Bool)]
) -> String? {
    guard let year = entry.year else { return nil }
    func kind(_ title: String) -> String { title.filter { !$0.isNumber && !$0.isWhitespace && $0 != "'" && $0 != "’" } }
    return recaps
        .filter { other in
            guard let otherYear = other.year, otherYear < year, other.yearly == entry.yearly else { return false }
            return entry.yearly || kind(other.title) == kind(entry.title)
        }
        .max { ($0.year ?? 0) < ($1.year ?? 0) }?.browseId
}

/// The index of a page identity in a page list, or nil when absent. Used to
/// keep the current page stable by identity when the list changes.
func recapPageIndex(_ page: RecapPageId, in pages: [RecapPageId]) -> Int? {
    pages.firstIndex(of: page)
}

// MARK: - Story clock

/// One clock drives both the progress bar and the page advance. The clock
/// records when the current page started and how much time was already
/// elapsed before a hold began, so resuming continues from where it paused
/// rather than restarting the full duration.
struct RecapStoryClock {
    /// When the current page's timing began (nil while held).
    var startedAt: Date?
    /// Seconds already elapsed before the current hold began.
    var elapsedBeforeHold: Double = 0

    /// Seconds elapsed on the current page as of `now`.
    func elapsed(now: Date) -> Double {
        if let startedAt { return now.timeIntervalSince(startedAt) }
        return elapsedBeforeHold
    }

    /// Begin (or resume) timing from `now`, preserving elapsed time.
    mutating func resume(now: Date) {
        startedAt = now.addingTimeInterval(-elapsedBeforeHold)
    }

    /// Pause timing at `now`, banking the elapsed seconds.
    mutating func hold(now: Date) {
        elapsedBeforeHold = elapsed(now: now)
        startedAt = nil
    }

    /// Start a fresh page at `now`.
    mutating func reset(now: Date) {
        startedAt = now
        elapsedBeforeHold = 0
    }

    /// The remaining seconds before the page should advance, clamped at zero.
    func remaining(now: Date, duration: Double) -> Double {
        max(0, duration - elapsed(now: now))
    }
}

// MARK: - Year, yearly, song count

/// The year a Recap belongs to, from its artwork file name and title. The
/// `_20dd` segment in the artwork name wins (YEARLY_REVIEW_2026_… → 2026),
/// then a four-digit year in the title, then a `'dd` (Recap '26 → 2026).
func recapYear(artName: String, title: String) -> Int? {
    if let range = artName.range(of: #"_((?:19|20)\d{2})(?:_|\.)"#, options: .regularExpression) {
        let matched = String(artName[range])
        let digits = matched.dropFirst().dropLast()
        if let year = Int(digits) { return year }
    }
    if let range = title.range(of: #"\b((?:19|20)\d{2})\b"#, options: .regularExpression) {
        return Int(title[range])
    }
    if let range = title.range(of: #"'(\d{2})\b"#, options: .regularExpression) {
        let matched = String(title[range])
        let digits = matched.dropFirst()
        if let dd = Int(digits) { return 2000 + dd }
    }
    return nil
}

/// Whether a Recap is the yearly one, from its artwork file name.
func recapIsYearly(artName: String) -> Bool {
    artName.hasPrefix("YEARLY_REVIEW")
}

/// The song count from a badge text like "49 songs" — the first run of digits.
func recapSongCount(badgeText: String) -> Int? {
    guard let range = badgeText.range(of: #"\d+"#, options: .regularExpression) else { return nil }
    return Int(badgeText[range])
}

// MARK: - Badge choice for the Home badge

/// Whether a Recap is news. YouTube puts a season's out as the season ends (on
/// the first of March, June, September and December) and the year's in late
/// November, so each has its weeks. The season is named by the artwork's file,
/// which reads the same in every language. One it does not name, or that came
/// at another time, is news for thirty days from when it was first seen here.
func recapIsFresh(yearly: Bool, year: Int?, artName: String, firstSeen: Date?, now: Date) -> Bool {
    if let firstSeen, now >= firstSeen, now.timeIntervalSince(firstSeen) < 30 * 86_400 { return true }
    guard let year else { return false }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? .distantPast
    }
    if yearly { return now >= day(year, 11, 20) && now < day(year + 1, 2, 1) }
    let starts = ["WINTER": 3, "SPRING": 6, "SUMMER": 9, "FALL": 12, "AUTUMN": 12]
    guard let start = starts.first(where: { artName.uppercased().hasPrefix($0.key) })?.value else { return false }
    let end = start == 12 ? day(year + 1, 1, 1) : day(year, start + 1, 1)
    return now >= day(year, start, 1) && now < end
}

/// The Recap the Home badge shows: the highest-year yearly Recap, else the
/// highest-year Recap overall. Ties keep YouTube's order (first wins).
func recapBadgeEntry(recaps: [(browseId: String, year: Int?, yearly: Bool)]) -> String? {
    let yearly = recaps.filter { $0.yearly }
    let pool = yearly.isEmpty ? recaps : yearly
    guard !pool.isEmpty else { return nil }
    var best = pool[0]
    for entry in pool.dropFirst() {
        let entryYear = entry.year ?? Int.min
        let bestYear = best.year ?? Int.min
        if entryYear > bestYear { best = entry }
    }
    return best.browseId
}

// MARK: - Cache painting

/// Whether a cached page should be painted immediately and whether it should
/// be refreshed. A cached page is always painted (so Library opens at once),
/// and refreshed only when it is older than `maxAge` or `force` is set.
/// Returns (paint, refresh).
func recapCacheAction(fetchedAt: Date?, now: Date, maxAge: TimeInterval, force: Bool) -> (paint: Bool, refresh: Bool) {
    guard let fetchedAt else { return (false, true) }
    let age = now.timeIntervalSince(fetchedAt)
    return (true, force || age >= maxAge)
}
