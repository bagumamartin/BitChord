import Foundation

/// Behavior tests for the Spotify playback feeder and session decisions.
@main
enum SpotifyPlaybackChecks {
    static func main() async throws {
        FileHandle.standardError.write(Data("checking feeder: strict order\n".utf8))
        checkFeederStrictOrder()
        FileHandle.standardError.write(Data("checking feeder: first track missing\n".utf8))
        checkFeederFirstMissing()
        FileHandle.standardError.write(Data("checking feeder: all missing\n".utf8))
        checkFeederAllMissing()
        FileHandle.standardError.write(Data("checking feeder: out-of-order resolution\n".utf8))
        checkFeederOutOfOrder()
        FileHandle.standardError.write(Data("checking feeder: history before tap\n".utf8))
        checkFeederHistory()
        FileHandle.standardError.write(Data("checking feeder: retryable skipped\n".utf8))
        checkFeederRetryableSkipped()
        FileHandle.standardError.write(Data("checking feeder: lookahead batch\n".utf8))
        checkFeederLookaheadBatch()
        FileHandle.standardError.write(Data("checking retry policy\n".utf8))
        checkRetryPolicy()
        FileHandle.standardError.write(Data("checking session lifecycle\n".utf8))
        checkSessionLifecycle()
        FileHandle.standardError.write(Data("checking generation invalidation\n".utf8))
        checkGenerationInvalidation()
        FileHandle.standardError.write(Data("checking cache keys\n".utf8))
        checkCacheKeys()
        FileHandle.standardError.write(Data("checking dedup\n".utf8))
        checkDedup()
        print("Spotify playback policy checks passed")
    }

    private static func checkFeederStrictOrder() {
        let tracks = ["t0", "t1", "t2", "t3", "t4"]
        var states: [String: SpotifyPlaybackPolicy.MatchState] = [
            "t0": .matched(result("v0")),
            "t1": .pending,
            "t2": .matched(result("v2")),
            "t3": .pending,
            "t4": .matched(result("v4")),
        ]
        let stateFn: (String) -> SpotifyPlaybackPolicy.MatchState = { states[$0] ?? .pending }

        let (release1, pending1, _) = SpotifyPlaybackPolicy.feed(tracks, from: 0, state: stateFn)
        precondition(release1 == [0], "expected [0], got \(release1)")
        precondition(pending1 == 1, "expected nextPending=1")

        states["t1"] = .matched(result("v1"))
        let (release2, pending2, _) = SpotifyPlaybackPolicy.feed(tracks, from: 1, state: stateFn)
        precondition(release2 == [1, 2], "expected [1, 2], got \(release2)")
        precondition(pending2 == 3, "expected nextPending=3")

        states["t3"] = .matched(result("v3"))
        let (release3, pending3, _) = SpotifyPlaybackPolicy.feed(tracks, from: 3, state: stateFn)
        precondition(release3 == [3, 4], "expected [3, 4], got \(release3)")
        precondition(pending3 == nil, "expected no pending")
    }

    private static func checkFeederFirstMissing() {
        let tracks = ["t0", "t1", "t2"]
        let states: [String: SpotifyPlaybackPolicy.MatchState] = [
            "t0": .missing,
            "t1": .matched(result("v1")),
            "t2": .matched(result("v2")),
        ]
        let stateFn: (String) -> SpotifyPlaybackPolicy.MatchState = { states[$0] ?? .pending }

        let (release, pending, _) = SpotifyPlaybackPolicy.feed(tracks, from: 0, state: stateFn)
        precondition(release == [1, 2], "expected [1, 2], got \(release)")
        precondition(pending == nil, "expected no pending")
    }

    private static func checkFeederAllMissing() {
        let tracks = ["t0", "t1", "t2"]
        let states: [String: SpotifyPlaybackPolicy.MatchState] = [
            "t0": .missing, "t1": .missing, "t2": .missing,
        ]
        let stateFn: (String) -> SpotifyPlaybackPolicy.MatchState = { states[$0] ?? .pending }

        let (release, pending, _) = SpotifyPlaybackPolicy.feed(tracks, from: 0, state: stateFn)
        precondition(release.isEmpty, "expected no releases")
        precondition(pending == nil, "expected no pending")
    }

    private static func checkFeederOutOfOrder() {
        let tracks = (0..<6).map { "t\($0)" }
        var states: [String: SpotifyPlaybackPolicy.MatchState] = [:]
        let stateFn: (String) -> SpotifyPlaybackPolicy.MatchState = { states[$0] ?? .pending }

        states["t5"] = .matched(result("v5"))
        let (r1, p1, _) = SpotifyPlaybackPolicy.feed(tracks, from: 0, state: stateFn)
        precondition(r1.isEmpty, "t5 must not jump ahead: got \(r1)")
        precondition(p1 == 0, "nextPending should be 0")

        states["t0"] = .matched(result("v0"))
        let (r2, p2, _) = SpotifyPlaybackPolicy.feed(tracks, from: 0, state: stateFn)
        precondition(r2 == [0], "expected [0], got \(r2)")
        precondition(p2 == 1, "nextPending should be 1")

        states["t1"] = .matched(result("v1"))
        states["t2"] = .matched(result("v2"))
        let (r3, p3, _) = SpotifyPlaybackPolicy.feed(tracks, from: 1, state: stateFn)
        precondition(r3 == [1, 2], "expected [1, 2], got \(r3)")
        precondition(p3 == 3, "nextPending should be 3")

        states["t3"] = .matched(result("v3"))
        states["t4"] = .matched(result("v4"))
        let (r4, p4, _) = SpotifyPlaybackPolicy.feed(tracks, from: 3, state: stateFn)
        precondition(r4 == [3, 4, 5], "expected [3, 4, 5], got \(r4)")
        precondition(p4 == nil, "all resolved")
    }

    private static func checkFeederHistory() {
        let tracks = ["t0", "t1", "t2", "t3", "t4"]
        let states: [String: SpotifyPlaybackPolicy.MatchState] = [
            "t0": .matched(result("v0")),
            "t1": .missing,
            "t2": .matched(result("v2")),
            "t3": .matched(result("v3")),
            "t4": .pending,
        ]
        let stateFn: (String) -> SpotifyPlaybackPolicy.MatchState = { states[$0] ?? .pending }

        let history = SpotifyPlaybackPolicy.history(tracks, before: 3, state: stateFn)
        precondition(history == [0, 2], "expected history [0, 2], got \(history)")

        let (release, pending, _) = SpotifyPlaybackPolicy.feed(tracks, from: 3, state: stateFn)
        precondition(release == [3], "expected [3], got \(release)")
        precondition(pending == 4, "expected nextPending=4")
    }

    private static func checkFeederRetryableSkipped() {
        let tracks = ["t0", "t1", "t2"]
        let states: [String: SpotifyPlaybackPolicy.MatchState] = [
            "t0": .retryable,
            "t1": .matched(result("v1")),
            "t2": .matched(result("v2")),
        ]
        let stateFn: (String) -> SpotifyPlaybackPolicy.MatchState = { states[$0] ?? .pending }

        // Retryable is skipped like missing — it does not block the feed.
        let (release, pending, _) = SpotifyPlaybackPolicy.feed(tracks, from: 0, state: stateFn)
        precondition(release == [1, 2], "retryable must be skipped, got \(release)")
        precondition(pending == nil, "expected no pending")
    }

    private static func checkFeederLookaheadBatch() {
        let tracks = (0..<6).map { "t\($0)" }
        let states: [String: SpotifyPlaybackPolicy.MatchState] = [:]
        let stateFn: (String) -> SpotifyPlaybackPolicy.MatchState = { states[$0] ?? .pending }

        // All pending: batch should be the first matchLookahead (3) indices.
        let (_, pending, batch) = SpotifyPlaybackPolicy.feed(tracks, from: 0, state: stateFn)
        precondition(pending == 0, "first pending is 0")
        precondition(batch == [0, 1, 2], "batch should be [0,1,2], got \(batch)")
        precondition(batch.count == SpotifyPlaybackPolicy.matchLookahead,
            "batch must not exceed matchLookahead")
    }

    private static func checkRetryPolicy() {
        precondition(SpotifyPlaybackPolicy.shouldRetry(attempts: 1))
        precondition(SpotifyPlaybackPolicy.shouldRetry(attempts: 2))
        precondition(!SpotifyPlaybackPolicy.shouldRetry(attempts: 3))
        precondition(SpotifyPlaybackPolicy.retryDelay(forAttempt: 1) == .seconds(1))
        precondition(SpotifyPlaybackPolicy.retryDelay(forAttempt: 2) == .seconds(3))
    }

    private static func checkSessionLifecycle() {
        precondition(SpotifyPlaybackPolicy.shouldContinueMatching(pageOpen: true, isPlayingContext: false))
        precondition(SpotifyPlaybackPolicy.shouldContinueMatching(pageOpen: false, isPlayingContext: true))
        precondition(SpotifyPlaybackPolicy.shouldContinueMatching(pageOpen: true, isPlayingContext: true))
        precondition(!SpotifyPlaybackPolicy.shouldContinueMatching(pageOpen: false, isPlayingContext: false))
    }

    private static func checkGenerationInvalidation() {
        let oldGen = UUID()
        let newGen = UUID()

        precondition(SpotifyPlaybackPolicy.mayAppendToQueue(
            generation: oldGen, activeGeneration: oldGen,
            contextID: "spotify:playlist:a", activeContextID: "spotify:playlist:a"
        ))
        precondition(!SpotifyPlaybackPolicy.mayAppendToQueue(
            generation: oldGen, activeGeneration: newGen,
            contextID: "spotify:playlist:a", activeContextID: "spotify:playlist:a"
        ))
        precondition(!SpotifyPlaybackPolicy.mayAppendToQueue(
            generation: oldGen, activeGeneration: oldGen,
            contextID: "spotify:playlist:a", activeContextID: "spotify:playlist:b"
        ))
        precondition(!SpotifyPlaybackPolicy.shouldStopFilling(playbackGeneration: oldGen, activeGeneration: oldGen))
        precondition(SpotifyPlaybackPolicy.shouldStopFilling(playbackGeneration: oldGen, activeGeneration: newGen))
        precondition(SpotifyPlaybackPolicy.mayApplyResult(generation: oldGen, activeGeneration: oldGen, isCancelled: false))
        precondition(!SpotifyPlaybackPolicy.mayApplyResult(generation: oldGen, activeGeneration: newGen, isCancelled: false))
        precondition(!SpotifyPlaybackPolicy.mayApplyResult(generation: oldGen, activeGeneration: oldGen, isCancelled: true))
    }

    private static func checkCacheKeys() {
        let a = SpotifyPlaybackPolicy.cacheKey(title: "Song", artist: "Artist", durationMs: 180_000)
        let b = SpotifyPlaybackPolicy.cacheKey(title: "Song", artist: "Artist", durationMs: 180_000)
        precondition(a == b, "identical tracks must share a cache key")
        let c = SpotifyPlaybackPolicy.cacheKey(title: "Song", artist: "Artist", durationMs: 200_000)
        precondition(a != c, "different durations must not share a cache key")
    }

    private static func checkDedup() {
        let entries = [
            SpotifyPlaybackPolicy.QueueEntry(id: "a", videoId: "a", title: "A", artist: "X", thumbnailUrl: nil, durationText: nil, albumName: nil),
            SpotifyPlaybackPolicy.QueueEntry(id: "b", videoId: "b", title: "B", artist: "X", thumbnailUrl: nil, durationText: nil, albumName: nil),
            SpotifyPlaybackPolicy.QueueEntry(id: "a", videoId: "a", title: "A", artist: "X", thumbnailUrl: nil, durationText: nil, albumName: nil),
        ]
        let deduped = SpotifyPlaybackPolicy.deduplicating(entries)
        precondition(deduped.count == 2, "expected 2 after dedup, got \(deduped.count)")
        precondition(deduped[0].id == "a" && deduped[1].id == "b", "first occurrence kept, order preserved")
    }

    private static func result(_ videoId: String) -> SpotifyPlaybackPolicy.MatchResult {
        SpotifyPlaybackPolicy.MatchResult(
            videoId: videoId, title: "T", artist: "A",
            durationText: nil, thumbnailUrl: nil
        )
    }
}
