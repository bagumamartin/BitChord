import Foundation
import Observation
import BitChordShared

/// One Spotify playlist's playback session: its tracks, their match states,
/// and the filling of the playback queue.
///
/// The session outlives the page that opened it. It is held by
/// `SpotifyPlaybackStore` keyed by playlist id, so playing a playlist and then
/// browsing elsewhere keeps the queue filling — matching stops only when the
/// page is closed *and* this playlist is no longer the playing context, or
/// when another queue starts (which bumps the generation and invalidates every
/// in-flight result).
///
/// The view only renders this object; all matching and queue logic lives here.
/// Dependencies go through the protocols in `SpotifyPlaybackPolicy` so the
/// check script can drive the real session with fakes.
@MainActor
@Observable
final class SpotifyPlaybackSession {
    let playlistId: String
    let contextID: String
    let title: String
    let owner: String?
    let initialImageUrl: String?

    // MARK: Observable state (rendered by the view)

    private(set) var tracks: [SpotifyPageTrack] = []
    private(set) var matchStates: [String: SpotifyPlaybackPolicy.MatchState] = [:]
    private(set) var loading = false
    private(set) var error: String?
    private(set) var coverUrl: String?
    /// True while a play was requested but no track has matched yet — the
    /// Play button shows progress instead of a no-op.
    private(set) var startingPlayback = false

    // MARK: Generations

    /// Bumped on every play/shuffle/row-tap. Invalidates in-flight matches and
    /// scheduled appends from the previous playback session.
    private var playbackGeneration = UUID()
    /// Bumped on every load. Independent of `playbackGeneration` so pressing
    /// Play mid-load does not drop arriving pages.
    private var loadGeneration = UUID()

    // MARK: Playback state

    /// The track order for this playback session — shuffled once for Shuffle,
    /// original order otherwise. Grows as pages arrive mid-play.
    private var orderedTracks: [SpotifyPageTrack] = []
    /// Whether the ordered list is shuffled (newcomers are shuffled in).
    private var isShuffled = false
    /// Number of pages currently showing this session. Internal so the store
    /// can drop idle sessions.
    var pageOpenCount = 0
    private var matchTask: Task<Void, Never>?
    /// Identity token for the current matchTask. A cancelled task's cleanup
    /// checks this before nilling matchTask, so it cannot clear a newer task.
    private var matchTaskToken = UUID()
    private var feedTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var retryCounts: [String: Int] = [:]
    /// Controller generation captured at tap time; the initial play is
    /// abandoned if anything else started playback since.
    private var tapControllerGeneration: UInt64 = 0
    private var tapControllerEntryID: String?
    private let matcher: any SpotifyPlaybackPolicy.Matching
    private let loader: any SpotifyPlaybackPolicy.TrackLoading
    private let controller: any SpotifyPlaybackPolicy.Controlling
    private let onError: (@MainActor (SpotifyPlaybackPolicy.PlayFailure) -> Void)?

    init(
        playlistId: String,
        title: String,
        owner: String?,
        initialImageUrl: String?,
        matcher: any SpotifyPlaybackPolicy.Matching,
        loader: any SpotifyPlaybackPolicy.TrackLoading,
        controller: any SpotifyPlaybackPolicy.Controlling,
        onError: (@MainActor (SpotifyPlaybackPolicy.PlayFailure) -> Void)? = nil
    ) {
        self.playlistId = playlistId
        self.contextID = "spotify:playlist:\(playlistId)"
        self.title = title
        self.owner = owner
        self.initialImageUrl = initialImageUrl
        self.matcher = matcher
        self.loader = loader
        self.controller = controller
        self.onError = onError
    }

    // MARK: Derived state for the view

    var displayImageUrl: String? { coverUrl ?? initialImageUrl }

    var totalDurationMs: Int64 {
        tracks.reduce(0) { $0 + $1.durationMs }
    }

    var unmatchedCount: Int {
        SpotifyPlaybackPolicy.missingCount(tracks) { matchStates[$0.id] ?? .pending }
    }

    var retryableCount: Int {
        tracks.filter {
            if case .retryable = matchStates[$0.id] ?? .pending { return true } else { return false }
        }.count
    }

    func state(for trackId: String) -> SpotifyPlaybackPolicy.MatchState {
        matchStates[trackId] ?? .pending
    }

    var isPlayingContext: Bool {
        controller.isPlaybackContextPlaying(contextID)
    }

    var isContextActive: Bool {
        controller.isPlaybackContextActive(contextID)
    }

    // MARK: Page lifecycle

    func pageDidOpen() {
        pageOpenCount += 1
        retryCounts = [:]
        // Refresh on reopen: keep old rows visible, fetch fresh ones.
        if !loading { load() }
        startMatchingIfNeeded()
    }

    func pageDidClose() {
        pageOpenCount = max(0, pageOpenCount - 1)
        stopMatchingIfNeeded()
    }

    // MARK: Loading

    func load() {
        guard !loading else { return }
        loading = true
        error = nil
        let gen = UUID()
        loadGeneration = gen

        Task { [weak self] in
            guard let self else { return }
            let url = await self.loader.loadCover(playlistId: self.playlistId)
            guard gen == self.loadGeneration else { return }
            if let url { self.coverUrl = url }
        }

        loadTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.loader.loadTracks(playlistId: self.playlistId) { json in
                Task { @MainActor in
                    // A page can land after the finished list it is part of.
                    guard gen == self.loadGeneration, self.loading else { return }
                    self.applyPage(json)
                }
            }
            await MainActor.run { [weak self] in
                guard let self, gen == self.loadGeneration else { return }
                switch result {
                case .success(let json):
                    self.applyPage(json)
                case .failure(let loadError):
                    switch loadError {
                    case .message(let message): self.error = message
                    }
                }
                self.loading = false
                self.startMatchingIfNeeded()
                self.growOrderedTracksIfPlaying()
            }
        }
    }

    private func applyPage(_ json: String) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["tracks"] as? [[String: Any]] else { return }

        let newTracks: [SpotifyPageTrack] = items.compactMap { item in
            guard let id = item["id"] as? String,
                  let title = item["title"] as? String,
                  let artist = item["artist"] as? String else { return nil }
            return SpotifyPageTrack(
                id: id,
                title: title,
                artist: artist,
                album: item["album"] as? String,
                durationMs: (item["durationMs"] as? NSNumber)?.int64Value ?? 0,
                imageUrl: item["imageUrl"] as? String
            )
        }

        let knownIds = Set(newTracks.map(\.id))
        let previousCount = tracks.count
        tracks = newTracks
        matchStates = matchStates.filter { knownIds.contains($0.key) }

        for track in newTracks where matchStates[track.id] == nil {
            if let cached = matcher.cachedMatch(
                title: track.title, artist: track.artist, durationMs: track.durationMs
            ) {
                matchStates[track.id] = .matched(cached)
            }
        }

        // If playback already started, grow the ordered list with newcomers.
        if newTracks.count > previousCount {
            growOrderedTracksIfPlaying()
        }
    }

    /// Appends newly arrived tracks to the ordered list while a playback
    /// session is active. Unshuffled: append in arrival order. Shuffled:
    /// shuffle the newcomers and append them.
    private func growOrderedTracksIfPlaying() {
        guard !orderedTracks.isEmpty || startingPlayback else { return }
        let knownIds = Set(orderedTracks.map(\.id))
        let newcomers = tracks.filter { !knownIds.contains($0.id) }
        guard !newcomers.isEmpty else { return }
        if isShuffled {
            orderedTracks.append(contentsOf: newcomers.shuffled())
        } else {
            orderedTracks.append(contentsOf: newcomers)
        }
    }

    // MARK: Playback

    /// Starts playback from the top, or toggles play/pause when this context
    /// is already active. For Shuffle the list is shuffled once here;
    /// `play()` is told not to reshuffle.
    func play(shuffled: Bool) {
        // Toggle when this context is already the active one.
        if !shuffled && controller.isPlaybackContextActive(contextID) {
            controller.togglePlayPause()
            return
        }
        beginPlayback(shuffled: shuffled, startAt: 0)
    }

    /// Starts playback from a tapped row. Matched tracks before it go in as
    /// history; the tapped track starts at once; later ones follow the feeder.
    func playFrom(index: Int) {
        guard tracks.indices.contains(index) else { return }
        beginPlayback(shuffled: false, startAt: index)
    }

    private func beginPlayback(shuffled: Bool, startAt: Int) {
        let gen = UUID()
        playbackGeneration = gen
        isShuffled = shuffled
        orderedTracks = shuffled ? tracks.shuffled() : tracks
        retryCounts = [:]
        startingPlayback = true
        // Capture the controller's generation so a late initial play can
        // detect that the user started something else in the meantime.
        tapControllerGeneration = controller.contextWindowGeneration
        tapControllerEntryID = controller.currentEntryID

        // The feed loop takes over matching; stop the background pre-match.
        matchTask?.cancel()
        matchTask = nil
        feedTask?.cancel()
        feedTask = Task { [weak self] in
            guard let self else { return }
            await self.matchAndRelease(gen: gen, startAt: startAt, initialPlay: true)
            await MainActor.run { [weak self] in
                guard let self, gen == self.playbackGeneration else { return }
                self.startingPlayback = false
                self.feedTask = nil
                // Feed loop ended for any reason; if the page is open, finish
                // the remaining pending rows in the background.
                self.startMatchingIfNeeded()
            }
        }
    }

    // MARK: Matching + feeding loop

    /// The heart of the session. Matches pending tracks with look-ahead (up to
    /// `matchLookahead` concurrent searches), then releases whatever the
    /// feeder unblocks — strictly in list order. Repeats until every track is
    /// resolved, loading is unfinished (waits for more tracks), or the session
    /// is invalidated.
    private func matchAndRelease(gen: UUID, startAt: Int, initialPlay: Bool) async {
        var startIndex = startAt
        var isInitial = initialPlay

        while !Task.isCancelled {
            guard gen == playbackGeneration else { return }
            guard shouldKeepGoing(gen: gen, isFeedLoop: true, isInitialPlay: isInitial) else { return }

            // A late start must not steal playback: if the controller moved on
            // since the tap, abandon the initial play.
            if isInitial && !stillOwnsInitialPlay() { return }

            let stateFn: (SpotifyPageTrack) -> SpotifyPlaybackPolicy.MatchState = {
                self.matchStates[$0.id] ?? .pending
            }

            let (release, nextPending, matchBatch) = SpotifyPlaybackPolicy.feed(
                orderedTracks, from: startIndex, state: stateFn
            )

            if !release.isEmpty {
                let entries = SpotifyPlaybackPolicy.deduplicating(
                    release.compactMap { self.entry(for: orderedTracks[$0]) }
                )
                if isInitial {
                    let history = startAt > 0
                        ? SpotifyPlaybackPolicy.history(orderedTracks, before: startAt, state: stateFn)
                        : []
                    // The queue holds a song once, so one listed twice stays
                    // where it was tapped.
                    let upcoming = Set(entries.map(\.id))
                    let historyEntries = SpotifyPlaybackPolicy.deduplicating(
                        history.compactMap { self.entry(for: orderedTracks[$0]) }
                    ).filter { !upcoming.contains($0.id) }
                    let allEntries = historyEntries + entries
                    let playIndex = historyEntries.count
                    guard !allEntries.isEmpty else { return }

                    // moreComing stays true while loading is unfinished or
                    // tracks are still pending.
                    let moreComing = nextPending != nil || loading
                    controller.play(
                        entries: allEntries,
                        at: min(playIndex, allEntries.count - 1),
                        context: title,
                        contextID: contextID,
                        continuationToken: moreComing ? SpotifyPlaybackPolicy.pendingContinuationSentinel : nil
                    )
                    isInitial = false
                    startingPlayback = false
                } else {
                    let moreComing = nextPending != nil || loading
                    let ok = controller.appendToContext(
                        entries: entries, contextID: contextID, moreComing: moreComing
                    )
                    guard ok else { return }
                }
                startIndex = (release.last ?? startIndex - 1) + 1
            }

            // Match the next batch of pending tracks concurrently.
            if let pending = nextPending {
                // Nothing is playing yet, so do not hold the first song back
                // for the ones after it.
                let batch = isInitial || matchBatch.isEmpty ? [pending] : matchBatch
                await withTaskGroup(of: (Int, SpotifyPlaybackPolicy.MatchOutcome).self) { group in
                    for idx in batch {
                        let track = orderedTracks[idx]
                        group.addTask { [weak self] in
                            guard let self else { return (idx, .failed) }
                            let outcome = await self.matcher.match(
                                title: track.title, artist: track.artist, durationMs: track.durationMs
                            )
                            return (idx, outcome)
                        }
                    }
                    for await (idx, outcome) in group {
                        guard gen == playbackGeneration else { return }
                        guard shouldKeepGoing(gen: gen, isFeedLoop: true, isInitialPlay: isInitial) else { return }
                        let track = orderedTracks[idx]
                        switch outcome {
                        case .matched(let match):
                            matchStates[track.id] = .matched(match)
                            retryCounts[track.id] = 0
                        case .missing:
                            matchStates[track.id] = .missing
                        case .failed:
                            let attempts = (retryCounts[track.id] ?? 0) + 1
                            retryCounts[track.id] = attempts
                            if SpotifyPlaybackPolicy.shouldRetry(attempts: attempts) {
                                let delay = SpotifyPlaybackPolicy.retryDelay(forAttempt: attempts)
                                try? await Task.sleep(for: delay)
                                // Stay pending; the loop retries.
                            } else {
                                // Exhausted immediate retries: retryable, not
                                // missing. Resumed on the next session.
                                matchStates[track.id] = .retryable
                            }
                        }
                    }
                }
                if isInitial, case .retryable = matchStates[orderedTracks[pending].id] {
                    // The rest of the list would fail the same way, slowly.
                    onError?(.unreachable)
                    return
                }
                startIndex = pending
                continue
            }

            // Nothing pending right now.
            if loading {
                // Pages are still arriving; wait briefly and re-check so a
                // play started mid-load picks up newcomers.
                try? await Task.sleep(for: .milliseconds(300))
                growOrderedTracksIfPlaying()
                continue
            }

            // All resolved and loading finished.
            if isInitial {
                onError?(.nothingFound)
            } else {
                // The last songs may all have been skipped. The queue still has
                // to hear that the list is over, or Autoplay waits forever.
                controller.appendToContext(entries: [], contextID: contextID, moreComing: false)
            }
            return
        }
    }

    /// Whether the controller still shows the state captured at tap time —
    /// nothing else has started playback since.
    private func stillOwnsInitialPlay() -> Bool {
        controller.contextWindowGeneration == tapControllerGeneration
            && controller.currentEntryID == tapControllerEntryID
    }

    /// Whether the matching loop should keep running: the generation is still
    /// current, and either the page is open or this playlist is the playing
    /// context. The feed loop (started by an explicit play) also continues
    /// while the initial play has not yet been handed to the controller.
    private func shouldKeepGoing(gen: UUID, isFeedLoop: Bool = false, isInitialPlay: Bool = false) -> Bool {
        guard gen == playbackGeneration else { return false }
        // An explicit play keeps feeding until the controller accepts the
        // initial play or rejects the context.
        if isFeedLoop && isInitialPlay { return true }
        let isPlaying = controller.playbackContextID == contextID
        return SpotifyPlaybackPolicy.shouldContinueMatching(
            pageOpen: pageOpenCount > 0,
            isPlayingContext: isPlaying
        )
    }

    // MARK: Background pre-matching (page open, not playing)

    /// Matches tracks in order while the page is open, so Play is instant and
    /// row states fill in. Also retries `retryable` rows. Does not touch the
    /// queue. Restarts after the feed loop ends for any reason.
    private func startMatchingIfNeeded() {
        guard matchTask == nil, feedTask == nil else { return }
        guard pageOpenCount > 0 || controller.playbackContextID == contextID else { return }
        let gen = playbackGeneration
        let token = UUID()
        matchTaskToken = token
        let task = Task { [weak self] in
            guard let self else { return }
            var index = 0
            while !Task.isCancelled, index < self.tracks.count {
                guard gen == self.playbackGeneration else { return }
                guard self.shouldKeepGoing(gen: gen) else { return }

                let track = self.tracks[index]
                let state = self.matchStates[track.id] ?? .pending
                switch state {
                case .pending, .retryable:
                    let outcome = await self.matcher.match(
                        title: track.title, artist: track.artist, durationMs: track.durationMs
                    )
                    guard gen == self.playbackGeneration else { return }
                    switch outcome {
                    case .matched(let m):
                        self.matchStates[track.id] = .matched(m)
                        self.retryCounts[track.id] = 0
                    case .missing:
                        self.matchStates[track.id] = .missing
                    case .failed:
                        let attempts = (self.retryCounts[track.id] ?? 0) + 1
                        self.retryCounts[track.id] = attempts
                        if SpotifyPlaybackPolicy.shouldRetry(attempts: attempts) {
                            let delay = SpotifyPlaybackPolicy.retryDelay(forAttempt: attempts)
                            try? await Task.sleep(for: delay)
                            continue // retry same index
                        } else {
                            self.matchStates[track.id] = .retryable
                        }
                    }
                case .matched, .missing:
                    break
                }
                index += 1
            }
        }
        matchTask = task
        Task { @MainActor [weak self] in
            await task.value
            guard let self else { return }
            // Only clear if this is still the current task — a cancelled
            // task's cleanup must not nil out a newer matchTask.
            if self.matchTaskToken == token {
                self.matchTask = nil
            }
        }
    }

    private func stopMatchingIfNeeded() {
        let isPlaying = controller.playbackContextID == contextID
        guard !SpotifyPlaybackPolicy.shouldContinueMatching(
            pageOpen: pageOpenCount > 0,
            isPlayingContext: isPlaying
        ) else { return }
        matchTask?.cancel()
        matchTask = nil
    }

    // MARK: Helpers

    private func entry(for track: SpotifyPageTrack) -> SpotifyPlaybackPolicy.QueueEntry? {
        guard case .matched(let match) = matchStates[track.id] else { return nil }
        return SpotifyPlaybackPolicy.QueueEntry(
            id: match.videoId,
            videoId: match.videoId,
            title: match.title,
            artist: match.artist,
            thumbnailUrl: match.thumbnailUrl ?? track.imageUrl,
            durationText: match.durationText ?? track.durationText,
            albumName: track.album
        )
    }
}
