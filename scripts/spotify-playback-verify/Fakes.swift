import Foundation

// Fakes for the SpotifyPlaybackPolicy protocols, so the REAL
// SpotifyPlaybackSession.swift can be compiled and driven in the check script.
// These live beside the policy types (same module in the test build).

// MARK: - Fake controller

@MainActor
final class FakeController: SpotifyPlaybackPolicy.Controlling {
    var playbackContextID: String?
    var contextWindowGeneration: UInt64 = 0
    var stoppedAtNaturalEnd = false
    var currentEntryID: String?

    private(set) var playingContextID: String?
    private(set) var activeContextID: String?
    private(set) var playCalls: [(entries: [SpotifyPlaybackPolicy.QueueEntry], at: Int, contextID: String, token: String?)] = []
    private(set) var appendCalls: [(entries: [SpotifyPlaybackPolicy.QueueEntry], contextID: String, moreComing: Bool)] = []
    private(set) var toggleCount = 0

    /// When true, appendToContext returns false (another queue started).
    var rejectAppends = false

    func isPlaybackContextPlaying(_ contextID: String) -> Bool {
        playingContextID == contextID
    }

    func isPlaybackContextActive(_ contextID: String) -> Bool {
        activeContextID == contextID
    }

    func togglePlayPause() {
        toggleCount += 1
    }

    func play(
        entries: [SpotifyPlaybackPolicy.QueueEntry],
        at index: Int,
        context: String,
        contextID: String,
        continuationToken: String?
    ) {
        contextWindowGeneration += 1
        playbackContextID = contextID
        playingContextID = contextID
        activeContextID = contextID
        currentEntryID = entries.indices.contains(index) ? entries[index].id : entries.first?.id
        playCalls.append((entries, at: index, contextID: contextID, token: continuationToken))
    }

    @discardableResult
    func appendToContext(
        entries: [SpotifyPlaybackPolicy.QueueEntry],
        contextID: String,
        moreComing: Bool
    ) -> Bool {
        guard !rejectAppends, playbackContextID == contextID else { return false }
        appendCalls.append((entries, contextID: contextID, moreComing: moreComing))
        return true
    }

    /// Simulates another queue starting: bumps the generation, changes context.
    func startAnotherQueue(contextID: String) {
        contextWindowGeneration += 1
        playbackContextID = contextID
        playingContextID = contextID
        activeContextID = contextID
        currentEntryID = "other-track"
    }

    func reset() {
        playbackContextID = nil
        contextWindowGeneration = 0
        stoppedAtNaturalEnd = false
        currentEntryID = nil
        playingContextID = nil
        activeContextID = nil
        playCalls = []
        appendCalls = []
        toggleCount = 0
        rejectAppends = false
    }
}

// MARK: - Fake matcher

@MainActor
final class FakeMatcher: SpotifyPlaybackPolicy.Matching {
    typealias Match = SpotifyPlaybackPolicy.MatchResult
    typealias Outcome = SpotifyPlaybackPolicy.MatchOutcome

    /// Set by the test: title → outcome (or a closure for dynamic behavior).
    var behavior: (String, String, Int64) async -> Outcome = { _, _, _ in .missing }
    private(set) var calls: [(title: String, artist: String, durationMs: Int64)] = []
    private var cache: [String: Match] = [:]

    func cachedMatch(title: String, artist: String, durationMs: Int64) -> Match? {
        cache[SpotifyPlaybackPolicy.cacheKey(title: title, artist: artist, durationMs: durationMs)]
    }

    func match(title: String, artist: String, durationMs: Int64) async -> Outcome {
        calls.append((title, artist, durationMs))
        let outcome = await behavior(title, artist, durationMs)
        if case .matched(let m) = outcome {
            cache[SpotifyPlaybackPolicy.cacheKey(title: title, artist: artist, durationMs: durationMs)] = m
        }
        return outcome
    }

    func callCount(forTitle title: String) -> Int {
        calls.filter { $0.title == title }.count
    }

    func reset() {
        calls = []
        cache = [:]
        behavior = { _, _, _ in .missing }
    }

    /// Helper: a matcher that resolves everything after a delay.
    static func resolvingAll(delayMs: UInt64 = 0) -> FakeMatcher {
        let m = FakeMatcher()
        m.behavior = { title, artist, _ in
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
            return .matched(Match(
                videoId: "yt-\(title)", title: title, artist: artist,
                durationText: nil, thumbnailUrl: nil
            ))
        }
        return m
    }
}

// MARK: - Fake track loader

@MainActor
final class FakeTrackLoader: SpotifyPlaybackPolicy.TrackLoading {
    /// Pages to deliver, in order. Each page is a JSON string.
    var pages: [String] = []
    /// Delay before each page is delivered (simulates slow loading).
    var pageDelayMs: UInt64 = 0
    /// Error to return instead of pages.
    var error: String?
    private(set) var loadCount = 0

    func loadCover(playlistId: String) async -> String? {
        "https://example.com/cover.jpg"
    }

    func loadTracks(playlistId: String, onPage: @escaping @Sendable (String) -> Void) async -> Result<String, SpotifyPlaybackPolicy.LoadError> {
        loadCount += 1
        if let error { return .failure(.message(error)) }
        var last = ""
        for page in pages {
            if pageDelayMs > 0 { try? await Task.sleep(for: .milliseconds(pageDelayMs)) }
            onPage(page)
            last = page
        }
        return .success(last)
    }

    func reset() {
        pages = []
        pageDelayMs = 0
        error = nil
        loadCount = 0
    }
}

// MARK: - Track JSON helper

func spotifyTrackJSON(_ tracks: [(id: String, title: String, artist: String, durationMs: Int64)]) -> String {
    let items = tracks.map { t in
        "{\"id\":\"\(t.id)\",\"title\":\"\(t.title)\",\"artist\":\"\(t.artist)\",\"durationMs\":\(t.durationMs),\"album\":null,\"imageUrl\":null}"
    }.joined(separator: ",")
    return "{\"tracks\":[\(items)]}"
}
