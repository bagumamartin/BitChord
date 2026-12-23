import Foundation

// Test driver for the Recap pure logic (scripts/check-recap.sh).
// Compiled standalone with RecapLogic.swift — no SwiftUI, no app dependencies.

var failures = 0

func check(_ name: String, _ condition: Bool) {
    if condition {
        print("ok   \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

func checkEqual<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected {
        print("ok   \(name)")
    } else {
        print("FAIL \(name): got \(actual), expected \(expected)")
        failures += 1
    }
}

// MARK: - Year choice

checkEqual("year from YEARLY_REVIEW artwork", recapYear(artName: "YEARLY_REVIEW_2026_544x544.png", title: "2026 Recap"), 2026)
checkEqual("year from FALL artwork", recapYear(artName: "FALL_2026_544x544.png", title: "September-November Recap '26"), 2026)
checkEqual("year from SUMMER artwork", recapYear(artName: "SUMMER_2026_544x544.png", title: "June-August Recap '26"), 2026)
checkEqual("year from title 'dd when artwork has no year", recapYear(artName: "SUMMER_3_544x544.png", title: "June-August Recap '24"), 2024)
checkEqual("year from 4-digit title", recapYear(artName: "SUMMER_3_544x544.png", title: "2025 Recap"), 2025)
checkEqual("year nil when nothing names one", recapYear(artName: "SUMMER_3_544x544.png", title: "Summer Recap"), nil as Int?)
checkEqual("yearly from artwork name", recapIsYearly(artName: "YEARLY_REVIEW_2026_544x544.png"), true)
checkEqual("not yearly from season artwork", recapIsYearly(artName: "FALL_2026_544x544.png"), false)

// MARK: - Song count

checkEqual("song count from badge", recapSongCount(badgeText: "49 songs"), 49)
checkEqual("song count from 100 songs", recapSongCount(badgeText: "100 songs"), 100)
checkEqual("song count nil when no digits", recapSongCount(badgeText: "songs"), nil as Int?)

// MARK: - Artist counting

let songs = [
    RecapSongInfo(title: "A", artist: "Chris Brown", art: "a.jpg"),
    RecapSongInfo(title: "B", artist: "Chris Brown", art: "b.jpg"),
    RecapSongInfo(title: "C", artist: "Chris Brown", art: "c.jpg"),
    RecapSongInfo(title: "D", artist: "Nicki Minaj", art: "d.jpg"),
    RecapSongInfo(title: "E", artist: "Nicki Minaj", art: "e.jpg"),
    RecapSongInfo(title: "F", artist: "Solo Artist", art: "f.jpg"),
]
let counts = recapArtistCounts(songs: songs)
checkEqual("artist count excludes single-song artists", counts.count, 2)
checkEqual("top artist has most songs", counts.first?.name, "Chris Brown")
checkEqual("top artist count", counts.first?.count, 3)
checkEqual("second artist count", counts.last?.count, 2)
checkEqual("empty songs yield no artists", recapArtistCounts(songs: []).count, 0)

// Tie order: equal counts break by first appearance in the playlist.
let tieSongs = [
    RecapSongInfo(title: "A", artist: "Zeta", art: nil),
    RecapSongInfo(title: "B", artist: "Alpha", art: nil),
    RecapSongInfo(title: "C", artist: "Zeta", art: nil),
    RecapSongInfo(title: "D", artist: "Alpha", art: nil),
]
let tieCounts = recapArtistCounts(songs: tieSongs)
checkEqual("tie broken by first appearance", tieCounts.first?.name, "Zeta")
checkEqual("tie second is the other", tieCounts.last?.name, "Alpha")

// Outright leader: nil on a tie for first.
checkEqual("outright leader when clear", recapOutrightLeader(songs: songs)?.name, "Chris Brown")
check("no outright leader on tie", recapOutrightLeader(songs: tieSongs) == nil)

// MARK: - Badge year filter

checkEqual("badge year from detail", recapBadgeYear(detail: "top 0.01% in October 2026", date: "Nov 2, 2026"), 2026)
checkEqual("badge year from date", recapBadgeYear(detail: "top listener", date: "Dec 2, 2025"), 2025)
checkEqual("badge year nil when no year", recapBadgeYear(detail: "top listener", date: "recently"), nil as Int?)

let badges = [
    (detail: "in November 2026", date: "Dec 2, 2026"),
    (detail: "in October 2026", date: "Nov 2, 2026"),
    (detail: "in March 2025", date: "Apr 2, 2025"),
]
checkEqual("badges filtered to 2026", recapBadgesForYear(badges: badges, year: 2026), [0, 1])
checkEqual("badges filtered to 2025", recapBadgesForYear(badges: badges, year: 2025), [2])
checkEqual("badges filtered to absent year", recapBadgesForYear(badges: badges, year: 2024), [])

// MARK: - Page list

checkEqual("yearly Recap with everything", recapStoryPages(yearly: true, songsLoaded: true, songCount: 100, artistCount: 3, badgeCount: 2, seasonCount: 2, hasPrevious: true),
    [.opening, .count, .topSong, .topFive, .artists, .badges, .seasons, .before, .playlist, .summary])
checkEqual("season Recap skips badges and seasons", recapStoryPages(yearly: false, songsLoaded: true, songCount: 49, artistCount: 2, badgeCount: 5, seasonCount: 3),
    [.opening, .count, .topSong, .topFive, .artists, .playlist, .summary])
checkEqual("tiny Recap with no repeat artists", recapStoryPages(yearly: true, songsLoaded: true, songCount: 3, artistCount: 0, badgeCount: 0, seasonCount: 0),
    [.opening, .topSong, .topFive, .playlist, .summary])
checkEqual("empty Recap still ends", recapStoryPages(yearly: true, songsLoaded: true, songCount: 0, artistCount: 0, badgeCount: 0, seasonCount: 0),
    [.opening, .summary])

// Page identity when songs arrive late: before loading, only opening is known.
let beforeLoad = recapStoryPages(yearly: true, songsLoaded: false, songCount: 0, artistCount: 0, badgeCount: 2, seasonCount: 2)
let afterLoad = recapStoryPages(yearly: true, songsLoaded: true, songCount: 100, artistCount: 3, badgeCount: 0, seasonCount: 0)
checkEqual("pages before songs load", beforeLoad, [.opening])
checkEqual("opening stays at index 0", recapPageIndex(.opening, in: beforeLoad), recapPageIndex(.opening, in: afterLoad))
checkEqual("playlist identity after load", recapPageIndex(.playlist, in: afterLoad), 5)

// MARK: - Music for the pages

checkEqual("top song's page plays the top song", recapPageSong(.topSong, songs: songs), 0)
checkEqual("leader's page plays a song of theirs", recapPageSong(.artists, songs: songs), 0)
let deep = songs + [RecapSongInfo(title: "G", artist: "Chris Brown", art: nil)]
checkEqual("one not just heard is preferred", recapPageSong(.artists, songs: deep), 6)
checkEqual("short list stays in range", recapPageSong(.before, songs: Array(songs.prefix(2))), 1)
checkEqual("no songs, no music", recapPageSong(.topSong, songs: []), nil as Int?)
checkEqual("the count keeps what plays", recapPageSong(.count, songs: songs), nil as Int?)

// MARK: - Then and now

let kinds: [(browseId: String, title: String, year: Int?, yearly: Bool)] = [
    ("y26", "2026 Recap", 2026, true), ("fall26", "September-November Recap '26", 2026, false),
    ("sum26", "June-August Recap '26", 2026, false), ("sum24", "June-August Recap '24", 2024, false),
    ("y24", "2024 Recap", 2024, true), ("y25", "2025 Recap", 2025, true),
]
checkEqual("year compares with the last year", recapPrevious(of: kinds[0], in: kinds), "y25")
checkEqual("season compares with the same season", recapPrevious(of: kinds[2], in: kinds), "sum24")
checkEqual("season without an earlier one has nothing", recapPrevious(of: kinds[1], in: kinds), nil as String?)

// MARK: - When the badge shows

func day(_ y: Int, _ m: Int, _ d: Int) -> Date { Calendar(identifier: .gregorian).date(from: DateComponents(year: y, month: m, day: d, hour: 12))! }
let yearArt = "YEARLY_REVIEW_2026_544x544.png"
check("yearly shows in December", recapIsFresh(yearly: true, year: 2026, artName: yearArt, firstSeen: nil, now: day(2026, 12, 23)))
check("yearly shows into January", recapIsFresh(yearly: true, year: 2026, artName: yearArt, firstSeen: nil, now: day(2027, 1, 20)))
check("yearly is gone by February", !recapIsFresh(yearly: true, year: 2026, artName: yearArt, firstSeen: nil, now: day(2027, 2, 2)))
check("summer shows in September", recapIsFresh(yearly: false, year: 2026, artName: "SUMMER_2026_544x544.png", firstSeen: nil, now: day(2026, 9, 10)))
check("summer is gone in October", !recapIsFresh(yearly: false, year: 2026, artName: "SUMMER_2026_544x544.png", firstSeen: nil, now: day(2026, 10, 2)))
check("winter shows in March", recapIsFresh(yearly: false, year: 2027, artName: "WINTER_2027_544x544.png", firstSeen: nil, now: day(2027, 3, 5)))
check("spring shows in June", recapIsFresh(yearly: false, year: 2027, artName: "SPRING_2027_544x544.png", firstSeen: nil, now: day(2027, 6, 5)))
check("last year's summer never shows", !recapIsFresh(yearly: false, year: 2024, artName: "SUMMER_3_544x544.png", firstSeen: nil, now: day(2026, 9, 10)))
check("an unknown kind shows for a month", recapIsFresh(yearly: false, year: nil, artName: "X.png", firstSeen: day(2027, 7, 1), now: day(2027, 7, 20)))
check("and then no longer", !recapIsFresh(yearly: false, year: nil, artName: "X.png", firstSeen: day(2027, 7, 1), now: day(2027, 8, 5)))

// MARK: - Excerpts

let pieces = VideoSegmentIndex(initEnd: 700, segments: (0..<18).map { .init(offset: 1000 + Int64($0) * 100, size: 100, seconds: 10) })
checkEqual("excerpt starts at the fragment asked for", RecapExcerpt.pieces(of: pieces, from: 65).startIndex, 6)
checkEqual("excerpt is forty seconds", RecapExcerpt.pieces(of: pieces, from: 65).count, 4)
checkEqual("excerpt never runs off the end", RecapExcerpt.pieces(of: pieces, from: 175).endIndex, 18)
checkEqual("excerpt near the end is still whole", RecapExcerpt.pieces(of: pieces, from: 175).count, 4)
func box(_ type: String, _ body: [UInt8]) -> [UInt8] { [0, 0, 0, UInt8(body.count + 8)] + Array(type.utf8) + body }
func fragment(_ time: UInt8) -> [UInt8] { box("moof", box("mfhd", [0, 0, 0, 0, 0, 0, 0, 1]) + box("traf", box("tfdt", [0, 0, 0, 0, 0, 0, 0, time]))) + box("mdat", [9]) }
checkEqual("excerpt's clock starts at zero", RecapExcerpt.file(head: Data([1]), fragments: Data(fragment(50) + fragment(60))), Data([1] + fragment(0) + fragment(10)))

// MARK: - Story clock

let t0 = Date(timeIntervalSince1970: 1_000_000)
var clock = RecapStoryClock()
clock.reset(now: t0)
checkEqual("clock starts at zero", clock.elapsed(now: t0), 0)
checkEqual("clock elapses", clock.elapsed(now: t0.addingTimeInterval(3)), 3)

// Hold at 3s, resume, elapse continues from 3s not 0.
clock.hold(now: t0.addingTimeInterval(3))
checkEqual("held clock keeps elapsed", clock.elapsed(now: t0.addingTimeInterval(10)), 3)
clock.resume(now: t0.addingTimeInterval(10))
checkEqual("resumed clock continues from hold", clock.elapsed(now: t0.addingTimeInterval(12)), 5)
checkEqual("remaining after resume", clock.remaining(now: t0.addingTimeInterval(12), duration: 6), 1)

// Reset starts a fresh page.
clock.reset(now: t0.addingTimeInterval(20))
checkEqual("reset clears elapsed", clock.elapsed(now: t0.addingTimeInterval(20)), 0)

// MARK: - Badge choice for Home badge

let badgeRecaps = [
    (browseId: "VLseason2026", year: 2026, yearly: false),
    (browseId: "VLyearly2025", year: 2025, yearly: true),
    (browseId: "VLyearly2026", year: 2026, yearly: true),
]
checkEqual("badge picks highest-year yearly", recapBadgeEntry(recaps: badgeRecaps), "VLyearly2026")

let noYearly = [
    (browseId: "VLseason2025", year: 2025, yearly: false),
    (browseId: "VLseason2026", year: 2026, yearly: false),
]
checkEqual("badge picks highest-year when no yearly", recapBadgeEntry(recaps: noYearly), "VLseason2026")

// MARK: - Cache painting

let now = Date(timeIntervalSince1970: 1_000_000)
let fresh = now.addingTimeInterval(-3600) // 1 hour old
let stale = now.addingTimeInterval(-7 * 3600) // 7 hours old

let freshAction = recapCacheAction(fetchedAt: fresh, now: now, maxAge: 6 * 3600, force: false)
check("fresh cache paints", freshAction.paint)
check("fresh cache does not refresh", !freshAction.refresh)

let staleAction = recapCacheAction(fetchedAt: stale, now: now, maxAge: 6 * 3600, force: false)
check("stale cache still paints", staleAction.paint)
check("stale cache refreshes", staleAction.refresh)

let noCache = recapCacheAction(fetchedAt: nil, now: now, maxAge: 6 * 3600, force: false)
check("no cache does not paint", !noCache.paint)
check("no cache fetches", noCache.refresh)

let forced = recapCacheAction(fetchedAt: fresh, now: now, maxAge: 6 * 3600, force: true)
check("forced refresh on fresh cache", forced.refresh)

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("all checks passed")
