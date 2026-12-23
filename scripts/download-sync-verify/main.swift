import Foundation
import BitChordShared

// UI-independent collaborators, stubbed the way scripts/downloads-verify does,
// so the production DownloadStore.swift, DownloadSync.swift and
// DownloadSyncPolicy.swift compile here without pulling the app's network and
// account layers in. The behavioural tests drive the REAL DownloadStore and
// DownloadSync against a temporary directory and a fixture backend.

@MainActor final class NetworkQuality {
    static let shared = NetworkQuality()
    var connected = true
    var metered = false
}

@MainActor enum PageSession {
    nonisolated static func generation() -> Int64 { 0 }
}

struct DetailPageModel {
    var title = "Collection"
    var thumbnailUrl: String?
    var songs: [SongPayload] = []
    var continuation: String?

    struct SongPayload {
        let videoId: String
        let title: String
        let artist: String
        let thumbnailUrl: String?

        func asEntry(fallbackArt: String? = nil) -> QueueEntry {
            QueueEntry.youtube(videoId: videoId, title: title, artist: artist,
                               thumbnailUrl: thumbnailUrl ?? fallbackArt)
        }
    }
}

@MainActor final class InnertubeDetail {
    static let shared = InnertubeDetail()
    var pages: [DetailPageModel] = []
    var fails = false

    func browse(browseId: String, params: String? = nil, force: Bool = false) async throws -> DetailPageModel {
        try take()
    }

    func more(token: String) async throws -> DetailPageModel {
        try take()
    }

    private func take() throws -> DetailPageModel {
        if fails || pages.isEmpty { throw CocoaError(.fileReadUnknown) }
        // A single page repeats: a follow-up run re-reads the same listing.
        if pages.count == 1 { return pages[0] }
        return pages.removeFirst()
    }
}

struct BridgeDownloadBackend: DownloadBackend {
    func resolve(_ entry: QueueEntry, quality: String) async throws -> String { throw URLError(.unsupportedURL) }
    func transfer(id: String, url: String, headers: [String: String], progress: @escaping DownloadProgressHandler) async throws -> String {
        throw URLError(.unsupportedURL)
    }
    func cancel(id: String) {}
}

/// Completes transfers instantly so queue-draining tests finish in seconds.
final class FixtureBackend: DownloadBackend, @unchecked Sendable {
    func resolve(_ entry: QueueEntry, quality: String) async throws -> String {
        "{\"url\":\"fixture://audio\",\"provider\":\"fixture\",\"recordingIdentity\":\"\(entry.id)\",\"codec\":\"PCM\",\"kbps\":1411,\"lossless\":true}"
    }
    func transfer(id: String, url: String, headers: [String: String], progress: @escaping DownloadProgressHandler) async throws -> String {
        progress(3, 13)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try Data("audio fixture".utf8).write(to: path)
        progress(13, 13)
        return path.path
    }
    func cancel(id: String) {}
    func verify(path: String, entry: QueueEntry, provider: String) async throws {}
}

@main struct Verify {
    @MainActor static func main() async throws {
        var failures = 0
        var checks = 0

        func check(_ label: String, _ ok: Bool) {
            checks += 1
            if ok { print("  ok   \(label)") } else { failures += 1; print("  FAIL \(label)") }
        }

        func waitUntil(timeout: TimeInterval = 60, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return condition()
        }

        // ---- settings save/restore ----------------------------------------
        let defaults = UserDefaults.standard
        let keys = ["sync_downloaded_playlists", "download_liked_songs", "wifi_only_downloads",
                    "offline_playback", "download_quality"]
        let saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, defaults.object(forKey: $0)) })
        // Per-account sync state (stamps, pending approvals) also lives in the
        // shared defaults; snapshot it so test runs never collide with each
        // other or with the user's real state.
        let syncPrefixes = ["download_sync_last_success.", "download_sync_pending."]
        let savedSync = defaults.dictionaryRepresentation().filter { key, _ in
            syncPrefixes.contains { key.hasPrefix($0) }
        }
        defer {
            for key in keys {
                if let value = saved[key] ?? nil { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            for (key, _) in defaults.dictionaryRepresentation() where syncPrefixes.contains(where: { key.hasPrefix($0) }) {
                if savedSync[key] == nil { defaults.removeObject(forKey: key) }
            }
            for (key, value) in savedSync { defaults.set(value, forKey: key) }
        }
        func setSettings(playlists: Bool = true, liked: Bool = false, quality: String = "LOSSLESS") {
            defaults.set(playlists, forKey: "sync_downloaded_playlists")
            defaults.set(liked, forKey: "download_liked_songs")
            defaults.set(false, forKey: "wifi_only_downloads")
            defaults.set(false, forKey: "offline_playback")
            defaults.set(quality, forKey: "download_quality")
        }

        func makeStore(_ name: String) throws -> (DownloadStore, URL) {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitchord-sync-test-\(name)-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return (DownloadStore(directory: root, startWorker: true, backend: FixtureBackend()), root)
        }

        func song(_ id: String) -> DetailPageModel.SongPayload {
            DetailPageModel.SongPayload(videoId: id, title: "Song \(id)", artist: "Artist", thumbnailUrl: nil)
        }
        func entry(_ id: String) -> QueueEntry {
            QueueEntry.youtube(videoId: id, title: "Song \(id)", artist: "Artist")
        }
        func requestId(_ id: String, quality: String = "LOSSLESS") -> String {
            DownloadStore.digest("yt:\(id)|\(id)|\(quality)")
        }
        func account(_ name: String) -> String { "\(name)-\(UUID().uuidString)" }
        func page(_ ids: [String], continuation: String? = nil) -> DetailPageModel {
            DetailPageModel(title: "Test", thumbnailUrl: nil, songs: ids.map { song($0) }, continuation: continuation)
        }
        /// Bootstraps a downloaded collection the way the listener's
        /// Download All does — the sync only keeps *downloaded* playlists.
        func bootstrap(_ store: DownloadStore, _ ids: [String]) async {
            InnertubeDetail.shared.pages = [page(ids)]
            _ = await store.downloadCollection(browseId: "VLtest")
            _ = await waitUntil { !store.jobs.isEmpty && store.jobs.allSatisfy { $0.status == .done } }
        }

        print("download sync: the decision rules")
        let now = Date()
        let hour = TimeInterval(3600)

        // ---- due check ----------------------------------------------------
        check("a never-completed check is due",
              DownloadSyncPolicy.isDue(lastSuccess: nil, now: now, interval: DownloadSyncPolicy.catchUpInterval))
        check("5 hours after success is not due for a foreground",
              !DownloadSyncPolicy.isDue(lastSuccess: now.addingTimeInterval(-5 * hour), now: now,
                                        interval: DownloadSyncPolicy.catchUpInterval))
        check("6 hours after success is due for a foreground (upstream CATCH_UP)",
              DownloadSyncPolicy.isDue(lastSuccess: now.addingTimeInterval(-6 * hour), now: now,
                                       interval: DownloadSyncPolicy.catchUpInterval))
        check("12 hours is the background period, not the catch-up",
              DownloadSyncPolicy.backgroundPeriod == 12 * hour && DownloadSyncPolicy.catchUpInterval == 6 * hour)
        check("the stamp is per account",
              DownloadSyncPolicy.lastSuccessKey(accountId: "a") != DownloadSyncPolicy.lastSuccessKey(accountId: "b"))

        // ---- run gate -----------------------------------------------------
        let disk = Int64(5_000_000_000)
        func gate(playlists: Bool = true, liked: Bool = false, wifiOnly: Bool = true, metered: Bool = false,
                  connected: Bool = true, offline: Bool = false, lowPower: Bool = false,
                  disk: Int64? = disk) -> Bool {
            DownloadSyncPolicy.mayRun(playlistsEnabled: playlists, likedEnabled: liked, wifiOnly: wifiOnly,
                                      metered: metered, connected: connected, offlineMode: offline,
                                      lowPowerMode: lowPower, freeDiskBytes: disk)
        }
        check("an enabled setting on Wi-Fi with space runs", gate())
        check("both settings off never runs", !gate(playlists: false))
        check("Wi-Fi-only on a metered connection does not run", !gate(metered: true))
        check("Wi-Fi-only off allows a metered connection", gate(wifiOnly: false, metered: true))
        check("offline mode does not run", !gate(offline: true))
        check("Low Power Mode does not run (upstream: battery not low)", !gate(lowPower: true))
        check("a dead connection does not run", !gate(connected: false))
        check("under 1 GB free does not run", !gate(disk: 999_999_999))
        check("an unreadable disk answer does not run", !gate(disk: nil))

        // ---- which collections are syncable, and under what browse form ---
        check("a VL playlist browses as itself", DownloadSyncPolicy.browseForm(of: "VLabc") == "VLabc")
        check("a PL playlist browses under the VL form (upstream)",
              DownloadSyncPolicy.browseForm(of: "PLabc") == "VLPLabc")
        check("LM browses as VLLM", DownloadSyncPolicy.browseForm(of: "LM") == "VLLM")
        check("VLLM browses as VLLM", DownloadSyncPolicy.browseForm(of: "VLLM") == "VLLM")
        check("an album is not syncable", DownloadSyncPolicy.browseForm(of: "MPREb123") == nil)
        check("an artist is not syncable", DownloadSyncPolicy.browseForm(of: "UCabc") == nil)
        check("an imported list is not syncable", DownloadSyncPolicy.browseForm(of: "sp_local:x") == nil)
        check("a missing id is not syncable", DownloadSyncPolicy.browseForm(of: nil) == nil)
        check("Liked Music is recognized under both record ids",
              DownloadSyncPolicy.isLikedMusic("LM") && DownloadSyncPolicy.isLikedMusic("VLLM")
              && !DownloadSyncPolicy.isLikedMusic("VLabc") && !DownloadSyncPolicy.isLikedMusic(nil))

        // ---- what to queue (identity, not request id) ----------------------
        func candidate(_ key: String, _ state: DownloadSyncPolicy.EntryState, _ requestId: String = "r") -> DownloadSyncPolicy.Candidate {
            DownloadSyncPolicy.Candidate(entryKey: key, state: state, requestId: requestId)
        }
        let planned = DownloadSyncPolicy.plan(candidates: [
            candidate("known", .none),
            candidate("saved", .saved),
            candidate("queued", .queued),
            candidate("running", .running),
            candidate("failed", .failed),
            candidate("fresh", .none),
            candidate("fresh", .none), // a duplicate row collapses onto the first
            candidate("deleted", .none),
        ], knownEntryKeys: ["known"], removedEntryKeys: ["deleted"], retryFailed: true)
        check("a recorded row is left alone", planned[0].action == .ignore)
        check("a saved row joins the record without a fetch", planned[1].action == .joinRecord)
        check("a queued row joins the record without a second job", planned[2].action == .joinRecord)
        check("a running row joins the record", planned[3].action == .joinRecord)
        check("a failed row is retried on a full check", planned[4].action == .retry)
        check("a fresh row is enqueued", planned[5].action == .enqueue)
        check("a duplicate row is ignored", planned[6].action == .ignore)
        check("a row deleted by hand is never fetched back", planned[7].action == .ignore)
        let quickLook = DownloadSyncPolicy.plan(candidates: [candidate("failed", .failed)], knownEntryKeys: ["failed"],
                                                removedEntryKeys: [], retryFailed: false)
        check("a quick look after a like never retries a failure", quickLook[0].action == .ignore)
        check("the plan keeps the listing's order",
              planned.map { $0.entryKey } == ["known", "saved", "queued", "running", "failed", "fresh", "fresh", "deleted"])
        check("fetchCount counts enqueues and retries",
              DownloadSyncPolicy.fetchCount(of: planned) == 2)

        // ---- batching -----------------------------------------------------
        check("53 rows batch as 25 + 25 + 3",
              DownloadSyncPolicy.batchRanges(count: 53, size: 25).map { $0.count } == [25, 25, 3])
        check("an empty listing has no batches", DownloadSyncPolicy.batchRanges(count: 0, size: 25).isEmpty)

        // ================= behavioural: real DownloadStore + DownloadSync ====
        print("download sync: behaviour through the real store and coordinator")
        // SYNC_TEST_FILTER runs a single behavioural group (mutation testing).
        let filter = ProcessInfo.processInfo.environment["SYNC_TEST_FILTER"]
        func enabled(_ name: String) -> Bool { filter == nil || filter == name }

        if enabled("delete") {
            // ---- 1. deleted by hand stays deleted ---------------------------
            setSettings()
            let (store, root) = try makeStore("delete")
            defer { try? FileManager.default.removeItem(at: root) }
            let sync = DownloadSync(store: store, accountId: account("t-delete"))
            await bootstrap(store, ["aaaaaaaaaaa"])
            check("setup: the collection record exists",
                  store.ownerRecord(for: "VLtest")?.requests == [requestId("aaaaaaaaaaa")])
            _ = await waitUntil { store.items.contains { $0.title == "Song aaaaaaaaaaa" } }
            if let path = store.items.first(where: { $0.title == "Song aaaaaaaaaaa" })?.path { store.delete(path) }
            check("delete marks the song as removed by hand",
                  store.ownerRecord(for: "VLtest")?.removedEntryKeys?.contains("yt:aaaaaaaaaaa|aaaaaaaaaaa") == true)
            InnertubeDetail.shared.pages = [page(["aaaaaaaaaaa", "bbbbbbbbbbb"])]
            await sync.requestRun(mode: .full, immediate: true)
            check("a deleted song is not fetched back by the sync",
                  store.jobs.allSatisfy { $0.entry.videoId != "aaaaaaaaaaa" })
            check("the new song still downloads",
                  await waitUntil { store.jobs.contains { $0.entry.videoId == "bbbbbbbbbbb" && $0.status == .done } })
            _ = store.download(entry("aaaaaaaaaaa"))
            check("a hand download clears the mark",
                  store.ownerRecord(for: "VLtest")?.removedEntryKeys?.contains("yt:aaaaaaaaaaa|aaaaaaaaaaa") != true)
        }

        if enabled("quality") {
            // ---- 2. quality change must not double-file ----------------------
            setSettings()
            let (store, root) = try makeStore("quality")
            defer { try? FileManager.default.removeItem(at: root) }
            let sync = DownloadSync(store: store, accountId: account("t-quality"))
            await bootstrap(store, ["aaaaaaaaaaa"])
            let losslessId = requestId("aaaaaaaaaaa", quality: "LOSSLESS")
            check("setup: filed under the lossless id",
                  store.ownerRecord(for: "VLtest")?.requests == [losslessId])
            setSettings(quality: "HIGH")
            InnertubeDetail.shared.pages = [page(["aaaaaaaaaaa", "bbbbbbbbbbb"])]
            await sync.requestRun(mode: .full, immediate: true)
            _ = await waitUntil { store.jobs.contains { $0.entry.videoId == "bbbbbbbbbbb" && $0.status == .done } }
            let requests = store.ownerRecord(for: "VLtest")?.requests ?? []
            check("a quality change does not file the saved song twice",
                  requests.count == 2 && requests.contains(losslessId)
                  && !requests.contains(requestId("aaaaaaaaaaa", quality: "HIGH")))
            let snapshot = store.syncSnapshot(browseId: "VLtest", entries: [entry("aaaaaaaaaaa")])
            check("the snapshot still sees the old-quality filing as saved",
                  snapshot.candidates.first?.state == .saved
                  && snapshot.candidates.first?.requestId == losslessId)
        }

        if enabled("vanish") {
            // ---- 3. a collection removed mid-run stays gone ------------------
            setSettings()
            let (store, root) = try makeStore("vanish")
            defer { try? FileManager.default.removeItem(at: root) }
            let sync = DownloadSync(store: store, accountId: account("t-vanish"))
            await bootstrap(store, ["seed0000001"])
            let newIDs = (0..<30).map { String(format: "v%011d", $0) }
            InnertubeDetail.shared.pages = [page(["seed0000001"] + newIDs)]
            let run = Task { await sync.requestRun(mode: .full, immediate: true) }
            let applied = await waitUntil(timeout: 30) {
                (store.ownerRecord(for: "VLtest")?.requests.count ?? 0) >= 26
            }
            check("setup: the first batch was applied", applied)
            if let owner = store.ownerRecord(for: "VLtest") { store.removeOwner(owner.id) }
            await run.value
            check("a collection removed mid-run is not recreated by the next batch",
                  store.ownerRecord(for: "VLtest") == nil)
        }

        if enabled("ask") {
            // ---- 4. ask-above: 51 new songs wait for an answer ---------------
            setSettings()
            do {
                let (store, root) = try makeStore("ask")
                defer { try? FileManager.default.removeItem(at: root) }
                let sync = DownloadSync(store: store, accountId: account("t-ask"))
                await bootstrap(store, ["seed0000001"])
                let ids = (0..<51).map { String(format: "a%011d", $0) }
                InnertubeDetail.shared.pages = [page(["seed0000001"] + ids)]
                await sync.requestRun(mode: .full, immediate: true)
                check("51 new songs queue nothing without an approval",
                      store.jobs.allSatisfy { $0.entry.videoId == "seed0000001" })
                check("a pending approval is recorded",
                      sync.pendingApprovals.contains { $0.browseId == "VLtest" && $0.newCount == 51 && !$0.isHeld })
                sync.approve(recordId: "VLtest")
                let approved = await waitUntil(timeout: 180) {
                    store.ownerRecord(for: "VLtest")?.requests.count == 52
                }
                check("Download fetches all 51", approved)
                check("the approval is cleared after Download",
                      !sync.pendingApprovals.contains { $0.browseId == "VLtest" })
            }
            do {
                let (store, root) = try makeStore("dismiss")
                defer { try? FileManager.default.removeItem(at: root) }
                let sync = DownloadSync(store: store, accountId: account("t-dismiss"))
                await bootstrap(store, ["seed0000001"])
                let ids = (0..<51).map { String(format: "d%011d", $0) }
                InnertubeDetail.shared.pages = [page(["seed0000001"] + ids)]
                await sync.requestRun(mode: .full, immediate: true)
                sync.dismiss(recordId: "VLtest")
                check("Not Now holds the approval",
                      sync.pendingApprovals.first { $0.browseId == "VLtest" }?.isHeld == true)
                await sync.requestRun(mode: .full, immediate: true)
                check("a held approval still queues nothing",
                      store.jobs.allSatisfy { $0.entry.videoId == "seed0000001" })
                InnertubeDetail.shared.pages = [page(["seed0000001"] + ids + ["d0000000051"])]
                await sync.requestRun(mode: .full, immediate: true)
                check("the approval resurfaces when the number of new songs grows",
                      sync.pendingApprovals.contains { $0.browseId == "VLtest" && $0.newCount == 52 && !$0.isHeld })
            }
        }

        if enabled("resume") {
            // ---- 4b. an approved fetch survives being cut off ----------------
            setSettings()
            do {
                let (store, root) = try makeStore("resume")
                defer { try? FileManager.default.removeItem(at: root) }
                let id = account("t-resume")
                let sync = DownloadSync(store: store, accountId: id)
                await bootstrap(store, ["seed0000001"])
                InnertubeDetail.shared.pages = [page(["seed0000001"] + (0..<120).map { String(format: "r%011d", $0) })]
                await sync.requestRun(mode: .full, immediate: true)
                sync.approve(recordId: "VLtest")
                _ = await waitUntil(timeout: 30) { (store.ownerRecord(for: "VLtest")?.requests.count ?? 0) >= 26 }
                sync.handleBackground()
                _ = await waitUntil(timeout: 30) { !sync.running }
                let sofar = store.ownerRecord(for: "VLtest")?.requests.count ?? 0
                check("setup: the fetch was cut off with more than fifty to go", sofar < 71)
                // The next launch: a new coordinator over the same settings.
                let relaunched = DownloadSync(store: store, accountId: id)
                await relaunched.requestRun(mode: .full, immediate: false)
                check("the next launch finishes it without asking again",
                      store.ownerRecord(for: "VLtest")?.requests.count == 121 && relaunched.pendingApprovals.isEmpty)
                InnertubeDetail.shared.pages = [page(["seed0000001"] + (0..<180).map { String(format: "r%011d", $0) })]
                await relaunched.requestRun(mode: .full, immediate: true)
                check("a finished approval does not cover the next large update",
                      relaunched.pendingApprovals.contains { $0.browseId == "VLtest" && $0.newCount == 60 })
            }
            do {
                let (store, root) = try makeStore("liked-resume")
                defer { try? FileManager.default.removeItem(at: root) }
                setSettings(playlists: false, liked: true)
                let id = account("t-liked-resume")
                let sync = DownloadSync(store: store, accountId: id)
                InnertubeDetail.shared.pages = [page((0..<120).map { String(format: "l%011d", $0) })]
                sync.settingsChanged(turnedOn: true)
                _ = await waitUntil(timeout: 30) { (store.ownerRecord(for: "VLLM")?.requests.count ?? 0) >= 25 }
                sync.handleBackground()
                _ = await waitUntil(timeout: 30) { !sync.running }
                let relaunched = DownloadSync(store: store, accountId: id)
                await relaunched.requestRun(mode: .full, immediate: false)
                check("a first Liked Music fill that was cut off carries on without asking",
                      store.ownerRecord(for: "VLLM")?.requests.count == 120 && relaunched.pendingApprovals.isEmpty)
            }
        }

        if enabled("order") {
            // ---- 5. order follows the online listing --------------------------
            setSettings()
            let (store, root) = try makeStore("order")
            defer { try? FileManager.default.removeItem(at: root) }
            let sync = DownloadSync(store: store, accountId: account("t-order"))
            await bootstrap(store, ["aaaaaaaaaaa", "ccccccccccc"])
            _ = store.download(entry("bbbbbbbbbbb")) // the new like, saved by hand first
            _ = await waitUntil { store.jobs.contains { $0.entry.videoId == "bbbbbbbbbbb" && $0.status == .done } }
            InnertubeDetail.shared.pages = [page(["bbbbbbbbbbb", "aaaaaaaaaaa"])] // the like lands at the top
            await sync.requestRun(mode: .full, immediate: true)
            let requests = store.ownerRecord(for: "VLtest")?.requests ?? []
            check("the record takes the online listing's order, new like first, gone songs last",
                  requests == [requestId("bbbbbbbbbbb"), requestId("aaaaaaaaaaa"), requestId("ccccccccccc")])
        }

        if enabled("retry") {
            // ---- 6. a failed song is retried once per full check --------------
            setSettings()
            let (store, root) = try makeStore("retry")
            defer { try? FileManager.default.removeItem(at: root) }
            let sync = DownloadSync(store: store, accountId: account("t-retry"))
            await bootstrap(store, ["aaaaaaaaaaa"])
            store.jobs[0].status = .failed
            store.jobs[0].attempts = 3
            InnertubeDetail.shared.pages = [page(["aaaaaaaaaaa"])]
            await sync.requestRun(mode: .full, immediate: true)
            check("a failed song is retried by the next full check",
                  await waitUntil { store.jobs.first { $0.status == .done } != nil })
        }

        if enabled("trigger") {
            // ---- 7. background then quick foreground must not drop the trigger -
            setSettings()
            let (store, root) = try makeStore("trigger")
            defer { try? FileManager.default.removeItem(at: root) }
            let accountID = account("t-trigger")
            let sync = DownloadSync(store: store, accountId: accountID)
            await bootstrap(store, ["seed0000001"])
            InnertubeDetail.shared.pages = [page(["seed0000001"] + (0..<30).map { String(format: "t%011d", $0) })]
            sync.handleForeground()
            let started = await waitUntil(timeout: 15) { sync.running }
            check("setup: the run started", started)
            sync.handleBackground()
            sync.handleForeground() // quick foreground while the cancelled run unwinds
            let stamp = DownloadSyncPolicy.lastSuccessKey(accountId: accountID)
            let stamped = await waitUntil(timeout: 180) {
                PlatformSettings.shared.getLong(key: stamp, default: 0) > 0
            }
            check("a foreground during the cancelled run still earns a check", stamped)
        }

        print("\n\(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }
}
