import Foundation

/// Behavior tests for SpotifyPlaybackMatcher: in-flight dedup, error vs
/// missing, and the disk cache. Uses the fake SpotifyImportBridge from
/// Stubs.swift.
@MainActor
@main
enum SpotifyMatcherChecks {
    static func main() async throws {
        FileHandle.standardError.write(Data("checking matcher: error vs missing\n".utf8))
        try await checkErrorVsMissing()
        FileHandle.standardError.write(Data("checking matcher: in-flight dedup\n".utf8))
        try await checkInFlightDedup()
        FileHandle.standardError.write(Data("checking matcher: cache hit avoids search\n".utf8))
        try await checkCacheHit()
        FileHandle.standardError.write(Data("checking matcher: network error then success\n".utf8))
        try await checkErrorThenSuccess()
        print("Spotify matcher checks passed")
    }

    // MARK: - Error vs missing

    /// A bridge error message is `failed` (retryable), not `missing`.
    /// A well-formed MISSING status is `missing` (permanent).
    private static func checkErrorVsMissing() async throws {
        let matcher = SpotifyPlaybackMatcher.shared
        let bridge = SpotifyImportBridge.shared
        bridge.reset()

        // Error message → failed.
        SpotifyImportBridge.handler = { _, _, _, _, reply in
            reply(nil, "network timeout")
        }
        let r1 = await matcher.match(title: "ErrSong", artist: "A", durationMs: 1000)
        guard case .failed = r1 else {
            preconditionFailure("error message should be .failed, got \(r1)")
        }

        // nil JSON → failed.
        SpotifyImportBridge.handler = { _, _, _, _, reply in
            reply(nil, nil)
        }
        let r2 = await matcher.match(title: "NilSong", artist: "A", durationMs: 1000)
        guard case .failed = r2 else {
            preconditionFailure("nil JSON should be .failed, got \(r2)")
        }

        // Well-formed MISSING → missing.
        SpotifyImportBridge.handler = { _, _, _, _, reply in
            reply("{\"status\":\"MISSING\"}", nil)
        }
        let r3 = await matcher.match(title: "MissSong", artist: "A", durationMs: 1000)
        guard case .missing = r3 else {
            preconditionFailure("MISSING status should be .missing, got \(r3)")
        }

        // Well-formed MATCHED → matched.
        SpotifyImportBridge.handler = { _, _, _, _, reply in
            reply("{\"status\":\"MATCHED\",\"videoId\":\"abc\",\"title\":\"T\",\"artist\":\"A\"}", nil)
        }
        let r4 = await matcher.match(title: "HitSong", artist: "A", durationMs: 1000)
        guard case .matched(let m) = r4, m.videoId == "abc" else {
            preconditionFailure("MATCHED status should be .matched, got \(r4)")
        }
    }

    // MARK: - In-flight dedup

    /// Two concurrent match() calls for the same track share one search.
    private static func checkInFlightDedup() async throws {
        let matcher = SpotifyPlaybackMatcher.shared
        let bridge = SpotifyImportBridge.shared
        bridge.reset()

        var replyContinuation: CheckedContinuation<Void, Never>?
        let gate = Task { () -> Void in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                replyContinuation = cont
            }
        }

        SpotifyImportBridge.handler = { _, _, _, _, reply in
            // Hold the reply until the test releases the gate, so both calls
            // are genuinely in flight at the same time.
            Task {
                await gate.value
                reply("{\"status\":\"MATCHED\",\"videoId\":\"dedup\",\"title\":\"T\",\"artist\":\"A\"}", nil)
            }
        }

        async let r1 = matcher.match(title: "DedupSong", artist: "A", durationMs: 5000)
        async let r2 = matcher.match(title: "DedupSong", artist: "A", durationMs: 5000)

        // Let both calls reach the bridge, then release the reply.
        try await Task.sleep(for: .milliseconds(100))
        replyContinuation?.resume()

        let (v1, v2) = await (r1, r2)
        guard case .matched = v1, case .matched = v2 else {
            preconditionFailure("both should be matched")
        }

        let dedupCalls = bridge.calls.filter { $0.title == "DedupSong" }
        precondition(dedupCalls.count == 1, "expected 1 search for duplicate track, got \(dedupCalls.count)")
    }

    // MARK: - Cache hit avoids search

    private static func checkCacheHit() async throws {
        let matcher = SpotifyPlaybackMatcher.shared
        let bridge = SpotifyImportBridge.shared
        bridge.reset()

        // First call: searches and caches.
        SpotifyImportBridge.handler = { _, _, _, _, reply in
            reply("{\"status\":\"MATCHED\",\"videoId\":\"cached\",\"title\":\"T\",\"artist\":\"A\"}", nil)
        }
        let r1 = await matcher.match(title: "CacheSong", artist: "A", durationMs: 7000)
        guard case .matched = r1 else { preconditionFailure("first call should match") }

        // Second call: served from cache, no new search.
        let callsBefore = bridge.calls.count
        let r2 = await matcher.match(title: "CacheSong", artist: "A", durationMs: 7000)
        guard case .matched(let m) = r2, m.videoId == "cached" else {
            preconditionFailure("second call should return cached match")
        }
        precondition(bridge.calls.count == callsBefore, "cache hit must not search again")
    }

    // MARK: - Network error then success

    /// A failed search leaves the track retryable; a later call succeeds.
    private static func checkErrorThenSuccess() async throws {
        let matcher = SpotifyPlaybackMatcher.shared
        let bridge = SpotifyImportBridge.shared
        bridge.reset()

        var shouldFail = true
        SpotifyImportBridge.handler = { _, _, _, _, reply in
            if shouldFail {
                reply(nil, "connection reset")
            } else {
                reply("{\"status\":\"MATCHED\",\"videoId\":\"recovered\",\"title\":\"T\",\"artist\":\"A\"}", nil)
            }
        }

        let r1 = await matcher.match(title: "FlakySong", artist: "A", durationMs: 9000)
        guard case .failed = r1 else {
            preconditionFailure("first attempt should fail, got \(r1)")
        }

        shouldFail = false
        let r2 = await matcher.match(title: "FlakySong", artist: "A", durationMs: 9000)
        guard case .matched(let m) = r2, m.videoId == "recovered" else {
            preconditionFailure("retry should succeed, got \(r2)")
        }
    }
}
