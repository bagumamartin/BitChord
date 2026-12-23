import Foundation

/// Cross-device Replay merging through the backup folder.
///
/// Upstream `ReplaySync` keeps every device's listening in its own Google Drive
/// partition — `replay-<deviceId>-<month>` — and downloads everybody else's
/// into `PeerListening`, which the Replay adds in when it is read. Nothing is
/// ever folded into anyone else's partition, so every play is in exactly one
/// place and a sync can run any number of times in any order without changing
/// the totals.
///
/// This port keeps the same semantics with a folder instead of a Drive
/// account. Each device writes exactly one file — `bitchord-replay-<deviceId>.json` —
/// holding its own device record, listening, and imported baselines (never
/// prefs). The Replay reads every `bitchord-replay-*.json` in the picked
/// folder through a thread-safe in-memory cache backed by a disk copy, so
/// `summary()` never touches the folder and Replay works offline.
///
/// A restore leaves one device holding a copy of another's plays. What was
/// copied, and from whom, travels in the `imported` map, and
/// `ReplayMergeCore` uses it to count each play once.
///
/// Everything here is safe to call from any thread.
enum ReplayMerge {

    /// The filename prefix every device's Replay stats file carries.
    static let filePrefix = "bitchord-replay-"

    /// UserDefaults key for the merge toggle.
    static let mergeEnabledKey = "backup.replayMergeEnabled"

    /// UserDefaults key for the folder bookmark.
    static let folderBookmarkKey = "backup.folderBookmark"

    /// UserDefaults key for this device's id.
    static let deviceIdKey = "backup.deviceId"

    /// Notification posted when the merged peer data changes, so an open
    /// Replay or settings page can refresh.
    static let didChangeNotification = Notification.Name("app.bitchord.replayMergeDidChange")

    // MARK: - Toggle

    /// Whether Replay merges other devices' listening from the backup folder.
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: mergeEnabledKey)
    }

    // MARK: - Imported baselines (this device's own)

    private static let baselinesLock = NSLock()

    /// Beside the rollback snapshot, not in UserDefaults: a baseline is a full
    /// copy of the restored months and can run to megabytes.
    private static var baselinesURL: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("BitChord/Backup/imported-baselines.json")
    }

    /// What this device's store was restored from: source device id → the
    /// months imported, plus the source's own imports nested inside.
    static var importedBaselines: [String: ImportedEntry] {
        baselinesLock.lock()
        defer { baselinesLock.unlock() }
        guard let data = try? Data(contentsOf: baselinesURL),
              let decoded = try? JSONDecoder().decode([String: ImportedEntry].self, from: data)
        else { return [:] }
        return decoded
    }

    /// Records a restore. The restore replaced the whole local store, so what
    /// it brought in replaces every earlier baseline rather than joining them:
    /// the plays those described are no longer here.
    ///
    /// Restoring this device's own snapshot puts back whatever that snapshot
    /// had itself imported. A backup that names no device leaves nothing to
    /// compare against.
    static func recordRestore(
        sourceDeviceId: String?,
        ownDeviceId: String,
        months: [ListeningStore.StoredBucket],
        sourceImported: [String: ImportedEntry]
    ) {
        guard let source = sourceDeviceId, !source.isEmpty else { return replaceAllBaselines([:]) }
        replaceAllBaselines(source == ownDeviceId
            ? sourceImported
            : [source: ImportedEntry(months: months, imported: sourceImported)])
    }

    static func replaceAllBaselines(_ baselines: [String: ImportedEntry]) {
        baselinesLock.lock()
        defer { baselinesLock.unlock() }
        let url = baselinesURL
        if baselines.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(baselines) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: - Write

    /// Writes this device's Replay stats file into the backup folder.
    ///
    /// The file contains only the device record, listening months, and
    /// imported baselines — never prefs. Prefs belong in the full snapshot
    /// (`bitchord-auto-*` / manual export); the stats file is the merge source
    /// and carries no settings.
    ///
    /// The write uses `Data.write(options: .atomic)` at the coordinated URL:
    /// the system writes to a temporary file and renames, so there is no
    /// window where the destination is missing and no visible `.tmp` file for
    /// cloud providers to sync. Only this device's own filename is ever
    /// written.
    ///
    /// - Returns: `nil` on success, or an error message on failure. The caller
    ///   (the auto-backup engine) surfaces the message in the settings page.
    @discardableResult
    static func writeOwnStats(
        into folder: URL,
        deviceId: String,
        deviceName: String,
        months: [ListeningStore.StoredBucket],
        imported: [String: ImportedEntry]
    ) -> String? {
        let filename = "\(filePrefix)\(deviceId).json"
        let destination = folder.appendingPathComponent(filename)

        let device: [String: Any] = [
            "deviceId": deviceId,
            "name": deviceName,
            "updatedAt": Date().timeIntervalSince1970 * 1000,
            "versionName": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            "months": months.map { $0.month }.sorted(),
        ]
        var obj: [String: Any] = [
            "app": BackupSnapshotCodec.appTag,
            "version": BackupSnapshotCodec.schemaVersion,
            "kind": "replay-stats",
            "device": device,
            "exportedAt": BackupSnapshotCodec.iso8601.string(from: Date()),
            "listening": (try? JSONSerialization.jsonObject(
                with: (try? JSONEncoder().encode(StatsEnvelope(months: months))) ?? Data()
            )) ?? [String: Any](),
        ]
        if !imported.isEmpty,
           let importedData = try? JSONEncoder().encode(imported),
           let importedObj = try? JSONSerialization.jsonObject(with: importedData) {
            obj["imported"] = importedObj
        }

        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return String(localized: "The Replay stats could not be encoded.")
        }

        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var writeError: Error?
        coordinator.coordinate(
            writingItemAt: destination,
            options: .forMerging,
            error: &coordinatorError
        ) { coordinatedURL in
            do {
                // Data.write(.atomic) writes to a system-managed temporary
                // file and renames — no visible .tmp, no missing-destination
                // window.
                try data.write(to: coordinatedURL, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let writeError { return writeError.localizedDescription }
        if let coordinatorError { return coordinatorError.localizedDescription }
        return nil
    }

    /// The listening envelope inside a stats file.
    private struct StatsEnvelope: Codable {
        var version: Int = 2
        var months: [ListeningStore.StoredBucket]
    }

    // MARK: - Cache

    /// The thread-safe in-memory cache of merged peer data, backed by a disk
    /// copy. `summary()` reads from here — never from the backup folder.
    static let cache = ReplayMergeCache()

    // MARK: - Folder resolution

    /// Resolves the remembered folder bookmark, recreating it when stale.
    ///
    /// A stale bookmark (`isDataStale`) means the system wants it refreshed —
    /// the folder moved or the provider re-synced. If the URL still resolves,
    /// we start access, save a fresh bookmark, and carry on rather than
    /// treating the folder as missing.
    ///
    /// Nonisolated so the cache refresh (background) and `summary()` (any
    /// thread) can both call it.
    static func rememberedFolder() -> URL? {
        guard let bookmark = UserDefaults.standard.data(forKey: folderBookmarkKey) else { return nil }
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark, options: options,
            relativeTo: nil, bookmarkDataIsStale: &isStale
        ) else { return nil }

        if isStale {
            // The bookmark is stale but the URL resolved. Re-create it so the
            // next resolution is clean, then carry on with this URL.
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            #if os(macOS)
            let createOptions: URL.BookmarkCreationOptions = [.withSecurityScope]
            #else
            let createOptions: URL.BookmarkCreationOptions = []
            #endif
            if let fresh = try? url.bookmarkData(
                options: createOptions, includingResourceValuesForKeys: nil, relativeTo: nil
            ) {
                UserDefaults.standard.set(fresh, forKey: folderBookmarkKey)
            }
        }
        return url
    }

    // MARK: - iCloud placeholder download

    /// Asks the system to download an iCloud placeholder file so a later
    /// refresh can read it. Returns immediately — the download happens in the
    /// background and the file will be picked up on the next cache refresh.
    ///
    /// Without this, a peer whose stats file has not been downloaded yet is
    /// skipped forever: the cache refresh sees a placeholder, skips it, and
    /// never asks the system to fetch it.
    static func requestDownload(of url: URL) {
        guard let values = try? url.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
        ]),
           values.isUbiquitousItem == true,
           values.ubiquitousItemDownloadingStatus != .current
        else { return }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
    }

    // MARK: - Coordinated read

    /// Reads a file through `NSFileCoordinator`, triggering the download of
    /// an iCloud placeholder before the bytes are returned.
    static func coordinatedRead(of url: URL) throws -> Data {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var result: Data?
        var readError: Error?
        coordinator.coordinate(
            readingItemAt: url,
            options: .withoutChanges,
            error: &coordinatorError
        ) { coordinatedURL in
            do {
                result = try Data(contentsOf: coordinatedURL)
            } catch {
                readError = error
            }
        }
        if let readError { throw readError }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw BackupError.unreadable }
        return result
    }
}

// MARK: - The cache

/// What the other devices add to Replay, in memory and on disk.
///
/// `ListeningStore.summary()` calls `peerMonths()` on whatever thread it is
/// on, sometimes the main one, so reads only ever touch memory. The backup
/// folder is read by `refresh()`, which callers run off the main thread.
///
/// The disk copy keeps combined totals available while the folder is not:
/// offline, unplugged, or its provider signed out.
final class ReplayMergeCache: @unchecked Sendable {

    private struct Peer: Codable {
        var name: String
        var months: [ListeningStore.StoredBucket]
        var imported: [String: ImportedEntry]
    }

    private struct DiskCache: Codable {
        var peers: [String: Peer]
        var contribution: [ListeningStore.StoredBucket]
    }

    /// Guards the fields below.
    private let lock = NSLock()
    /// Held across a whole refresh, so two that overlap cannot finish out of order.
    private let refreshLock = NSLock()
    private var peers: [String: Peer] = [:]
    private var contribution: [ListeningStore.StoredBucket] = []
    private var refreshedAt: Date?

    private var diskCacheURL: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("BitChord/replay-peer-cache.json", isDirectory: false)
    }

    init() {
        guard let data = try? Data(contentsOf: diskCacheURL),
              let cache = try? JSONDecoder().decode(DiskCache.self, from: data) else { return }
        peers = cache.peers
        contribution = cache.contribution
    }

    /// What to add to the local months. Memory only.
    func peerMonths() -> [ListeningStore.StoredBucket] {
        lock.withLock { contribution }
    }

    /// The other devices found, by name. Memory only.
    func peerDevices() -> [(deviceId: String, deviceName: String)] {
        lock.withLock {
            peers.map { (deviceId: $0.key, deviceName: $0.value.name) }
                .sorted { ($0.deviceName, $0.deviceId) < ($1.deviceName, $1.deviceId) }
        }
    }

    /// Re-reads the folder unless that was done within the last few minutes.
    /// Called on launch and whenever the app becomes active.
    func refreshIfStale(maxAge: TimeInterval = 300) {
        guard ReplayMerge.isEnabled else { return }
        if let last = lock.withLock({ refreshedAt }), Date().timeIntervalSince(last) < maxAge { return }
        Task.detached(priority: .utility) { ReplayMerge.cache.refresh() }
    }

    /// Re-reads every other device's stats file and works out what they add.
    /// Blocking file I/O: never call this on the main thread.
    func refresh() {
        refreshLock.lock()
        defer { refreshLock.unlock() }

        // Merging off, or no folder chosen: back to this device's own figures.
        guard ReplayMerge.isEnabled, UserDefaults.standard.data(forKey: ReplayMerge.folderBookmarkKey) != nil else {
            publish(peers: [:], contribution: [])
            return
        }
        // Nil when the folder cannot be reached just now, such as an unplugged drive.
        let folder = ReplayMerge.rememberedFolder()
        let access = folder?.startAccessingSecurityScopedResource() ?? false
        defer { if access { folder?.stopAccessingSecurityScopedResource() } }

        let known = lock.withLock { peers }
        var found: [String: Peer] = [:]
        if let folder, let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey], options: [.skipsHiddenFiles]
        ) {
            let myId = UserDefaults.standard.string(forKey: ReplayMerge.deviceIdKey) ?? ""
            for url in urls {
                let name = url.lastPathComponent
                guard name.hasPrefix(ReplayMerge.filePrefix), name.hasSuffix(".json") else { continue }
                let id = String(name.dropFirst(ReplayMerge.filePrefix.count).dropLast(".json".count))
                guard !id.isEmpty, id != myId else { continue }
                // A file iCloud is still fetching, or one that will not read
                // right now, keeps its last known figures: totals must not dip
                // each time another device saves.
                if let peer = read(url) ?? known[id] { found[id] = peer }
            }
        } else {
            // Folder unreachable: what is already known still stands.
            found = known
        }

        let local = MergeDeviceInput(
            deviceId: UserDefaults.standard.string(forKey: ReplayMerge.deviceIdKey) ?? "",
            months: ListeningStore.shared.exportMonths(),
            imported: ReplayMerge.importedBaselines
        )
        let inputs = found.map { MergeDeviceInput(deviceId: $0.key, months: $0.value.months, imported: $0.value.imported) }
        publish(peers: found, contribution: ReplayMergeCore.peerContribution(local: local, peers: inputs))
    }

    private func read(_ url: URL) -> Peer? {
        if let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
           values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current {
            ReplayMerge.requestDownload(of: url)
            return nil
        }
        guard let data = try? ReplayMerge.coordinatedRead(of: url),
              let parsed = try? BackupSnapshotCodec.parse(data: data),
              parsed.preview.refusal == nil else { return nil }
        return Peer(name: parsed.preview.deviceName, months: parsed.months, imported: parsed.imported)
    }

    private func publish(peers: [String: Peer], contribution: [ListeningStore.StoredBucket]) {
        lock.withLock {
            self.peers = peers
            self.contribution = contribution
            refreshedAt = Date()
        }
        let url = diskCacheURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(DiskCache(peers: peers, contribution: contribution)) {
            try? data.write(to: url, options: .atomic)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: ReplayMerge.didChangeNotification, object: nil)
        }
    }
}
