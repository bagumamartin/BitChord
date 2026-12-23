import Foundation
import BitChordShared

/// Matches Spotify tracks to their YouTube Music counterparts for playback.
///
/// Spotify rows carry no YouTube id, so a playlist page cannot be played until
/// each row has been searched on YouTube Music and scored — the same matcher
/// the import sheet uses (`SpotifyImportBridge.match`).
///
/// Three things here keep the search cheap and correct:
///
/// - **In-flight dedup.** Concurrent requests for the same track (the session's
///   feeder and a row tap can want the same song at once) share one search.
/// - **Error vs missing.** A network failure is `failed` and stays retryable;
///   only a real "no counterpart" is `missing`.
/// - **Coalesced cache writes.** Matches accumulate in memory and hit disk at
///   most every couple of seconds, off the main thread, not on every result.
///
/// AMBIGUOUS is treated as a match, not a miss: upstream's
/// `SpotifyImporter.matchTrack` falls back to `candidates.firstOrNull()` when
/// the scorer will not commit ("...?: candidates.firstOrNull()"), and
/// `MainViewModel.openSpotifyPage` plays whatever `matchTrack` returns. The
/// bridge already picks the best candidate for AMBIGUOUS, so playback uses it.
@MainActor
final class SpotifyPlaybackMatcher: SpotifyPlaybackPolicy.Matching {
    static let shared = SpotifyPlaybackMatcher()

    typealias Match = SpotifyPlaybackPolicy.MatchResult
    typealias Outcome = SpotifyPlaybackPolicy.MatchOutcome

    private let cacheURL: URL
    private var cache: [String: Match] = [:]
    /// Searches currently running, keyed by cache key, so two callers wanting
    /// the same track await one search rather than firing two.
    private var inFlight: [String: Task<Outcome, Never>] = [:]
    /// Set when the cache has changed since the last write; a timer task
    /// flushes it at most every couple of seconds.
    private var cacheDirty = false
    private var flushTask: Task<Void, Never>?

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitChord", isDirectory: true)
        cacheURL = support.appendingPathComponent("spotify-match-cache.json")
        loadCache()
    }

    // MARK: - Cache

    func cachedMatch(title: String, artist: String, durationMs: Int64) -> Match? {
        cache[SpotifyPlaybackPolicy.cacheKey(title: title, artist: artist, durationMs: durationMs)]
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode([String: Match].self, from: data) else { return }
        cache = decoded
    }

    private func store(_ match: Match, forKey key: String) {
        cache[key] = match
        cacheDirty = true
        scheduleFlush()
    }

    /// Writes at most every two seconds, on a background thread. A burst of
    /// matches — a hundred-track playlist resolving at once — costs one write
    /// rather than a hundred.
    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            await MainActor.run {
                self.flushTask = nil
                guard self.cacheDirty else { return }
                self.cacheDirty = false
                let snapshot = self.cache
                let url = self.cacheURL
                Task.detached(priority: .utility) {
                    guard let data = try? JSONEncoder().encode(snapshot) else { return }
                    try? data.write(to: url, options: .atomic)
                }
            }
        }
    }

    // MARK: - Matching

    /// Matches one track, deduplicating concurrent requests for the same
    /// track. Returns the cached result when there is one; otherwise shares
    /// the in-flight search or starts one.
    func match(title: String, artist: String, durationMs: Int64) async -> Outcome {
        let key = SpotifyPlaybackPolicy.cacheKey(title: title, artist: artist, durationMs: durationMs)
        if let cached = cache[key] { return .matched(cached) }
        if let existing = inFlight[key] {
            return await existing.value
        }
        let task = Task { () -> Outcome in
            let outcome = await self.fetchMatch(title: title, artist: artist, durationMs: durationMs)
            if case .matched(let m) = outcome {
                await MainActor.run { self.store(m, forKey: key) }
            }
            await MainActor.run { self.inFlight[key] = nil }
            return outcome
        }
        inFlight[key] = task
        return await task.value
    }

    // MARK: - Private

    private func fetchMatch(title: String, artist: String, durationMs: Int64) async -> Outcome {
        await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
            SpotifyImportBridge.shared.match(
                title: title, artists: artist, durationMs: durationMs, language: nil,
                callback: SpotifyMatchCallback { json, message in
                    // A transport-level failure (no JSON, or an error message
                    // from the bridge) is `failed`, not `missing`: the search
                    // may succeed on retry. Only a well-formed answer that says
                    // the track has no counterpart is `missing`.
                    guard let json, !json.isEmpty else {
                        cont.resume(returning: .failed)
                        return
                    }
                    guard let data = json.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let status = obj["status"] as? String else {
                        cont.resume(returning: .failed)
                        return
                    }
                    switch status {
                    case "MATCHED", "AMBIGUOUS":
                        // AMBIGUOUS still carries the best candidate; upstream
                        // plays it (SpotifyImporter.matchTrack falls back to
                        // candidates.firstOrNull()). Only a missing videoId is
                        // a transport failure.
                        guard let videoId = obj["videoId"] as? String else {
                            cont.resume(returning: .failed)
                            return
                        }
                        let match = Match(
                            videoId: videoId,
                            title: (obj["title"] as? String) ?? title,
                            artist: (obj["artist"] as? String) ?? artist,
                            durationText: obj["durationText"] as? String,
                            thumbnailUrl: obj["thumbnailUrl"] as? String
                        )
                        cont.resume(returning: .matched(match))
                    case "MISSING":
                        cont.resume(returning: .missing)
                    default:
                        cont.resume(returning: .failed)
                    }
                }
            )
        }
    }
}

/// The Kotlin bridge calls back off the main thread.
private final class SpotifyMatchCallback: SpotifyImportBridgeResultCallback {
    let handler: (String?, String?) -> Void

    init(_ handler: @escaping (String?, String?) -> Void) {
        self.handler = handler
    }

    func onResult(json: String?, message: String?) {
        handler(json, message)
    }
}

// MARK: - Track loader (real implementation over the Kotlin bridge)

/// Loads a Spotify playlist's tracks and cover through `SpotifyLibraryBridge`.
/// Conformances to the session's `TrackLoading` protocol so the check script
/// can substitute a fake.
@MainActor
final class SpotifyLibraryTrackLoader: SpotifyPlaybackPolicy.TrackLoading {
    static let shared = SpotifyLibraryTrackLoader()

    private init() {}

    func loadCover(playlistId: String) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            SpotifyLibraryBridge.shared.cover(playlistId: playlistId, callback: SpotifyLoaderCallback { json, _ in
                guard let json, let data = json.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let url = obj["imageUrl"] as? String else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: url)
            })
        }
    }

    func loadTracks(playlistId: String, onPage: @escaping @Sendable (String) -> Void) async -> Result<String, SpotifyPlaybackPolicy.LoadError> {
        await withCheckedContinuation { (cont: CheckedContinuation<Result<String, SpotifyPlaybackPolicy.LoadError>, Never>) in
            SpotifyLibraryBridge.shared.tracks(
                playlistId: playlistId,
                onPage: onPage,
                callback: SpotifyLoaderCallback { json, message in
                    if let json {
                        cont.resume(returning: .success(json))
                    } else {
                        cont.resume(returning: .failure(.message(message ?? "Unknown error")))
                    }
                }
            )
        }
    }
}

private final class SpotifyLoaderCallback: SpotifyLibraryBridgeResultCallback {
    let handler: (String?, String?) -> Void

    init(_ handler: @escaping (String?, String?) -> Void) {
        self.handler = handler
    }

    func onResult(json: String?, message: String?) {
        handler(json, message)
    }
}
