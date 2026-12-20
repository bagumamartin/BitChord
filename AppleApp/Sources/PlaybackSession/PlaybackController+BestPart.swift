import Foundation
import BitChordShared
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// Best Part: skip to the part of the song people replay most.
//
// The heatmap comes from YouTube's "Most replayed" data via the shared
// module's BestPartBridge. The result is cached per videoId on disk
// (best_parts.json in the caches directory, 30-day TTL) and in memory.
// Fetches are lazy — they fire after playback starts and never block first
// audio — and coalesced by the bridge for concurrent requests.
extension PlaybackController {

    /// The best-part start for the current item, in milliseconds. Nil when
    /// there is no meaningful best part (no heatmap, flat curve, short track)
    /// or when the fetch hasn't completed yet. Cleared on every item change.
    var bestPartMs: Int64? {
        get { _bestPartMs }
        set { _bestPartMs = newValue }
    }

    /// Whether the listener has already used (or passed) the best part for
    /// this videoId in the current session. The pill hides once heard.
    var bestPartHeard: Bool {
        guard let id = current?.videoId else { return false }
        return _bestPartHeardIds.contains(id)
    }

    /// Whether the Best Part pill should be visible right now: a best part
    /// exists, playback is before it, the listener hasn't used it this
    /// session, the feature is enabled, and we're not scrubbing.
    var showsBestPartPill: Bool {
        guard bestPartEnabled else { return false }
        guard let ms = _bestPartMs else { return false }
        guard let id = current?.videoId else { return false }
        guard !_bestPartHeardIds.contains(id) else { return false }
        let bestPartSeconds = Double(ms) / 1000.0
        guard position < bestPartSeconds else { return false }
        return true
    }

    /// Skip to the best part of the current track, through the normal seek
    /// path so Automix, video sync and lyrics all follow.
    func skipToBestPart() {
        guard let ms = _bestPartMs else { return }
        guard let id = current?.videoId else { return }
        let seconds = Double(ms) / 1000.0
        seek(to: seconds)
        _bestPartHeardIds.insert(id)
        _bestPartMs = nil
        Haptics.play(.tap)
    }

    /// Called when the playing item changes. Clears stale best-part state and
    /// kicks off a lazy fetch for the new item.
    func bestPartItemDidChange() {
        _bestPartMs = nil
        bestPartFetchGeneration &+= 1
        bestPartFetchTask?.cancel()
        bestPartFetchTask = nil
        guard bestPartEnabled else { return }
        guard let entry = current, let videoId = entry.videoId else { return }
        guard !_bestPartHeardIds.contains(videoId) else { return }
        scheduleBestPartFetch(for: entry, videoId: videoId)
    }

    /// Called periodically (from the position timer) to hide the pill once
    /// playback passes the best-part start.
    func bestPartPositionDidUpdate() {
        guard let ms = _bestPartMs, let id = current?.videoId else { return }
        let bestPartSeconds = Double(ms) / 1000.0
        if position >= bestPartSeconds {
            _bestPartHeardIds.insert(id)
            _bestPartMs = nil
        }
    }

    // ---- Private state --------------------------------------------------------
    // Stored properties (_bestPartMs, _bestPartHeardIds, bestPartFetchTask,
    // bestPartFetchGeneration) live on the PlaybackController class itself —
    // Swift extensions cannot hold stored properties.

    /// Whether the Best Part feature is enabled (settings toggle, default ON).
    var bestPartEnabled: Bool {
        PlatformSettings.shared.getBoolean(key: "best_part_enabled", default: true)
    }

    func setBestPartEnabled(_ enabled: Bool) {
        PlatformSettings.shared.putBoolean(key: "best_part_enabled", value: enabled)
        if !enabled {
            _bestPartMs = nil
            bestPartFetchGeneration &+= 1
            bestPartFetchTask?.cancel()
            bestPartFetchTask = nil
        } else if let entry = current, let videoId = entry.videoId {
            scheduleBestPartFetch(for: entry, videoId: videoId)
        }
    }

    private func scheduleBestPartFetch(for entry: QueueEntry, videoId: String) {
        bestPartFetchGeneration &+= 1
        let generation = bestPartFetchGeneration
        let itemId = entry.id
        let effectiveDuration = duration > 0 ? duration : entry.durationSeconds
        let durationMs = Int64(effectiveDuration * 1000)

        // Check the disk cache first. A cached nil means "fetched, no best
        // part" — a negative cache entry that must not trigger a refetch.
        if let cached = BestPartDiskCache.shared.getEntry(for: videoId) {
            guard generation == bestPartFetchGeneration, current?.id == itemId else { return }
            _bestPartMs = cached.result?.startMillis
            return
        }

        bestPartFetchTask = Task { [weak self] in
            guard let self else { return }
            // Synced lyric line starts for boundary snapping.
            let lyricStarts: [Int64] = self.lyrics.map { $0.timeMs }

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let adapter = BestPartAdapter { [weak self] json, message in
                    guard let self else { continuation.resume(); return }
                    Task { @MainActor in
                        defer { continuation.resume() }
                        guard generation == self.bestPartFetchGeneration,
                              self.current?.id == itemId else { return }
                        guard let json else {
                            // Null JSON with null message = "no best part".
                            // Cache the negative result so we don't refetch.
                            if message == nil {
                                BestPartDiskCache.shared.put(for: videoId, result: nil)
                            }
                            return
                        }
                        guard let data = json.data(using: .utf8),
                              let result = try? JSONDecoder().decode(BestPartResultDTO.self, from: data) else { return }
                        BestPartDiskCache.shared.put(for: videoId, result: result)
                        self._bestPartMs = result.startMillis
                    }
                }
                BestPartBridge.shared.fetch(
                    videoId: videoId,
                    trackDurationMillis: durationMs,
                    lyricLineStartsMillis: lyricStarts.map { KotlinLong(value: $0) },
                    downbeatMillis: [],
                    callback: adapter
                )
            }
        }
    }
}

/// DTO matching the Kotlin `BestPartResult` serializer output.
struct BestPartResultDTO: Decodable, Encodable {
    let startMillis: Int64
    let peakMillis: Int64
    let peakIntensity: Double
}

/// Callback adapter matching the Kotlin `BestPartBridge.BestPartCallback`.
private final class BestPartAdapter: BestPartBridgeBestPartCallback {
    private let handler: (String?, String?) -> Void
    init(_ handler: @escaping (String?, String?) -> Void) { self.handler = handler }
    func onResult(json: String?, message: String?) { handler(json, message) }
}

// ---- Disk cache ---------------------------------------------------------------

/// Persists best-part results per videoId in the app's caches directory.
/// TTL is 30 days; corrupted files are tolerated and cleaned.
///
/// A stored `nil` result is a negative cache entry — the track was fetched
/// and has no meaningful best part. It must be distinguishable from "not
/// cached at all" so we don't refetch on every play.
private final class BestPartDiskCache: @unchecked Sendable {
    static let shared = BestPartDiskCache()

    private let lock = NSLock()
    private var cache: [String: Entry] = [:]
    private var loaded = false

    struct Entry: Codable {
        let result: BestPartResultDTO?
        let fetchedAt: TimeInterval
    }

    private let ttl: TimeInterval = 30 * 24 * 60 * 60 // 30 days

    private var fileURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return caches.appendingPathComponent("best_parts_v2.json")
    }

    /// Returns the full cache entry (including negative entries where
    /// `result` is nil), or nil when the videoId has never been fetched.
    func getEntry(for videoId: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()
        guard let entry = cache[videoId] else { return nil }
        guard Date().timeIntervalSince1970 - entry.fetchedAt < ttl else {
            cache.removeValue(forKey: videoId)
            return nil
        }
        return entry
    }

    func put(for videoId: String, result: BestPartResultDTO?) {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()
        cache[videoId] = Entry(result: result, fetchedAt: Date().timeIntervalSince1970)
        persist()
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return
        }
        let now = Date().timeIntervalSince1970
        cache = decoded.filter { now - $0.value.fetchedAt < ttl }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
