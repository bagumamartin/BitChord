import Foundation

/// Pure logic for Spotify playlist playback: the feeder that releases matched
/// tracks strictly in list order, the match-state machine, cache keys, the
/// generation checks that keep a stale match from landing on a queue that has
/// moved on, and the protocols that let the check script drive the real
/// session with fakes. Kept free of BitChordShared, SwiftUI and
/// PlaybackController so it compiles and runs in isolation.
enum SpotifyPlaybackPolicy {

    // MARK: - Sentinel

    /// The continuation-token sentinel set while Spotify matches are still
    /// pending. `fetchContextContinuation` returns early for it — it is not a
    /// real Innertube token and must never hit the network. `restoreSession`
    /// treats a restored sentinel as nil.
    static let pendingContinuationSentinel = "spotify-pending"

    // MARK: - Match state

    /// The match state of one Spotify track.
    ///
    /// `pending` covers not-yet-attempted and in-flight. `retryable` is a
    /// network or search failure that exhausted its immediate retries but may
    /// succeed when the network returns — shown distinctly from `missing`,
    /// which is a real "no counterpart" answer.
    enum MatchState: Sendable, Equatable {
        case pending
        case retryable
        case matched(MatchResult)
        case missing
    }

    /// A resolved match: the YouTube Music counterpart of a Spotify track.
    struct MatchResult: Codable, Sendable, Equatable {
        let videoId: String
        let title: String
        let artist: String
        let durationText: String?
        let thumbnailUrl: String?
    }

    /// The outcome of one match attempt. A network or search error is
    /// `failed`, not `missing` — only a real "no counterpart" is missing.
    enum MatchOutcome: Sendable, Equatable {
        case matched(MatchResult)
        case missing
        case failed
    }

    /// Why pressing Play started nothing.
    enum PlayFailure: Sendable, Equatable {
        case nothingFound
        case unreachable
    }

    // MARK: - Queue entry (protocol-facing, app-agnostic)

    /// A playable queue entry as the session sees it. The session builds these
    /// from match results; the controller protocol consumes them. Kept separate
    /// from the app's `QueueEntry` so the policy and the test fakes need no
    /// app types.
    struct QueueEntry: Sendable, Equatable {
        let id: String
        let videoId: String
        let title: String
        let artist: String
        let thumbnailUrl: String?
        let durationText: String?
        let albumName: String?
    }

    // MARK: - Protocols (session dependencies, faked in tests)

    /// The matcher: finds a Spotify track's YouTube Music counterpart.
    @MainActor
    protocol Matching: AnyObject {
        func cachedMatch(title: String, artist: String, durationMs: Int64) -> MatchResult?
        func match(title: String, artist: String, durationMs: Int64) async -> MatchOutcome
    }

    /// The track loader: reads a Spotify playlist's tracks and cover.
    @MainActor
    protocol TrackLoading: AnyObject {
        func loadCover(playlistId: String) async -> String?
        func loadTracks(playlistId: String, onPage: @escaping @Sendable (String) -> Void) async -> Result<String, LoadError>
    }

    /// A track-loading failure. Simple enum so the policy stays Error-typed
    /// without pulling in app types.
    enum LoadError: Error, Sendable {
        case message(String)
    }

    /// The playback controller: the subset of `PlaybackController` the session
    /// uses. `PlaybackController` conforms via an extension in the app target.
    @MainActor
    protocol Controlling: AnyObject {
        var playbackContextID: String? { get }
        /// Bumped whenever a new context window is installed. Captured at tap
        /// time so a late initial play can detect that something else started.
        var contextWindowGeneration: UInt64 { get }
        /// True when playback stopped because the queue ran dry at a natural
        /// track end — not a user pause.
        var stoppedAtNaturalEnd: Bool { get }
        var currentEntryID: String? { get }
        func isPlaybackContextPlaying(_ contextID: String) -> Bool
        func isPlaybackContextActive(_ contextID: String) -> Bool
        func togglePlayPause()
        func play(
            entries: [QueueEntry], at index: Int, context: String, contextID: String,
            continuationToken: String?
        )
        @discardableResult
        func appendToContext(entries: [QueueEntry], contextID: String, moreComing: Bool) -> Bool
    }

    // MARK: - Cache key

    /// The disk-cache key for a track. Title, artist and length together,
    /// because the same title by the same artist can be two recordings.
    static func cacheKey(title: String, artist: String, durationMs: Int64) -> String {
        "\(title)\u{1f}\(artist)\u{1f}\(durationMs)"
    }

    // MARK: - Feeder

    /// How many tracks the session matches concurrently, looking ahead past
    /// the first pending one so a slow search does not stall the queue.
    static let matchLookahead = 3

    /// The next entries that may be released to the queue, strictly in list
    /// order, plus the indices of upcoming pending tracks worth matching
    /// concurrently (look-ahead).
    ///
    /// Walks the ordered list from `startIndex`, collecting `matched` tracks
    /// and skipping `missing` and `retryable` ones, and stops at the first
    /// `pending` track — a later match must not jump ahead of an earlier track
    /// still being searched. Returns the releasable indices, the index of that
    /// first pending track, and up to `matchLookahead` pending indices starting
    /// there (the concurrent match batch).
    static func feed<T>(
        _ tracks: [T],
        from startIndex: Int,
        state: (T) -> MatchState
    ) -> (release: [Int], nextPending: Int?, matchBatch: [Int]) {
        var release: [Int] = []
        var i = max(0, startIndex)
        while i < tracks.count {
            switch state(tracks[i]) {
            case .matched:
                release.append(i)
            case .missing, .retryable:
                break // skip, keep walking
            case .pending:
                let batch = pendingBatch(tracks, from: i, state: state)
                return (release, i, batch)
            }
            i += 1
        }
        return (release, nil, [])
    }

    /// Up to `matchLookahead` pending indices starting at `from`, so the
    /// session can search a few tracks at once while still releasing strictly
    /// in order.
    static func pendingBatch<T>(
        _ tracks: [T],
        from startIndex: Int,
        state: (T) -> MatchState
    ) -> [Int] {
        var batch: [Int] = []
        var i = max(0, startIndex)
        while i < tracks.count && batch.count < matchLookahead {
            if case .pending = state(tracks[i]) { batch.append(i) }
            i += 1
        }
        return batch
    }

    /// The matched tracks before `index` that go into the queue as history
    /// when the listener taps a row — earlier songs they have already heard or
    /// skipped past, so Previous works from the tap point.
    static func history<T>(
        _ tracks: [T],
        before index: Int,
        state: (T) -> MatchState
    ) -> [Int] {
        var result: [Int] = []
        for i in 0..<min(index, tracks.count) {
            if case .matched = state(tracks[i]) { result.append(i) }
        }
        return result
    }

    // MARK: - Generation and cancellation

    /// Whether a match result may be applied. A result is dropped when its
    /// generation is not the active one — a new playback session has started
    /// — or when the task was cancelled.
    static func mayApplyResult(generation: UUID, activeGeneration: UUID, isCancelled: Bool) -> Bool {
        !isCancelled && generation == activeGeneration
    }

    /// Whether a background match may be appended to the active queue. The
    /// session's playback generation must still be current *and* the
    /// controller must still be playing this session's context.
    static func mayAppendToQueue(
        generation: UUID,
        activeGeneration: UUID,
        contextID: String,
        activeContextID: String?
    ) -> Bool {
        generation == activeGeneration && activeContextID == contextID
    }

    // MARK: - Session lifecycle

    /// Whether background matching should keep running. It stops only when the
    /// page is closed *and* this playlist is not the playing context — playing
    /// a playlist and then browsing elsewhere must keep filling the queue.
    static func shouldContinueMatching(pageOpen: Bool, isPlayingContext: Bool) -> Bool {
        pageOpen || isPlayingContext
    }

    /// Whether filling must stop for good: a new playback session has started
    /// (including starting the same playlist again), so late matches from the
    /// old session must never append to the new queue.
    static func shouldStopFilling(playbackGeneration: UUID, activeGeneration: UUID) -> Bool {
        playbackGeneration != activeGeneration
    }

    // MARK: - Retry policy

    /// Maximum immediate match attempts before a track becomes `retryable`
    /// (rather than `missing`) — a network failure may resolve when the
    /// network returns, and `retryable` rows are retried on the next session.
    static let maxMatchAttempts = 3

    /// Whether a failed match should be retried immediately.
    static func shouldRetry(attempts: Int) -> Bool {
        attempts < maxMatchAttempts
    }

    /// Backoff before the next immediate attempt: 1s, then 3s.
    static func retryDelay(forAttempt attempts: Int) -> Duration {
        attempts <= 1 ? .seconds(1) : .seconds(3)
    }

    // MARK: - Counts and indices

    /// The number of tracks that were looked for and not found.
    static func missingCount<T>(_ tracks: [T], state: (T) -> MatchState) -> Int {
        tracks.filter { if case .missing = state($0) { return true } else { return false } }.count
    }

    /// The number of tracks still awaiting a match.
    static func pendingCount<T>(_ tracks: [T], state: (T) -> MatchState) -> Int {
        tracks.filter { if case .pending = state($0) { return true } else { return false } }.count
    }

    /// The index within the matched subset that corresponds to a position in
    /// the full list. Used when the listener taps a row: the queue starts at
    /// that row, not at the top.
    static func matchedIndex<T>(
        ofFullIndex fullIndex: Int,
        in tracks: [T],
        state: (T) -> MatchState
    ) -> Int {
        var seen = 0
        for (i, track) in tracks.enumerated() {
            if i == fullIndex { return seen }
            if case .matched = state(track) { seen += 1 }
        }
        return max(0, seen - 1)
    }

    // MARK: - Dedup

    /// Keeps the first occurrence of each entry id, preserving order. Used
    /// both by the initial `play()` and by `appendToContext`, so a playlist
    /// that lists one track twice behaves the same on both paths.
    static func deduplicating(_ entries: [QueueEntry]) -> [QueueEntry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.id).inserted }
    }
}

// MARK: - Spotify page track

/// A Spotify track as the session holds it: the raw metadata from the library
/// bridge. Match state lives on the session, keyed by this track's id.
/// Defined here (not in the matcher) so the session test build needs only the
/// policy file.
struct SpotifyPageTrack: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let artist: String
    let album: String?
    let durationMs: Int64
    let imageUrl: String?

    var durationText: String? {
        guard durationMs > 0 else { return nil }
        let totalSeconds = Int(durationMs / 1000)
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}
