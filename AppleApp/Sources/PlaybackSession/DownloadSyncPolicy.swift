import Foundation

/// The decision logic for `DownloadSync`, kept free of app types so
/// `scripts/check-download-sync.sh` can compile and run it on its own.
///
/// The rules are copied from upstream's `PlaylistSync.kt`: a launch or
/// foreground catches up six hours after the last *successful* check (the
/// twelve-hour period is only the background schedule), a like earns a quick
/// look at the newest page of Liked Music after a short settle, a run only
/// ever adds (a song that left a playlist or was unliked keeps its file), a
/// check that did not read every page to its end is not recorded as
/// successful, and more than `askAbove` new songs for one playlist are never
/// fetched without an approval.
enum DownloadSyncPolicy {

    /// Upstream `CATCH_UP_MILLIS`: how stale the last successful check may be
    /// when the app opens or comes to the foreground.
    static let catchUpInterval: TimeInterval = 6 * 60 * 60

    /// Upstream `PERIOD_HOURS`: the background schedule's period. iOS decides
    /// when — and whether — it actually fires.
    static let backgroundPeriod: TimeInterval = 12 * 60 * 60

    /// Upstream `LIKED_SETTLE_SECONDS`: each like restarts the wait, so a run
    /// of likes is one request rather than one each, and the rating has
    /// reached YouTube by the time the list is read.
    static let likedSettleDelay: TimeInterval = 20

    /// Upstream `PAUSE_MILLIS` between page requests; none of this is in a hurry.
    static let pagePause: TimeInterval = 0.4

    /// How many rows of a listing a run files per batch before waiting for the
    /// queue to drain, so a 5,000-song library does not start 5,000 jobs at once.
    static let batchSize = 25

    /// Upstream `ASK_ABOVE`: never fetch more than this many new songs for one
    /// playlist without an approval — except the first Liked Music fill.
    static let askAbove = 50

    /// Do nothing at all below 1 GB free.
    static let minimumFreeDiskBytes: Int64 = 1_000_000_000

    /// Upstream `YtMusicRepository.LIKED_MUSIC`. The library also answers "LM",
    /// which the browse-form rule below normalizes to this.
    static let likedMusicBrowseId = "VLLM"

    /// The Settings toggles write these keys and the coordinator reads them.
    /// They live here rather than on the @MainActor coordinator so a View's
    /// property-wrapper init — a nonisolated context — can name them.
    static let playlistsSettingKey = "sync_downloaded_playlists"
    static let likedSongsSettingKey = "download_liked_songs"

    /// The last successful check is per account: an account change must not
    /// inherit the previous account's schedule, nor download its list.
    static func lastSuccessKey(accountId: String) -> String {
        "download_sync_last_success.\(accountId)"
    }

    /// Pending approvals are per account too.
    static func pendingApprovalsKey(accountId: String) -> String {
        "download_sync_pending.\(accountId)"
    }

    /// Collections whose large fetch the listener agreed to and that has not
    /// finished. Kept on disk: the app is often suspended long before a few
    /// hundred songs are down, and the rest must not ask again.
    static func approvedKey(accountId: String) -> String {
        "download_sync_approved.\(accountId)"
    }

    /// Whether a launch or foreground earns a check. A missing stamp means
    /// due: a check that never completed is due again at the next opportunity.
    static func isDue(lastSuccess: Date?, now: Date, interval: TimeInterval) -> Bool {
        guard let lastSuccess else { return true }
        return now.timeIntervalSince(lastSuccess) >= interval
    }

    /// Whether a run may start or continue. The Wi-Fi-only rule keeps the
    /// check itself off a metered connection, not just the transfers — reading
    /// every page of every playlist spends data too. Offline mode, Low Power
    /// Mode (upstream requires the battery not low) and a disk under 1 GB free
    /// stop the run before it queues anything.
    static func mayRun(
        playlistsEnabled: Bool,
        likedEnabled: Bool,
        wifiOnly: Bool,
        metered: Bool,
        connected: Bool,
        offlineMode: Bool,
        lowPowerMode: Bool,
        freeDiskBytes: Int64?
    ) -> Bool {
        guard playlistsEnabled || likedEnabled else { return false }
        guard connected, !offlineMode, !lowPowerMode else { return false }
        if wifiOnly && metered { return false }
        guard let freeDiskBytes, freeDiskBytes >= minimumFreeDiskBytes else { return false }
        return true
    }

    /// The id a downloaded collection is browsed under online, or nil when
    /// there is no copy worth comparing.
    ///
    /// Upstream `syncableBrowseId` leans on a playlist flag its records carry
    /// and ours do not, so this narrows the same idea to the id shapes this
    /// app actually files as downloaded collections (DetailView kinds pages by
    /// prefix: `UC` artists, `MPREb`/`OLAK` albums, `VL`/`PL` playlists, plus
    /// Liked Music under `LM`/`VLLM`). Albums, artists, imported lists (`:` in
    /// the id) and anything else are left alone. Per upstream, an id without
    /// the `VL` form gets it for *browsing* only — the record keeps its own id.
    static func browseForm(of recordId: String?) -> String? {
        guard let id = recordId, !id.isEmpty else { return nil }
        if id.contains(":") || id.hasPrefix("MP") { return nil }
        if isLikedMusic(id) { return likedMusicBrowseId }
        if id.hasPrefix("VL") { return id }
        if id.hasPrefix("PL") { return "VL" + id }
        return nil
    }

    /// Whether a collection's stored browse id names the account's Liked Music.
    static func isLikedMusic(_ browseId: String?) -> Bool {
        browseId == "LM" || browseId == likedMusicBrowseId
    }

    /// What a sync check knows about one row of a collection's online copy.
    enum EntryState {
        /// The file is already on the device (at any quality).
        case saved
        /// A queue job exists and will fetch it.
        case queued, running
        /// A queue job failed; a full check retries it once.
        case failed
        /// Nothing on disk, nothing in flight.
        case none
    }

    struct Candidate {
        /// Song identity — the entry key, not the request id: a quality change
        /// must not make a saved song look new.
        let entryKey: String
        let state: EntryState
        /// The id to file or retry under: the existing filing when the song is
        /// already known to the queue under some (possibly old-quality) id,
        /// otherwise the id at the current quality.
        let requestId: String
    }

    enum Action: Equatable {
        /// Already recorded, a duplicate row, deleted by hand, or a failure a
        /// quick look must not retry: leave it.
        case ignore
        /// File it under the collection without fetching (saved or in flight).
        case joinRecord
        /// File it under the collection and queue a download.
        case enqueue
        /// Re-queue a failed job in place — once per full check.
        case retry
    }

    struct Planned: Equatable {
        let entryKey: String
        let requestId: String
        let action: Action
    }

    /// What to do with each row of a listing, in the listing's own order.
    ///
    /// Only ever adds: a row the record already names — under any quality — is
    /// left alone, so a song that left the online copy keeps its file and its
    /// place, and a partial read can never take anything off the device. A song
    /// the listener deleted by hand stays deleted. A failed song is retried
    /// once per full check, as upstream leaves it new for the next check;
    /// a quick look after a like never retries. Duplicate rows collapse onto
    /// their first occurrence.
    static func plan(
        candidates: [Candidate],
        knownEntryKeys: Set<String>,
        removedEntryKeys: Set<String>,
        retryFailed: Bool
    ) -> [Planned] {
        var seen = Set<String>()
        return candidates.map { candidate in
            let action: Action
            if removedEntryKeys.contains(candidate.entryKey) || !seen.insert(candidate.entryKey).inserted {
                action = .ignore
            } else if candidate.state == .failed {
                action = retryFailed ? .retry : .ignore
            } else if knownEntryKeys.contains(candidate.entryKey) {
                action = .ignore
            } else {
                switch candidate.state {
                case .saved, .queued, .running:
                    action = .joinRecord
                case .none:
                    action = .enqueue
                case .failed:
                    action = .ignore // unreachable: handled above
                }
            }
            return Planned(entryKey: candidate.entryKey, requestId: candidate.requestId, action: action)
        }
    }

    /// How many songs a plan would fetch — the number `askAbove` guards.
    static func fetchCount(of planned: [Planned]) -> Int {
        planned.filter { $0.action == .enqueue || $0.action == .retry }.count
    }

    /// The index ranges a run processes per batch, in order.
    static func batchRanges(count: Int, size: Int) -> [Range<Int>] {
        guard count > 0, size > 0 else { return [] }
        return stride(from: 0, to: count, by: size).map { start in
            start..<min(start + size, count)
        }
    }
}
