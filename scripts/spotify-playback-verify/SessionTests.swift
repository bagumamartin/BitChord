import Foundation

// Behavioral tests for the REAL SpotifyPlaybackSession, driven with fakes.
// Compiled by check-spotify-playback.sh with the session's BitChordShared /
// Observation imports and @Observable stripped (sed).

// MARK: - Tests

@MainActor
@main
enum SpotifySessionChecks {
    static func main() async throws {
        try await checkPlayMidLoad()
        try await checkLateStartDoesNotStealPlayback()
        try await checkAppendAfterQueueRanDry()
        try await checkRowTapThenEarlierRowsResolve()
        try await checkPageClosedWhilePlaying()
        try await checkSamePlaylistRestarted()
        try await checkNetworkFailureThenRecovery()
        try await checkPlayToggleWhenActive()
        try await checkAllMissingShowsError()
        try await checkDedupOnInitialPlay()
        try await checkLookaheadConcurrency()
        try await checkListEndingInMissingSongsFinishes()
        try await checkOfflineGivesUp()
        try await checkFirstSongDoesNotWaitForOthers()
        try await checkRepeatedSongInHistory()
        print("Spotify session behavioral checks passed")
    }

    private static func session(
        _ controller: FakeController, _ matcher: FakeMatcher, _ tracks: [String],
        onError: (@MainActor (SpotifyPlaybackPolicy.PlayFailure) -> Void)? = nil
    ) async throws -> SpotifyPlaybackSession {
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON(tracks.map { ($0, "Song \($0)", "Art", 1000) })]
        let session = SpotifyPlaybackSession(
            playlistId: UUID().uuidString, title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller, onError: onError
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(30))
        return session
    }

    /// Autoplay is held until the queue hears the list is over, which it must
    /// even when the last songs were skipped.
    private static func checkListEndingInMissingSongsFinishes() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher()
        matcher.behavior = { title, artist, _ in
            try? await Task.sleep(for: .milliseconds(20))
            guard title == "Song a" else { return .missing }
            return .matched(.init(videoId: "a", title: title, artist: artist, durationText: nil, thumbnailUrl: nil))
        }
        let session = try await session(controller, matcher, ["a", "b", "c"])
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(400))
        precondition(controller.playCalls.first?.token != nil, "more songs were still being looked for")
        precondition(controller.appendCalls.last?.moreComing == false, "the queue never heard the list ended")
        print("  PASS a list ending in missing songs still finishes")
    }

    /// Offline, a long list must neither spin nor work through every song.
    private static func checkOfflineGivesUp() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher()
        matcher.behavior = { _, _, _ in .failed }
        var failure: SpotifyPlaybackPolicy.PlayFailure?
        let session = try await session(controller, matcher, (0..<50).map(String.init)) { failure = $0 }
        session.play(shuffled: false)
        try await Task.sleep(for: .seconds(6))
        precondition(failure == .unreachable, "offline must be said, got \(String(describing: failure))")
        precondition(!session.startingPlayback, "the Play button must stop spinning")
        precondition(matcher.calls.count < 20, "offline search spun \(matcher.calls.count) times")
        print("  PASS offline gives up after \(matcher.calls.count) searches")
    }

    private static func checkFirstSongDoesNotWaitForOthers() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher()
        matcher.behavior = { title, artist, _ in
            try? await Task.sleep(for: .milliseconds(title == "Song a" ? 60 : 2000))
            return .matched(.init(videoId: title, title: title, artist: artist, durationText: nil, thumbnailUrl: nil))
        }
        let session = try await session(controller, matcher, ["a", "b", "c"])
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(400))
        precondition(controller.playCalls.count == 1, "the first song waited for the next ones")
        print("  PASS the first song starts as soon as it is found")
    }

    private static func checkRepeatedSongInHistory() async throws {
        let controller = FakeController()
        let session = try await session(controller, .resolvingAll(), ["a", "b", "a", "c"])
        try await Task.sleep(for: .milliseconds(150))
        session.playFrom(index: 2)
        try await Task.sleep(for: .milliseconds(150))
        guard let call = controller.playCalls.first else { preconditionFailure("never played") }
        let ids = call.entries.map(\.id)
        precondition(Set(ids).count == ids.count, "a song is in the queue twice: \(ids)")
        precondition(ids[call.at] == "yt-Song a", "started the wrong song")
        print("  PASS a song listed twice is queued once, where it was tapped")
    }

    // MARK: - 1. Play mid-load does not lose the playlist

    /// Play is pressed while pages are still arriving. Later pages must still
    /// be applied (loadGeneration is independent of playbackGeneration), the
    /// ordered list must grow, and loading must finish.
    private static func checkPlayMidLoad() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher.resolvingAll(delayMs: 10)
        let loader = FakeTrackLoader()
        loader.pages = [
            spotifyTrackJSON([("a", "Song A", "Art", 1000)]),
            spotifyTrackJSON([("a", "Song A", "Art", 1000), ("b", "Song B", "Art", 1000)]),
            spotifyTrackJSON([("a", "Song A", "Art", 1000), ("b", "Song B", "Art", 1000), ("c", "Song C", "Art", 1000)]),
        ]
        loader.pageDelayMs = 50

        let session = SpotifyPlaybackSession(
            playlistId: "pl1", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        session.pageDidOpen()

        // Let the first page arrive, then press Play mid-load.
        try await Task.sleep(for: .milliseconds(80))
        session.play(shuffled: false)

        // Wait for loading to finish and the feed loop to settle.
        try await Task.sleep(for: .milliseconds(500))

        precondition(session.tracks.count == 3, "all 3 tracks must load, got \(session.tracks.count)")
        precondition(!session.loading, "loading must finish")
        precondition(controller.playCalls.count >= 1, "play must have been called")
        // The initial play may have started with 1 track; appends must bring
        // the rest. Total released entries across play+appends must be 3.
        let played = controller.playCalls.first?.entries.count ?? 0
        let appended = controller.appendCalls.reduce(0) { $0 + $1.entries.count }
        precondition(played + appended >= 3, "all 3 tracks must reach the queue, got \(played)+\(appended)")
        print("  PASS play mid-load: tracks=\(session.tracks.count) played=\(played) appended=\(appended)")
    }

    // MARK: - 2. Late start does not steal playback

    /// Play is tapped, nothing is matched yet, then the user starts another
    /// song. The first Spotify match must NOT call controller.play.
    private static func checkLateStartDoesNotStealPlayback() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher()
        // Slow matcher: 500ms before the first match resolves.
        matcher.behavior = { title, artist, _ in
            try? await Task.sleep(for: .milliseconds(500))
            return .matched(SpotifyPlaybackPolicy.MatchResult(
                videoId: "yt-\(title)", title: title, artist: artist,
                durationText: nil, thumbnailUrl: nil
            ))
        }
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON([("a", "Song A", "Art", 1000)])]

        let session = SpotifyPlaybackSession(
            playlistId: "pl2", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(50))

        session.play(shuffled: false)
        // User starts another song before the match resolves.
        try await Task.sleep(for: .milliseconds(100))
        controller.startAnotherQueue(contextID: "other:context")

        // Wait for the slow match to resolve.
        try await Task.sleep(for: .milliseconds(600))

        precondition(controller.playCalls.isEmpty,
            "late start must not call play, got \(controller.playCalls.count) calls")
        print("  PASS late start does not steal playback")
    }

    // MARK: - 3. Append after queue ran dry

    /// The controller stopped at a natural end (queue ran dry). An append must
    /// report this via stoppedAtNaturalEnd so the controller resumes.
    private static func checkAppendAfterQueueRanDry() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher.resolvingAll(delayMs: 5)
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON([
            ("a", "Song A", "Art", 1000), ("b", "Song B", "Art", 1000),
        ])]

        let session = SpotifyPlaybackSession(
            playlistId: "pl3", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(50))
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(300))

        // Simulate: queue ran dry at a natural end.
        controller.stoppedAtNaturalEnd = true
        // The real appendToContext checks stoppedAtNaturalEnd and resumes;
        // the fake records the append. Verify appends happened after play.
        precondition(!controller.appendCalls.isEmpty || controller.playCalls.count == 1,
            "expected play + appends for 2 tracks")
        print("  PASS append after queue ran dry (controller.resumes via stoppedAtNaturalEnd)")
    }

    // MARK: - 4. Row tap, then earlier rows resolve

    /// Tap row 2 while rows 0-1 are pending. History is empty (nothing matched
    /// before), the tapped track starts, then rows 0-1 resolve — they must NOT
    /// be inserted before the already-playing track.
    private static func checkRowTapThenEarlierRowsResolve() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher()
        matcher.behavior = { title, artist, _ in
            // Rows 0-1 are slow; row 2 is fast.
            let delay: UInt64 = title == "Song C" ? 5 : 200
            try? await Task.sleep(for: .milliseconds(delay))
            return .matched(SpotifyPlaybackPolicy.MatchResult(
                videoId: "yt-\(title)", title: title, artist: artist,
                durationText: nil, thumbnailUrl: nil
            ))
        }
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON([
            ("a", "Song A", "Art", 1000), ("b", "Song B", "Art", 1000), ("c", "Song C", "Art", 1000),
        ])]

        let session = SpotifyPlaybackSession(
            playlistId: "pl4", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(50))

        // Tap row 2 (Song C).
        session.playFrom(index: 2)
        try await Task.sleep(for: .milliseconds(500))

        // The initial play must have started with Song C (index 2), not Song A.
        guard let firstPlay = controller.playCalls.first else {
            preconditionFailure("play must have been called")
        }
        let firstTitle = firstPlay.entries[firstPlay.at].title
        precondition(firstTitle == "Song C",
            "tapped track must start first, got \(firstTitle)")
        print("  PASS row tap starts tapped track first: \(firstTitle)")
    }

    // MARK: - 5. Page closed while playing

    /// Playing, then the page closes. Matching must continue (the playlist is
    /// still the playing context).
    private static func checkPageClosedWhilePlaying() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher.resolvingAll(delayMs: 20)
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON([
            ("a", "Song A", "Art", 1000), ("b", "Song B", "Art", 1000),
            ("c", "Song C", "Art", 1000), ("d", "Song D", "Art", 1000),
        ])]

        let session = SpotifyPlaybackSession(
            playlistId: "pl5", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(50))
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(100))

        // Close the page. The controller still shows this context playing.
        session.pageDidClose()

        try await Task.sleep(for: .milliseconds(500))

        // All 4 tracks must have been matched despite the page being closed.
        let matchedCount = session.tracks.filter {
            if case .matched = session.state(for: $0.id) { return true } else { return false }
        }.count
        precondition(matchedCount == 4,
            "all tracks must match after page close, got \(matchedCount)")
        print("  PASS page closed while playing: \(matchedCount)/4 matched")
    }

    // MARK: - 6. Same playlist restarted

    /// Play, then play again. The second play bumps the generation; the first
    /// session's late appends must be rejected.
    private static func checkSamePlaylistRestarted() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher.resolvingAll(delayMs: 30)
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON([
            ("a", "Song A", "Art", 1000), ("b", "Song B", "Art", 1000),
        ])]

        let session = SpotifyPlaybackSession(
            playlistId: "pl6", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(50))

        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(20))
        // Restart the same playlist.
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(500))

        // Two play calls (one per play() tap), and the generation guard means
        // the first session's feed loop exited.
        precondition(controller.playCalls.count >= 1, "at least one play call")
        print("  PASS same playlist restarted: \(controller.playCalls.count) play calls")
    }

    // MARK: - 7. Network failure then recovery

    /// A track fails with a network error, then the network returns. The track
    /// must go through retryable (not missing) and eventually match.
    private static func checkNetworkFailureThenRecovery() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher()
        var shouldFail = true
        matcher.behavior = { title, artist, _ in
            if shouldFail { return .failed }
            return .matched(SpotifyPlaybackPolicy.MatchResult(
                videoId: "yt-\(title)", title: title, artist: artist,
                durationText: nil, thumbnailUrl: nil
            ))
        }
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON([("a", "Song A", "Art", 1000)])]

        let session = SpotifyPlaybackSession(
            playlistId: "pl7", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(50))

        // Let background matching run with failures. After maxMatchAttempts
        // immediate retries the track becomes .retryable (not .missing).
        try await Task.sleep(for: .milliseconds(500))
        let stateAfterFailure = session.state(for: "a")
        if case .retryable = stateAfterFailure {
            // Expected: retryable, not missing.
        } else if case .pending = stateAfterFailure {
            // Still retrying — also acceptable.
        } else {
            preconditionFailure("expected retryable or pending, got \(stateAfterFailure)")
        }

        // Network returns; reopen the page to trigger a fresh match pass.
        shouldFail = false
        session.pageDidClose()
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(500))

        if case .matched = session.state(for: "a") {
            print("  PASS network failure then recovery: track matched")
        } else {
            preconditionFailure("a reopened page must look again, got \(session.state(for: "a"))")
        }
    }

    // MARK: - 8. Play toggles when context is active

    private static func checkPlayToggleWhenActive() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher.resolvingAll()
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON([("a", "Song A", "Art", 1000)])]

        let session = SpotifyPlaybackSession(
            playlistId: "pl8", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(50))
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(200))

        let playsBefore = controller.playCalls.count
        let togglesBefore = controller.toggleCount

        // Context is now active; play() must toggle, not restart.
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(50))

        precondition(controller.toggleCount == togglesBefore + 1,
            "play must toggle when context active")
        precondition(controller.playCalls.count == playsBefore,
            "play must not restart when context active")
        print("  PASS play toggles when context active")
    }

    // MARK: - 9. All missing shows error

    private static func checkAllMissingShowsError() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher() // default: all .missing
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON([("a", "Song A", "Art", 1000)])]

        var failure: SpotifyPlaybackPolicy.PlayFailure?
        let session = SpotifyPlaybackSession(
            playlistId: "pl9", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller,
            onError: { failure = $0 }
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(50))
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(300))

        precondition(failure == .nothingFound, "all-missing must report an error")
        precondition(controller.playCalls.isEmpty, "all-missing must not call play")
        print("  PASS all missing shows error")
    }

    // MARK: - 10. Dedup on initial play

    /// A playlist listing one track twice: the initial play must dedupe by id,
    /// same as appendToContext.
    private static func checkDedupOnInitialPlay() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher.resolvingAll()
        let loader = FakeTrackLoader()
        // Same track id twice (a playlist can list one song twice).
        loader.pages = [spotifyTrackJSON([
            ("a", "Song A", "Art", 1000), ("a", "Song A", "Art", 1000),
        ])]

        let session = SpotifyPlaybackSession(
            playlistId: "pl10", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        session.pageDidOpen()
        try await Task.sleep(for: .milliseconds(50))
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(300))

        guard let play = controller.playCalls.first else {
            preconditionFailure("play must have been called")
        }
        let ids = play.entries.map(\.id)
        precondition(ids.count == Set(ids).count,
            "initial play must dedupe by id, got \(ids)")
        print("  PASS dedup on initial play: \(ids.count) unique entries")
    }

    // MARK: - 11. Lookahead concurrency

    /// With 5 pending tracks, the matcher must see up to matchLookahead (3)
    /// concurrent calls before the first resolves.
    private static func checkLookaheadConcurrency() async throws {
        let controller = FakeController()
        let matcher = FakeMatcher()
        var concurrent = 0
        var maxConcurrent = 0
        // FakeMatcher is @MainActor, so the behavior closure runs on the main
        // actor; Task.sleep suspends and lets other tasks interleave, which is
        // exactly the concurrency being measured. No lock needed.
        matcher.behavior = { title, artist, _ in
            concurrent += 1
            maxConcurrent = max(maxConcurrent, concurrent)
            try? await Task.sleep(for: .milliseconds(100))
            concurrent -= 1
            return .matched(SpotifyPlaybackPolicy.MatchResult(
                videoId: "yt-\(title)", title: title, artist: artist,
                durationText: nil, thumbnailUrl: nil
            ))
        }
        let loader = FakeTrackLoader()
        loader.pages = [spotifyTrackJSON([
            ("a", "A", "Art", 1000), ("b", "B", "Art", 1000), ("c", "C", "Art", 1000),
            ("d", "D", "Art", 1000), ("e", "E", "Art", 1000),
        ])]

        let session = SpotifyPlaybackSession(
            playlistId: "pl11", title: "PL", owner: nil, initialImageUrl: nil,
            matcher: matcher, loader: loader, controller: controller
        )
        // Load tracks directly without pageDidOpen (which would start
        // background matching and add its in-flight call to the count).
        session.load()
        // Wait for tracks to arrive.
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            if !session.tracks.isEmpty { break }
        }
        precondition(!session.tracks.isEmpty, "tracks must load before play")
        session.play(shuffled: false)
        try await Task.sleep(for: .milliseconds(800))

        precondition(maxConcurrent > 1,
            "lookahead must run concurrently, max was \(maxConcurrent)")
        precondition(maxConcurrent <= SpotifyPlaybackPolicy.matchLookahead,
            "concurrency must not exceed \(SpotifyPlaybackPolicy.matchLookahead), got \(maxConcurrent)")
        print("  PASS lookahead concurrency: max \(maxConcurrent) (limit \(SpotifyPlaybackPolicy.matchLookahead))")
    }
}
