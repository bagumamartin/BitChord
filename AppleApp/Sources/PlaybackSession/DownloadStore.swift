import Foundation
import Observation
import CryptoKit
import BitChordShared

private struct DownloadLyrics: Sendable {
    let plain: String?
    let synced: String?
}

struct DownloadedTrack: Identifiable, Hashable {
    let path: String
    var title: String
    var artist: String
    var album: String
    var artwork: Data?
    var artworkURL: String? = nil
    var id: String { path }
}

/// Durable intent and assets are separate: collections own requests, requests
/// resolve to renditions, and several requests may share one physical file.
@MainActor @Observable
final class DownloadStore {
    static let shared = DownloadStore()
    enum RequestResult: Equatable { case started, blockedByWifiOnly, alreadyExists, ignoredLocalTrack }
    enum RetryAllResult: Equatable { case started(Int), waitingForWiFi(Int), waitingForNetwork(Int), noFailedJobs }
    struct Job: Identifiable, Codable {
        enum Status: String, Codable { case queued, running, done, failed }
        let id: String
        var runID: String
        var title: String
        var status: Status
        var message: String?
        var entry: QueueEntry
        var quality: String
        var attempts = 0
        var retryAt: Date? = nil
        var cancelled = false
        var resolved: ResolvedDownload? = nil
        var youtubeFallback: Bool? = nil
        var requiresNetwork: Bool? = nil
    }
    struct Owner: Identifiable, Codable {
        var id: String
        var browseId: String?
        var accountId: String
        var title: String
        var requests: [String]
        /// Songs the listener deleted by hand out of this collection, by entry
        /// key. The sync skips them so a deletion is not undone by the next
        /// check; a hand download of the song or the whole collection clears
        /// the mark. Optional so index files written before this field decode.
        var removedEntryKeys: [String]? = nil
    }
    struct Asset: Codable {
        var id: String
        var path: String
        var provider: String
        var recordingIdentity: String
        var codec: String
        var kbps: Int
        var lossless: Bool
        var youtubeVideoId: String?
        var bytes: Int64
        var sha256: String
        var entry: QueueEntry
        var managed: Bool
        var sampleRate: Int? = nil
        var bitDepth: Int? = nil
        var quality: String? = nil
        var entryKeys: Set<String>? = nil
        var recordingVerified: Bool? = nil
    }
    private struct Index: Codable {
        var version = 1
        var owners: [String: Owner] = [:]
        var assets: [String: Asset] = [:]
        var bindings: [String: String] = [:]
        var jobs: [Job] = []
        var migrated = false
        var pendingDeletes: Set<String>? = nil
        /// Request id -> the entry key of the song it was filed for. Lets the
        /// sync compare songs by identity rather than by request id, so a
        /// quality change cannot make a saved song look new or file it twice.
        /// Optional so index files written before this field decode.
        var requestEntryKeys: [String: String]? = nil
    }
    private var index = Index()
    @ObservationIgnored private var historyOriginsByPath: [String: String]?
    private var restoreTask: Task<Void, Never>?
    private var restoreActions: [@MainActor () -> Void] = []
    private(set) var restoring = false
    private var refreshTask: Task<Void, Never>?
    private var refreshID = UUID()
    private(set) var items: [DownloadedTrack] = []
    private(set) var downloadedBytes: Int64 = 0
    private var storedBytesByRequest: [String: Int64] = [:]
    private(set) var downloadedEntryKeys: Set<String> = []
    var jobs: [Job] = []
    private(set) var activities: [String: DownloadActivity] = [:]
    var onChange: (() -> Void)?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var taskVersions: [String: UUID] = [:]
    private var transferring: Set<String> = []
    private var leasePaths: Set<String> = []
    private var timer: Timer?
    @ObservationIgnored private var idleTicks = 0
    private var syncs: Set<String> = []
    private var writable = true
    private let backend: any DownloadBackend
    private let workersEnabled: Bool
    private var verified: [String: Date] = [:]
    private var artworkBackfills: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var songsByPathCache: [String: QueueEntry]?
    @ObservationIgnored private var sharpenedCovers: Set<String> = []
    var activeCount: Int { jobs.filter { $0.status == .queued || $0.status == .running }.count }
    var failedCount: Int { jobs.filter { $0.status == .failed }.count }
    var completedCount: Int { jobs.filter { $0.status == .done }.count }
    var collections: [Owner] { index.owners.values.filter { $0.browseId != nil && $0.accountId == accountId }.sorted { $0.title < $1.title } }
    var folder: URL { directory.appendingPathComponent("audio", isDirectory: true) }
    private let directory: URL
    private let legacyDirectoryOverride: URL?
    private var indexURL: URL { directory.appendingPathComponent("index.json") }
    private var accountId: String { AccountStore.shared.activeAccount()?.accountId ?? "guest" }
    private var legacyFolder: URL {
        if let legacyDirectoryOverride { return legacyDirectoryOverride }
        let base = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("BitChord", isDirectory: true)
    }

    init(directory: URL? = nil, startWorker: Bool = true, legacyDirectory: URL? = nil, backend: (any DownloadBackend)? = nil) {
        self.backend = backend ?? BridgeDownloadBackend()
        self.workersEnabled = startWorker
        self.legacyDirectoryOverride = legacyDirectory
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitChord/Downloads", isDirectory: true)
        if startWorker {
            restoring = true; writable = false
            let root = self.directory
            let legacy = self.legacyFolder
            restoreTask = Task { [weak self] in
                let restored = await Task.detached(priority: .utility) { Self.readIndex(directory: root, legacyFolder: legacy) }.value
                guard let self else { return }
                switch restored {
                case .success(let restoredIndex):
                    self.index = restoredIndex
                    self.historyOriginsByPath = nil
                    self.songsByPathCache = nil
                    self.jobs = Self.recoveredJobs(restoredIndex.jobs)
                    self.writable = true
                    self.reconcileRecoveredJobs()
                    self.refreshDownloadedEntryKeys()
                case .failure:
                    PlaybackDebugLog.shared.record("download index unavailable; downloads kept unchanged")
                }
                self.restoring = false
                let actions = self.restoreActions; self.restoreActions.removeAll()
                actions.forEach { $0() }
                self.refresh()
                self.timer = Self.workTimer { [weak self] in self?.workTick() }
                self.pump()
            }
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: indexURL.path) {
                index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL))
                guard index.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            }
            jobs = Self.recoveredJobs(index.jobs)
        } catch {
            // A corrupt/newer index must not authorize deletion or overwrite.
            writable = false
            PlaybackDebugLog.shared.record("download index unavailable: \(error)")
        }
        if writable { reconcileRecoveredJobs() }
        if startWorker || legacyDirectory != nil { migrateLegacy() }
        refreshDownloadedEntryKeys()
        if startWorker {
            refresh()
            timer = Self.workTimer { [weak self] in self?.workTick() }
            pump()
        }
    }

    private static func workTimer(_ tick: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in tick() }
        }
        timer.tolerance = 0.5
        return timer
    }

    /// Every change prunes by itself; the timer only starts queued jobs and
    /// retries a file that was in use, so an idle app sweeps once a minute.
    private func workTick() {
        pump()
        idleTicks += 1
        guard idleTicks >= 30 || activeCount > 0 else { return }
        idleTicks = 0
        prune()
    }

    func waitUntilReady() async { await restoreTask?.value }
    private func afterRestore(_ action: @escaping @MainActor () -> Void) -> Bool {
        guard restoring else { return false }
        restoreActions.append(action)
        return true
    }

    nonisolated private static func recoveredJobs(_ jobs: [Job]) -> [Job] {
        jobs.map { job in
            var job = job
            if job.status == .running {
                // A process death is not a failed attempt and must not leave a
                // stale backoff or network marker suppressing the recovered run.
                job.status = .queued
                job.retryAt = nil
                job.requiresNetwork = nil
            }
            return job
        }
    }

    @discardableResult private func reconcileRecoveredJobs() -> Bool {
        var changed = false
        for i in jobs.indices where jobs[i].status == .queued {
            guard let assetID = index.bindings[jobs[i].id],
                  let asset = index.assets[assetID], valid(asset) else { continue }
            jobs[i].status = .done
            jobs[i].message = nil; jobs[i].cancelled = false
            jobs[i].retryAt = nil; jobs[i].requiresNetwork = nil
            changed = true
        }
        if changed { refreshDownloadedEntryKeys(); persist() }
        return changed
    }

    nonisolated private static func sidecarURL(for path: String) -> URL {
        URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("lrc")
    }

    nonisolated private static func readIndex(directory: URL, legacyFolder: URL) -> Result<Index, Error> {
        do {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("audio"), withIntermediateDirectories: true)
            DiskCache.allowLockedPlayback(directory)
            DiskCache.allowLockedPlayback(directory.appendingPathComponent("audio"))
            let url = directory.appendingPathComponent("index.json")
            var index = FileManager.default.fileExists(atPath: url.path)
                ? try JSONDecoder().decode(Index.self, from: Data(contentsOf: url)) : Index()
            guard index.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            var rebased = false
            for (id, asset) in index.assets where asset.managed {
                let current = directory.appendingPathComponent("audio").appendingPathComponent(URL(fileURLWithPath: asset.path).lastPathComponent)
                if asset.path != current.path, FileManager.default.fileExists(atPath: current.path), hashFile(current.path) == asset.sha256 {
                    let previousSidecar = Self.sidecarURL(for: asset.path)
                    let currentSidecar = Self.sidecarURL(for: current.path)
                    if FileManager.default.fileExists(atPath: previousSidecar.path),
                       !FileManager.default.fileExists(atPath: currentSidecar.path) {
                        try? FileManager.default.copyItem(at: previousSidecar, to: currentSidecar)
                    }
                    var moved = asset; moved.path = current.path; index.assets[id] = moved; rebased = true
                }
            }
            if rebased { try JSONEncoder().encode(index).write(to: url, options: .atomic) }
            for asset in index.assets.values { DiskCache.allowLockedPlayback(URL(fileURLWithPath: asset.path)) }
            if !index.migrated {
                let files = (try? FileManager.default.contentsOfDirectory(at: legacyFolder, includingPropertiesForKeys: nil)) ?? []
                for file in files where ["m4a", "mp3", "flac", "mp4", "aac", "opus", "ogg", "wav"].contains(file.pathExtension.lowercased()) {
                    guard let hash = hashFile(file.path) else { continue }
                    let metadata = readTrackMetadata(path: file.path)
                    let id = "legacy:" + digest(file.path)
                    let entry = QueueEntry(id: id, title: metadata?.title.downloadNonEmpty ?? file.deletingPathExtension().lastPathComponent,
                        artist: metadata?.artist.downloadNonEmpty ?? "Unknown artist", source: file.path,
                        albumName: metadata?.album, artworkData: nil, isLocal: true)
                    let bytes = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
                    index.assets[id] = Asset(id: id, path: file.path, provider: "legacy", recordingIdentity: id,
                        codec: file.pathExtension, kbps: 0, lossless: false, youtubeVideoId: nil, bytes: bytes,
                        sha256: hash, entry: entry, managed: false)
                    index.bindings[id] = id
                    index.owners[id] = Owner(id: id, browseId: nil, accountId: "", title: entry.title, requests: [id])
                }
                index.migrated = true
                try JSONEncoder().encode(index).write(to: url, options: .atomic)
            }
            return .success(index)
        } catch { return .failure(error) }
    }

    nonisolated static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    nonisolated static func hashFile(_ path: String) -> String? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        var hash = SHA256()
        do {
            while true {
                let data = try file.read(upToCount: 65536) ?? Data()
                if data.isEmpty { break }; hash.update(data: data)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        } catch { return nil }
    }
    private func persist() {
        historyOriginsByPath = nil
        songsByPathCache = nil
        guard writable else { return }
        index.jobs = jobs
        refreshActivities()
        do { try JSONEncoder().encode(index).write(to: indexURL, options: .atomic) }
        catch { writable = false; PlaybackDebugLog.shared.record("download index save failed: \(error)") }
    }
    private func canonicalPath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
    private func requestId(_ entry: QueueEntry, quality: String) -> String { Self.digest(entry.source + "|" + entry.id + "|" + quality) }
    /// Remembers which song a request id was filed for, so the sync can compare
    /// by identity across quality changes.
    private func noteRequestEntry(_ requestId: String, _ entry: QueueEntry) {
        if index.requestEntryKeys == nil { index.requestEntryKeys = [:] }
        index.requestEntryKeys?[requestId] = entryKey(entry)
    }
    func isDownloaded(_ entry: QueueEntry) -> Bool {
        downloadedEntryKeys.contains(entryKey(entry))
    }
    private func entryKey(_ entry: QueueEntry) -> String { canonicalPath(entry.source) + "|" + entry.id }
    func activity(for entry: QueueEntry) -> DownloadActivity? { activities[entryKey(entry)] }
    func activity(for job: Job) -> DownloadActivity? { activity(for: job.entry) }
    private func refreshActivities() {
        let retained = Set(jobs.map { entryKey($0.entry) })
        for key in Array(activities.keys) where !retained.contains(key) { activities[key] = nil }
        for job in jobs {
            let key = entryKey(job.entry)
            let activity = activities[key] ?? DownloadActivity()
            if activities[key] == nil { activities[key] = activity }
            activity.detail = job.message
            switch job.status {
            case .queued:
                activity.phase = !NetworkQuality.shared.connected ? .waitingForNetwork
                    : (NetworkQuality.shared.metered && PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true) ? .waitingForWiFi : .queued)
            case .running:
                if !NetworkQuality.shared.connected { activity.phase = .waitingForNetwork }
                else if activity.phase != .transferring && activity.phase != .verifying { activity.phase = .resolving }
            case .done: activity.phase = .saved
            case .failed: activity.phase = job.cancelled ? .cancelled : .failed
            }
        }
    }
    /// A presence snapshot for rows; menus still validate the rendition with asset(for:).
    /// Keep request aliases on the asset because several songs can share one recording.
    private func refreshDownloadedEntryKeys() {
        for job in jobs {
            if let assetId = index.bindings[job.id], var asset = index.assets[assetId] {
                var keys = asset.entryKeys ?? []
                keys.insert(entryKey(job.entry))
                asset.entryKeys = keys
                index.assets[assetId] = asset
            }
        }
        var keys: Set<String> = []
        for asset in index.assets.values where FileManager.default.fileExists(atPath: asset.path) {
            keys.insert(entryKey(asset.entry))
            keys.formUnion(asset.entryKeys ?? [])
        }
        if keys != downloadedEntryKeys { downloadedEntryKeys = keys }
    }
    private func valid(_ asset: Asset) -> Bool {
        guard let bytes = (try? FileManager.default.attributesOfItem(atPath: asset.path)[.size]) as? NSNumber,
              bytes.int64Value == asset.bytes else { return false }
        let modified = ((try? FileManager.default.attributesOfItem(atPath: asset.path)[.modificationDate]) as? Date) ?? .distantPast
        if verified[asset.id] == modified { return true }
        guard Self.hashFile(asset.path) == asset.sha256 else { return false }
        verified[asset.id] = modified; return true
    }
    private func migrateLegacy() {
        guard writable, !index.migrated else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: legacyFolder, includingPropertiesForKeys: nil)) ?? []
        for file in files where ["m4a", "mp3", "flac", "mp4", "aac", "opus", "ogg", "wav"].contains(file.pathExtension.lowercased()) {
            guard let hash = Self.hashFile(file.path) else { continue }
            let metadata = readTrackMetadata(path: file.path)
            let id = "legacy:" + Self.digest(file.path)
            let entry = QueueEntry(id: id, title: metadata?.title.downloadNonEmpty ?? file.deletingPathExtension().lastPathComponent,
                                   artist: metadata?.artist.downloadNonEmpty ?? "Unknown artist", source: file.path,
                                   albumName: metadata?.album, artworkData: nil, isLocal: true)
            let bytes = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
            index.assets[id] = Asset(id: id, path: file.path, provider: "legacy", recordingIdentity: id, codec: file.pathExtension,
                                     kbps: 0, lossless: false, youtubeVideoId: nil, bytes: bytes, sha256: hash, entry: entry, managed: false)
            index.bindings[id] = id
            index.owners[id] = Owner(id: id, browseId: nil, accountId: "", title: entry.title, requests: [id])
        }
        index.migrated = true; refreshDownloadedEntryKeys(); persist()
    }
    func refresh() {
        guard !restoring else { return }
        refreshDownloadedEntryKeys()
        let assets = Array(index.assets.values)
        // Repair older downloads from local image bytes first. Failed requests
        // never block audio publication, and subsequent playback can retry online.
        for asset in assets where asset.managed && artworkBackfills[asset.id] == nil && !FileManager.default.fileExists(atPath: OfflineArtworkStore.coverURL(audioPath: asset.path).path) {
            artworkBackfills[asset.id] = Task(priority: .utility) { [weak self] in
                await OfflineArtwork.preserve(asset.entry, audioPath: asset.path, allowNetwork: false)
                self?.artworkBackfills[asset.id] = nil
                if FileManager.default.fileExists(atPath: OfflineArtworkStore.coverURL(audioPath: asset.path).path) { self?.refresh() }
            }
        }
        sharpenCovers(assets)
        let id = UUID(); refreshID = id
        refreshTask?.cancel()
        let bindings = index.bindings
        let work = Task.detached(priority: .utility) {
            var scanned: [DownloadedTrack] = []
            var assetSizes: [String: Int64] = [:]
            for asset in assets {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: asset.path),
                      let bytes = attributes[.size] as? NSNumber else { continue }
                assetSizes[asset.id] = bytes.int64Value
                scanned.append(DownloadedTrack(path: asset.path, title: asset.entry.title, artist: asset.entry.artist,
                    album: asset.entry.albumName ?? "", artwork: nil, artworkURL: LocalArtwork.reference(path: asset.path)))
            }
            var requestSizes: [String: Int64] = [:]
            for (requestID, assetID) in bindings {
                if let bytes = assetSizes[assetID] { requestSizes[requestID] = bytes }
            }
            let totalBytes = assetSizes.values.reduce(Int64(0), +)
            return (scanned.sorted { $0.title < $1.title }, requestSizes, totalBytes)
        }
        refreshTask = Task {
            let (scanned, requestSizes, totalBytes) = await work.value
            guard refreshID == id, !Task.isCancelled else { return }
            items = scanned
            storedBytesByRequest = requestSizes
            downloadedBytes = totalBytes
            onChange?()
        }
    }
    /// Downloads made from a list used to keep the list's thumbnail as their
    /// cover. Fetches a full one for each, once, one after another.
    private func sharpenCovers(_ assets: [Asset]) {
        guard workersEnabled, NetworkQuality.shared.connected, !NetworkQuality.shared.metered else { return }
        let waiting = assets.filter {
            $0.managed && !sharpenedCovers.contains($0.id) && $0.entry.thumbnailUrl?.hasPrefix("http") == true
        }
        guard !waiting.isEmpty else { return }
        sharpenedCovers.formUnion(waiting.map(\.id))
        Task(priority: .utility) {
            var changed = false
            for asset in waiting {
                let before = await OfflineArtworkStore.shared.pixels(audioPath: asset.path) ?? 0
                guard before < OfflineArtwork.coverPixels else { continue }
                await OfflineArtwork.preserve(asset.entry, audioPath: asset.path)
                if await OfflineArtworkStore.shared.pixels(audioPath: asset.path) ?? 0 > before { changed = true }
            }
            if changed { refresh() }
        }
    }
    func waitForRefresh() async { await refreshTask?.value }
    func asset(for entry: QueueEntry, quality: String? = nil, onlyOriginal: Bool = false) -> Asset? {
        let candidates = index.assets.values.filter { asset in
            (!onlyOriginal || asset.youtubeVideoId == entry.videoId) && (
                (asset.entry.source == entry.source && asset.entry.id == entry.id) || canonicalPath(asset.path) == canonicalPath(entry.source) ||
                ["STANDARD", "HIGH", "LOSSLESS"].contains { quality in index.bindings[requestId(entry, quality: quality)] == asset.id }
            )
        }
        return candidates.sorted { ($0.lossless ? Int.max : $0.kbps) > ($1.lossless ? Int.max : $1.kbps) }.first {
            (quality != "LOSSLESS" || $0.lossless) && (quality != "HIGH" || $0.lossless || $0.kbps >= 128) && valid($0)
        }
    }
    func provenance(for path: String) -> String? { index.assets.values.first { canonicalPath($0.path) == canonicalPath(path) }?.youtubeVideoId }
    /// Older downloads retain their files, but automatic substitutions must
    /// establish audio identity before being reused for a YouTube selection.
    func playbackAsset(for entry: QueueEntry, onlyOriginal: Bool = false) async -> Asset? {
        guard var asset = asset(for: entry, onlyOriginal: onlyOriginal) else { return nil }
        if entry.source.hasPrefix("yt:"), asset.youtubeVideoId != entry.videoId, asset.recordingVerified != true {
            do { try await backend.verify(path: asset.path, entry: entry, provider: asset.provider) }
            catch { return nil }
            guard !Task.isCancelled, index.assets[asset.id]?.sha256 == asset.sha256 else { return nil }
            asset.recordingVerified = true; index.assets[asset.id] = asset; persist()
        }
        return asset
    }
    /// History belongs to the selected YouTube song, even when its saved audio
    /// came from a lossless substitute. Region analysis still uses `provenance`.
    func selectedYouTubeVideoId(for path: String) -> String? {
        if historyOriginsByPath == nil {
            var origins: [String: String] = [:]
            for asset in index.assets.values {
                let id = asset.entry.source.hasPrefix("yt:") ? asset.entry.videoId : asset.youtubeVideoId
                if let id { origins[asset.path] = id }
            }
            historyOriginsByPath = origins
        }
        return historyOriginsByPath?[path] ?? historyOriginsByPath?[canonicalPath(path)]
    }
    /// The song a downloaded file came from, for an entry that only names the
    /// file. As the song it has its animated art, video, artist and album; it
    /// still plays from the file, which is found again by the same song.
    func identified(_ entry: QueueEntry) -> QueueEntry {
        guard entry.isLocal, entry.source.hasPrefix("/"),
              let song = songsByPath[canonicalPath(entry.source)] else { return entry }
        return song
    }
    /// Read once per row on every redraw of a list, so it is kept, not searched.
    private var songsByPath: [String: QueueEntry] {
        if let kept = songsByPathCache { return kept }
        var songs: [String: QueueEntry] = [:]
        for asset in index.assets.values where asset.managed && !asset.entry.isLocal {
            var song = asset.entry
            song.contextOrder = nil
            song.setVideoId = nil
            song.fromAutoplay = false
            songs[canonicalPath(asset.path)] = song
        }
        songsByPathCache = songs
        return songs
    }
    func retainPlayback(paths: Set<String>) { leasePaths = Set(paths.map(canonicalPath)); prune() }
    func progress(_ owner: Owner) -> String {
        let done = owner.requests.filter { id in index.bindings[id].flatMap { index.assets[$0] }.map(valid) ?? false }.count
        let failed = jobs.filter { owner.requests.contains($0.id) && $0.status == .failed }.count
        return "\(done) of \(owner.requests.count) saved" + (failed > 0 ? " · \(failed) failed" : "")
    }
    func storedBytes(for requestId: String) -> Int64? {
        storedBytesByRequest[requestId]
    }
    @discardableResult func download(_ entry: QueueEntry) -> RequestResult {
        if afterRestore({ _ = self.download(entry) }) { return .started }
        guard writable else { return .ignoredLocalTrack }
        guard !entry.isLocal else { return .ignoredLocalTrack }
        // A hand download takes the song back: clear any deleted-by-hand mark.
        clearRemovedMark(entryKey(entry))
        let quality = PlatformSettings.shared.getString(key: "download_quality", default: "LOSSLESS")
        let id = requestId(entry, quality: quality)
        index.owners["single:" + id] = Owner(id: "single:" + id, browseId: nil, accountId: "", title: entry.title, requests: [id])
        let result = enqueue(entry, quality: quality)
        persist(); pump(); return result
    }
    /// Clears a deleted-by-hand mark wherever it was set — the listener asked
    /// for this song again by hand.
    private func clearRemovedMark(_ key: String) {
        for id in Array(index.owners.keys) {
            guard var owner = index.owners[id], var removed = owner.removedEntryKeys, removed.contains(key) else { continue }
            removed.removeAll { $0 == key }
            owner.removedEntryKeys = removed.isEmpty ? nil : removed
            index.owners[id] = owner
        }
    }
    private func enqueue(_ entry: QueueEntry, quality: String) -> RequestResult {
        let id = requestId(entry, quality: quality)
        if var existing = asset(for: entry, quality: quality) {
            index.bindings[id] = existing.id
            var keys = existing.entryKeys ?? []
            keys.insert(entryKey(entry))
            existing.entryKeys = keys; index.assets[existing.id] = existing
            noteRequestEntry(id, entry)
            refreshDownloadedEntryKeys()
            return .alreadyExists
        }
        if jobs.contains(where: { $0.id == id && ($0.status == .queued || $0.status == .running) }) { return .alreadyExists }
        jobs.removeAll { $0.id == id }
        jobs.append(Job(id: id, runID: UUID().uuidString, title: entry.title, status: .queued, entry: entry, quality: quality))
        noteRequestEntry(id, entry)
        return .started
    }
    func hasCollection(_ browseId: String) -> Bool { index.owners[collectionId(browseId)] != nil }

    /// The saved entries of a downloaded collection, in the order the download
    /// recorded them. The offline stand-in for a page whose network copy has
    /// not arrived (upstream's `downloadedCopyOf`).
    func savedEntries(for browseId: String) -> [QueueEntry] {
        guard let owner = index.owners[collectionId(browseId)] else { return [] }
        return owner.requests.compactMap { request in
            index.bindings[request].flatMap { index.assets[$0]?.entry }
        }
    }

    /// The title the download recorded, for the offline page's header.
    func savedTitle(for browseId: String) -> String? {
        index.owners[collectionId(browseId)]?.title
    }
    private func collectionId(_ browseId: String) -> String { Self.digest(accountId + "|" + browseId) }
    func syncIfOwned(browseId: String) async {
        await waitUntilReady()
        if hasCollection(browseId) { _ = await downloadCollection(browseId: browseId) }
    }
    @discardableResult func downloadCollection(browseId: String) async -> RequestResult {
        let generation = PageSession.generation()
        await waitUntilReady()
        guard generation == PageSession.generation(), !Task.isCancelled else { return .ignoredLocalTrack }
        let ownerId = collectionId(browseId), scope = accountId
        guard writable, syncs.insert(ownerId).inserted else { return .alreadyExists }
        defer { syncs.remove(ownerId) }
        do {
            var page = try await InnertubeDetail.shared.browse(browseId: browseId, force: true)
            var seen: Set<String> = []
            while let token = page.continuation, !token.isEmpty {
                guard generation == PageSession.generation(), !Task.isCancelled else { return .ignoredLocalTrack }
                guard seen.insert(token).inserted else { throw CocoaError(.fileReadCorruptFile) }
                let extra = try await InnertubeDetail.shared.more(token: token)
                page.songs += extra.songs; page.continuation = extra.continuation
            }
            guard accountId == scope, generation == PageSession.generation() else { return .ignoredLocalTrack }
            let quality = PlatformSettings.shared.getString(key: "download_quality", default: "LOSSLESS")
            var requests: [String] = []
            for song in page.songs {
                let entry = song.asEntry(fallbackArt: page.thumbnailUrl), id = requestId(entry, quality: quality)
                requests.append(id); _ = enqueue(entry, quality: quality)
            }
            let known = Set(index.owners[ownerId]?.requests ?? [])
            let owner = Owner(id: ownerId, browseId: browseId, accountId: scope, title: page.title, requests: requests)
            index.owners[ownerId] = owner
            exportSaved(joining: owner, except: known)
            persist(); prune(); pump()
            return .started
        } catch { PlaybackDebugLog.shared.record("collection refresh failed; previous membership retained: \(error)"); return .ignoredLocalTrack }
    }

    // MARK: - Sync (DownloadSync)

    /// What a sync check knows about one row of a collection's online copy.
    enum SyncEntryState { case saved, queued, running, failed, none }

    struct SyncCandidate {
        let entry: QueueEntry
        let entryKey: String
        let state: SyncEntryState
        /// The id to file or retry under: the existing filing when the queue
        /// already knows this song under some (possibly old-quality) id.
        let requestId: String
    }

    enum SyncAction { case joinRecord, enqueue, retry }

    struct SyncPlannedEntry {
        let entry: QueueEntry
        let entryKey: String
        let requestId: String
        let action: SyncAction
    }

    /// The inputs the sync decision needs for one listing, read in one pass and
    /// compared by song identity (entry key), never by request id: a quality
    /// change must not make a saved, queued or failed song look new, and must
    /// not file it a second time. Presence comes from the row index — no
    /// hashing, no per-song path resolution.
    func syncSnapshot(browseId: String, entries: [QueueEntry]) -> (title: String?, knownEntryKeys: Set<String>, removedEntryKeys: Set<String>, candidates: [SyncCandidate]) {
        let quality = PlatformSettings.shared.getString(key: "download_quality", default: "LOSSLESS")
        let owner = index.owners[collectionId(browseId)]

        // request id -> entry key, for the record's known set.
        var keyByRequest: [String: String] = index.requestEntryKeys ?? [:]
        var jobsById: [String: Job] = [:]
        var jobByKey: [String: Job] = [:]
        for job in jobs {
            if jobsById[job.id] == nil { jobsById[job.id] = job }
            let key = entryKey(job.entry)
            if keyByRequest[job.id] == nil { keyByRequest[job.id] = key }
            if jobByKey[key] == nil { jobByKey[key] = job }
        }
        var requestByKey: [String: String] = [:]
        var assetIdByKey: [String: String] = [:]
        for (requestId, assetId) in index.bindings {
            guard let asset = index.assets[assetId] else { continue }
            let keys = [entryKey(asset.entry)] + (asset.entryKeys ?? [])
            if keyByRequest[requestId] == nil { keyByRequest[requestId] = keys[0] }
            for key in keys {
                if requestByKey[key] == nil { requestByKey[key] = requestId }
                // Only files that are actually on disk count as saved.
                if downloadedEntryKeys.contains(key), assetIdByKey[key] == nil { assetIdByKey[key] = assetId }
            }
        }
        for job in jobs {
            let key = entryKey(job.entry)
            if requestByKey[key] == nil { requestByKey[key] = job.id }
        }

        let known = Set((owner?.requests ?? []).compactMap { keyByRequest[$0] })
        let removed = Set(owner?.removedEntryKeys ?? [])
        let candidates = entries.map { entry -> SyncCandidate in
            let key = entryKey(entry)
            let state: SyncEntryState
            if let job = jobByKey[key] {
                switch job.status {
                case .queued: state = .queued
                case .running: state = .running
                case .failed: state = .failed
                case .done: state = assetIdByKey[key] != nil ? .saved : .none
                }
            } else {
                state = assetIdByKey[key] != nil ? .saved : .none
            }
            return SyncCandidate(entry: entry, entryKey: key, state: state,
                                 requestId: requestByKey[key] ?? requestId(entry, quality: quality))
        }
        return (owner?.title, known, removed, candidates)
    }

    /// Applies one batch of a sync plan to a downloaded collection.
    ///
    /// Returns the request ids newly queued, or nil when the collection's
    /// record is gone and `createIfMissing` is false — the listener removed it
    /// mid-run, and it stays gone (only the first Liked Music fill may create
    /// a record, and that permission is spent after the first batch).
    ///
    /// The record only ever grows: a row that left the online copy keeps its
    /// file and its place, so a partial or failed read cannot take a download
    /// off the device. Songs are compared by identity, so a quality change
    /// neither double-files nor re-fetches them. `listingOrder` (the online
    /// listing's entry keys, on a complete read only) reorders the record to
    /// the playlist's own order, with songs no longer online kept after them.
    /// Assets and jobs are pre-indexed once per batch so a 5,000-song fill does
    /// not rescan the whole index per song.
    @discardableResult
    func applySyncEntries(browseId: String, title: String, planned: [SyncPlannedEntry], createIfMissing: Bool, listingOrder: [String]?) -> [String]? {
        guard writable else { return [] }
        let ownerId = collectionId(browseId), scope = accountId
        let quality = PlatformSettings.shared.getString(key: "download_quality", default: "LOSSLESS")
        var owner = index.owners[ownerId]
        if owner == nil {
            guard createIfMissing else { return nil }
            owner = Owner(id: ownerId, browseId: browseId, accountId: scope, title: title, requests: [])
        }
        guard var owner else { return nil }
        // The account changed under the run: filing these rows now would write
        // the previous account's list into the new account's collection.
        guard owner.accountId == scope else { return nil }
        if owner.title.isEmpty { owner.title = title }
        if index.requestEntryKeys == nil { index.requestEntryKeys = [:] }
        let knownRequests = exportsDownloads ? Set(owner.requests) : []

        // Pre-indexed once per batch.
        var jobIndexById: [String: Int] = [:]
        var jobIndexByKey: [String: Int] = [:]
        for (i, job) in jobs.enumerated() {
            if jobIndexById[job.id] == nil { jobIndexById[job.id] = i }
            let key = entryKey(job.entry)
            if jobIndexByKey[key] == nil { jobIndexByKey[key] = i }
        }
        var assetIdByKey: [String: String] = [:]
        for asset in index.assets.values {
            let keys = [entryKey(asset.entry)] + (asset.entryKeys ?? [])
            for key in keys where downloadedEntryKeys.contains(key) {
                if assetIdByKey[key] == nil { assetIdByKey[key] = asset.id }
            }
        }
        // Identities this record already names, under any request id.
        var knownKeys = Set<String>()
        for requestId in owner.requests {
            if let key = index.requestEntryKeys?[requestId] { knownKeys.insert(key) }
            else if let i = jobIndexById[requestId] { knownKeys.insert(entryKey(jobs[i].entry)) }
            else if let assetId = index.bindings[requestId], let asset = index.assets[assetId] {
                knownKeys.insert(entryKey(asset.entry))
            }
        }

        var queued: [String] = []
        for item in planned {
            switch item.action {
            case .joinRecord:
                if knownKeys.contains(item.entryKey) || owner.requests.contains(item.requestId) { continue }
                if let assetId = assetIdByKey[item.entryKey] {
                    index.bindings[item.requestId] = assetId
                    if var asset = index.assets[assetId] {
                        var keys = asset.entryKeys ?? []
                        keys.insert(item.entryKey)
                        asset.entryKeys = keys
                        index.assets[assetId] = asset
                    }
                }
                owner.requests.append(item.requestId)
                index.requestEntryKeys?[item.requestId] = item.entryKey
                knownKeys.insert(item.entryKey)
            case .enqueue:
                if knownKeys.contains(item.entryKey) { continue }
                if let i = jobIndexById[item.requestId], jobs[i].status == .queued || jobs[i].status == .running {
                    owner.requests.append(item.requestId)
                    index.requestEntryKeys?[item.requestId] = item.entryKey
                    knownKeys.insert(item.entryKey)
                    continue
                }
                if let assetId = assetIdByKey[item.entryKey] {
                    // Saved since the snapshot: join without fetching.
                    index.bindings[item.requestId] = assetId
                    owner.requests.append(item.requestId)
                    index.requestEntryKeys?[item.requestId] = item.entryKey
                    knownKeys.insert(item.entryKey)
                    continue
                }
                if let i = jobIndexByKey[item.entryKey], jobs[i].status == .queued || jobs[i].status == .running {
                    // In flight under another id (an old quality): join under it.
                    let existingId = jobs[i].id
                    if !owner.requests.contains(existingId) { owner.requests.append(existingId) }
                    index.requestEntryKeys?[existingId] = item.entryKey
                    knownKeys.insert(item.entryKey)
                    continue
                }
                let job = Job(id: item.requestId, runID: UUID().uuidString, title: item.entry.title,
                              status: .queued, entry: item.entry, quality: quality)
                if let i = jobIndexById[item.requestId] {
                    jobs[i] = job // replace in place: cached indices stay valid
                } else {
                    jobs.append(job)
                    jobIndexById[item.requestId] = jobs.count - 1
                    jobIndexByKey[item.entryKey] = jobs.count - 1
                }
                owner.requests.append(item.requestId)
                index.requestEntryKeys?[item.requestId] = item.entryKey
                knownKeys.insert(item.entryKey)
                queued.append(item.requestId)
            case .retry:
                guard let i = jobIndexById[item.requestId], jobs[i].status == .failed else { continue }
                jobs[i].status = .queued; jobs[i].attempts = 0; jobs[i].retryAt = nil
                jobs[i].cancelled = false; jobs[i].message = nil; jobs[i].requiresNetwork = nil
                queued.append(item.requestId)
            }
        }

        // Order by the online listing on a complete read; songs no longer
        // online keep their relative order after them. A new like, at the top
        // of Liked Music, lands at the top.
        if let listingOrder {
            var keyByRequestId: [String: String] = [:]
            for requestId in owner.requests {
                if let key = index.requestEntryKeys?[requestId] { keyByRequestId[requestId] = key }
                else if let i = jobIndexById[requestId] { keyByRequestId[requestId] = entryKey(jobs[i].entry) }
                else if let assetId = index.bindings[requestId], let asset = index.assets[assetId] {
                    keyByRequestId[requestId] = entryKey(asset.entry)
                }
            }
            let position = Dictionary(listingOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
            let inListing = owner.requests.filter { keyByRequestId[$0].flatMap { position[$0] } != nil }
            let tail = owner.requests.filter { keyByRequestId[$0].flatMap { position[$0] } == nil }
            owner.requests = inListing.sorted {
                position[keyByRequestId[$0]!]! < position[keyByRequestId[$1]!]!
            } + tail
        }

        index.owners[ownerId] = owner
        refreshDownloadedEntryKeys()
        exportSaved(joining: owner, except: knownRequests)
        persist(); pump()
        return queued
    }

    /// Test and diagnostic access to a collection's record.
    func ownerRecord(for browseId: String) -> Owner? { index.owners[collectionId(browseId)] }

    func removeOwner(_ id: String) {
        if afterRestore({ self.removeOwner(id) }) { return }
        // Upstream turns the setting off when the liked songs are deleted:
        // keeping it on would have the next check fetch every one of them again.
        if let owner = index.owners[id], let browseId = owner.browseId,
           browseId == "LM" || browseId == "VLLM" {
            PlatformSettings.shared.putBoolean(key: "download_liked_songs", value: false)
        }
        index.owners.removeValue(forKey: id); persist(); prune(); refresh()
    }
    func retryOwner(_ owner: Owner) { for id in owner.requests { _ = retry(id) } }
    @discardableResult func retryAllFailed() -> RetryAllResult {
        let ids = jobs.filter { $0.status == .failed }.map(\.id)
        let disposition = DownloadRetryPolicy.disposition(
            failedCount: ids.count,
            connected: NetworkQuality.shared.connected,
            metered: NetworkQuality.shared.metered,
            wifiOnly: PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true)
        )
        guard !ids.isEmpty else { return .noFailedJobs }
        for id in ids { _ = retry(id) }
        switch disposition {
        case .started: return .started(ids.count)
        case .waitingForWiFi: return .waitingForWiFi(ids.count)
        case .waitingForNetwork: return .waitingForNetwork(ids.count)
        case .noFailedJobs: return .noFailedJobs
        }
    }
    @discardableResult func retry(_ id: String) -> RequestResult {
        if afterRestore({ _ = self.retry(id) }) { return .started }
        guard let i = jobs.firstIndex(where: { $0.id == id && $0.status == .failed }) else { return .alreadyExists }
        jobs[i].status = .queued; jobs[i].attempts = 0; jobs[i].retryAt = nil; jobs[i].cancelled = false
        jobs[i].message = nil; jobs[i].requiresNetwork = nil
        persist(); pump()
        if NetworkQuality.shared.metered && PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true) {
            return .blockedByWifiOnly
        }
        return .started
    }
    func cancel(_ id: String, restartWorker: Bool = true) {
        if afterRestore({ self.cancel(id, restartWorker: restartWorker) }) { return }
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard jobs[i].status == .queued || jobs[i].status == .running else { return }
        let runID = jobs[i].runID
        // Publish the terminal state before cancelling the backend. A callback
        // from the old worker then fails the runID/status guards below.
        jobs[i].runID = UUID().uuidString; jobs[i].status = .failed; jobs[i].cancelled = true; jobs[i].message = String(localized: "Cancelled")
        jobs[i].resolved = nil; jobs[i].requiresNetwork = nil; jobs[i].retryAt = nil
        tasks.removeValue(forKey: id)?.cancel()
        taskVersions[id] = nil
        backend.cancel(id: runID)
        persist(); if restartWorker { pump() }
    }
    func cancelAll() {
        if afterRestore({ self.cancelAll() }) { return }
        for id in jobs.filter({ $0.status == .queued || $0.status == .running }).map(\.id) {
            cancel(id, restartWorker: false)
        }
        pump()
    }
    func clearFinishedJobs() { if afterRestore({ self.clearFinishedJobs() }) { return }; jobs.removeAll { $0.status == .done || $0.status == .failed }; persist() }
    func delete(_ path: String) {
        if afterRestore({ self.delete(path) }) { return }
        guard let asset = index.assets.values.first(where: { canonicalPath($0.path) == canonicalPath(path) }) else { return }
        let requests = Set(index.bindings.filter { $0.value == asset.id }.map(\.key))
        // A song the listener deleted is still named by this mark, so the sync
        // does not fetch it back on the next check (upstream: "a track the
        // listener deleted is still named by its playlist's record").
        let removedKeys = [entryKey(asset.entry)] + (asset.entryKeys ?? [])
        for key in Array(index.owners.keys) {
            guard var owner = index.owners[key] else { continue }
            let before = owner.requests.count
            owner.requests.removeAll { requests.contains($0) }
            guard owner.requests.count != before else { continue }
            owner.removedEntryKeys = (owner.removedEntryKeys ?? []) + removedKeys
            index.owners[key] = owner
        }
        for requestId in requests { index.requestEntryKeys?.removeValue(forKey: requestId) }
        // Explicit deletion may remove a legacy/exported item, but not a file in use.
        if index.pendingDeletes == nil { index.pendingDeletes = [] }; index.pendingDeletes?.insert(asset.id)
        persist(); prune(); refresh()
    }
    func clearDownloads() { if afterRestore({ self.clearDownloads() }) { return }; cancelAll(); index.owners = [:]; persist(); prune(); refresh() }
    private func prune() {
        guard writable else { return }
        let requests = Set(index.owners.values.flatMap(\.requests))
        let previousJobs = jobs.count, previousBindings = index.bindings.count
        for job in jobs where !requests.contains(job.id) && job.status == .running { cancel(job.id, restartWorker: false) }
        // Written only when something goes: every write redraws whoever shows it.
        if jobs.contains(where: { !requests.contains($0.id) }) {
            jobs.removeAll { !requests.contains($0.id) }
        }
        if index.bindings.keys.contains(where: { !requests.contains($0) }) {
            index.bindings = index.bindings.filter { requests.contains($0.key) }
        }
        if index.requestEntryKeys?.keys.contains(where: { !requests.contains($0) }) == true {
            index.requestEntryKeys = index.requestEntryKeys?.filter { requests.contains($0.key) }
        }
        let assets = Set(index.bindings.values)
        var removedAsset = false
        for asset in Array(index.assets.values) where !assets.contains(asset.id) && !leasePaths.contains(canonicalPath(asset.path)) && !sourceHasPlaybackReaders(source: asset.path) {
            if asset.managed || index.pendingDeletes?.contains(asset.id) == true {
                do {
                    if FileManager.default.fileExists(atPath: asset.path) { try FileManager.default.removeItem(atPath: asset.path) }
                    OfflineArtworkStore.remove(audioPath: asset.path)
                    artworkBackfills.removeValue(forKey: asset.id)?.cancel()
                } catch { PlaybackDebugLog.shared.record("private download deletion deferred: \(error)"); continue }
                let sidecar = Self.sidecarURL(for: asset.path)
                let sharedSidecar = index.assets.values.contains {
                    $0.id != asset.id && Self.sidecarURL(for: $0.path) == sidecar
                }
                if !sharedSidecar { try? FileManager.default.removeItem(at: sidecar) }
            }
            index.assets.removeValue(forKey: asset.id)
            removedAsset = true
            index.pendingDeletes?.remove(asset.id)
        }
        if removedAsset { refreshDownloadedEntryKeys() }
        if removedAsset || jobs.count != previousJobs || index.bindings.count != previousBindings { persist() }
    }
    func networkPolicyChanged() { pump() }
    private func pump() {
        guard writable, workersEnabled else { return }
        guard jobs.contains(where: { $0.status == .queued || $0.status == .running }) else { return }
        let networkAllowed = NetworkQuality.shared.connected && !(NetworkQuality.shared.metered && PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true))
        if NetworkQuality.shared.connected && !networkAllowed {
            var changed = false
            for i in jobs.indices where jobs[i].status == .running {
                let id = jobs[i].id, runID = jobs[i].runID
                // Keep the transfer identity so URLSession resume data can be
                // adopted, but make the queued state visible before pause callbacks.
                jobs[i].status = .queued; jobs[i].attempts = max(0, jobs[i].attempts - 1); jobs[i].retryAt = nil
                tasks.removeValue(forKey: id)?.cancel()
                taskVersions[id] = nil
                backend.pause(id: runID)
                changed = true
            }
            if changed { persist() }
        }
        refreshActivities()
        for id in jobs.filter({ $0.status == .queued && !$0.cancelled && ($0.retryAt ?? .distantPast) <= Date() }).map(\.id) {
            guard tasks.count < 2, let i = jobs.firstIndex(where: { $0.id == id }) else { break }
            guard networkAllowed || (jobs[i].requiresNetwork != true && backend.hasCompletedTransfer(id: jobs[i].runID)) else { continue }
            jobs[i].status = .running; jobs[i].attempts += 1
            jobs[i].requiresNetwork = nil
            let job = jobs[i]; persist()
            let version = UUID(); taskVersions[id] = version
            tasks[id] = Task { [weak self] in
                guard let self else { return }
                do { try await self.transfer(job, version: version) }
                catch {
                    if let i = self.jobs.firstIndex(where: { $0.id == id && $0.runID == job.runID && $0.status == .running }) {
                        if Task.isCancelled {
                            // Explicit cancellation and policy pauses change the
                            // runID/status before cancelling, so this is an
                            // interrupted worker that still needs recovery.
                            self.jobs[i].status = .queued
                            self.jobs[i].attempts = max(0, self.jobs[i].attempts - 1)
                            self.jobs[i].retryAt = nil
                            self.jobs[i].requiresNetwork = NetworkQuality.shared.connected ? nil : true
                        } else {
                            let failure = error as NSError
                            if NetworkQuality.shared.connected, job.entry.source.hasPrefix("yt:"), self.jobs[i].resolved?.provider.hasPrefix("source:") == true,
                               (failure.domain == "Download" || (failure.domain == NSURLErrorDomain && failure.code == URLError.cannotDecodeContentData.rawValue)) {
                                self.jobs[i].youtubeFallback = true
                            }
                            self.jobs[i].message = PlaybackDebugLog.sanitize(error.localizedDescription)
                            if !NetworkQuality.shared.connected {
                                self.jobs[i].requiresNetwork = true
                                self.jobs[i].status = .queued
                                self.jobs[i].attempts = max(0, self.jobs[i].attempts - 1)
                                self.jobs[i].retryAt = nil
                            } else {
                                self.jobs[i].status = self.jobs[i].attempts < 3 ? .queued : .failed
                                self.jobs[i].retryAt = Date().addingTimeInterval(pow(2, Double(self.jobs[i].attempts)) * 2)
                            }
                            PlaybackDebugLog.shared.record("download failed: \(error)", about: id)
                        }
                    }
                }
                guard self.taskVersions[id] == version else { return }
                self.tasks.removeValue(forKey: id); self.taskVersions[id] = nil
                self.persist(); self.refresh(); self.pump()
            }
        }
    }
    private func transfer(_ job: Job, version: UUID) async throws {
        let progress: DownloadProgressHandler = { [weak self] received, total in
            Task { @MainActor [weak self] in
                guard let self, self.taskVersions[job.id] == version,
                      self.jobs.contains(where: { $0.id == job.id && $0.runID == job.runID && $0.status == .running }) else { return }
                self.activity(for: job.entry)?.update(received: received, total: total)
            }
        }
        let restored = try await backend.restoreTransfer(id: job.runID, progress: progress)
        let payload: String?
        if restored != nil {
            // The bytes already exist; only recreate metadata if an older
            // index did not save it with the job.
            payload = job.resolved == nil ? try await backend.resolve(job.entry, quality: job.quality, youtubeFallback: job.youtubeFallback == true) : nil
        } else {
            // No completed file means a retry needs a fresh, unexpired URL.
            payload = try await backend.resolve(job.entry, quality: job.quality, youtubeFallback: job.youtubeFallback == true)
        }
        try Task.checkCancellation()
        var hit: ResolvedDownload
        if restored != nil, let saved = job.resolved {
            hit = saved
        } else if let payload {
            hit = try JSONDecoder().decode(ResolvedDownload.self, from: Data(payload.utf8))
        } else if let saved = job.resolved {
            hit = saved
        } else {
            throw DownloadError(String(localized: "Download resolved without rendition metadata"))
        }
        if hit.provider.hasPrefix("custom:") { hit.provider = "custom:" + Self.digest(hit.provider) }
        var cached: String?
        if restored == nil, hit.provider == "youtube" {
            cached = await StreamFileCache.shared.completedDownloadPath(videoId: hit.recordingIdentity ?? job.entry.id, requireLossless: hit.lossless == true,
                minimumKbps: max(hit.kbps ?? 0, job.quality == "HIGH" ? 128 : 0), maximumKbps: job.quality == "STANDARD" ? 128 : Int.max)
        }
        if let cached, let metadata = await StreamFileCache.shared.metadata(at: cached) {
            hit.codec = metadata.codec; hit.kbps = metadata.kbps
            hit.lossless = ["FLAC", "ALAC", "PCM", "WAV"].contains(metadata.codec.uppercased())
        }
        let identity = hit.recordingIdentity ?? job.id
        let codec = hit.codec ?? hit.mimeType ?? "unknown"
        let assetId = Self.digest(hit.provider + "|" + identity + "|" + codec + "|\(hit.kbps ?? 0)|\(hit.sampleRate ?? 0)|\(hit.bitDepth ?? 0)|\(hit.lossless ?? false)")
        while transferring.contains(assetId) { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        if var existing = index.assets[assetId], valid(existing) {
            if existing.recordingVerified != true {
                try await backend.verify(path: existing.path, entry: job.entry, provider: hit.provider)
                try Task.checkCancellation()
                existing.recordingVerified = true; index.assets[assetId] = existing
            }
            guard finishJob(job, asset: existing) else { return }
            exportCopy(of: existing, for: job.id)
            persist(); backend.finish(id: job.runID); return
        }
        let lyricLookup = beginLyricLookup(job: job, videoId: hit.youtubeVideoId ?? job.entry.videoId ?? job.entry.id)
        defer { lyricLookup.cancel() }
        transferring.insert(assetId); defer { transferring.remove(assetId) }
        if let i = jobs.firstIndex(where: { $0.id == job.id && $0.runID == job.runID }) {
            var metadata = hit; metadata.url = ""; metadata.headers = nil
            jobs[i].resolved = metadata; persist()
        }
        let path: String
        if let restored { path = restored }
        else if let cached {
            let temporary = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(URL(fileURLWithPath: cached).pathExtension)
            try FileManager.default.copyItem(atPath: cached, toPath: temporary.path); path = temporary.path
        } else {
            path = try await backend.transfer(id: job.runID, url: hit.url, headers: hit.headers ?? [:], progress: progress)
        }
        var retainDownloadedFile = false
        defer {
            let current = jobs.first(where: { $0.id == job.id })
            let keepForRecovery = current?.runID == job.runID && current?.cancelled == false &&
                (retainDownloadedFile || (Task.isCancelled && backend.hasCompletedTransfer(id: job.runID)))
            if path != index.assets[assetId]?.path && !keepForRecovery { discardTemporary(path) }
        }
        try Task.checkCancellation()
        guard jobs.contains(where: { $0.id == job.id && $0.runID == job.runID && $0.status == .running }) else { return }
        activity(for: job.entry)?.phase = .verifying
        do { try await backend.verify(path: path, entry: job.entry, provider: hit.provider) }
        catch {
            if !NetworkQuality.shared.connected { retainDownloadedFile = backend.hasCompletedTransfer(id: job.runID) }
            throw error
        }
        try Task.checkCancellation()
        let artwork = await backend.artwork(for: job.entry)
        try Task.checkCancellation()
        guard jobs.contains(where: { $0.id == job.id && $0.runID == job.runID && $0.status == .running }) else { return }
        let ext = AudioDownloadContainer.fileExtension(at: path) ?? URL(fileURLWithPath: path).pathExtension.downloadNonEmpty ?? "m4a"
        let destination = folder.appendingPathComponent(assetId).appendingPathExtension(ext)
        defer { if index.assets[assetId] == nil { try? FileManager.default.removeItem(at: destination); OfflineArtworkStore.remove(audioPath: destination.path) } }
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(atPath: path, toPath: destination.path)
        copySidecarIfMissing(from: URL(fileURLWithPath: path), to: destination)
        DiskCache.allowLockedPlayback(destination)
        let lyrics = await waitForLyrics(lyricLookup)
        try Task.checkCancellation()
        writeLyricsSidecar(at: destination, plain: lyrics.plain, synced: lyrics.synced)
        let hash = await Task.detached(priority: .utility) {
            _ = writeTrackTagsWithLyrics(path: destination.path, title: job.entry.title, artist: job.entry.artist,
                album: job.entry.albumName ?? "", artwork: artwork.flatMap(OfflineArtworkStore.normalized) ?? Data(),
                plainLyrics: lyrics.plain, syncedLyrics: lyrics.synced)
            return Self.hashFile(destination.path)
        }.value
        try Task.checkCancellation()
        guard jobs.contains(where: { $0.id == job.id && $0.runID == job.runID && $0.status == .running }) else { return }
        guard let hash, let bytes = (try FileManager.default.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber else { throw DownloadError(String(localized: "Incomplete asset")) }
        if let artwork {
            let url = job.entry.thumbnailUrl ?? "embedded:\(job.entry.source)|\(job.entry.id)"
            let headers = LocalArtwork.isReference(url) ? [:] : WebDavBridge.shared.playbackHeaders(fileUrl: url)
            await OfflineArtworkStore.shared.retain(data: artwork, url: url, headers: headers, audioPath: destination.path)
        }
        try Task.checkCancellation()
        guard jobs.contains(where: { $0.id == job.id && $0.runID == job.runID && $0.status == .running }) else { return }
        var savedEntry = job.entry; savedEntry.artworkData = nil
        let asset = Asset(id: assetId, path: destination.path, provider: hit.provider, recordingIdentity: identity, codec: codec,
                          kbps: hit.kbps ?? 0, lossless: hit.lossless ?? false, youtubeVideoId: hit.youtubeVideoId,
                          bytes: bytes.int64Value, sha256: hash, entry: savedEntry, managed: true, sampleRate: hit.sampleRate, bitDepth: hit.bitDepth, quality: job.quality, recordingVerified: true)
        index.assets[assetId] = asset
        guard finishJob(job, asset: asset) else {
            index.assets.removeValue(forKey: assetId)
            return
        }
        persist()
        backend.finish(id: job.runID)
        exportCopy(of: asset, for: job.id)
        PlaybackDebugLog.shared.record("download saved provider=\(hit.provider) codec=\(codec) bytes=\(bytes)", about: job.id)
    }
    private func beginLyricLookup(job: Job, videoId: String) -> LyricLookup {
        let lookup = LyricLookup()
        backend.lookupLyrics(for: job.entry, videoId: videoId) { plain, enhanced in
            lookup.complete(plain: plain, synced: enhanced)
        }
        return lookup
    }

    private func waitForLyrics(_ lookup: LyricLookup) async -> DownloadLyrics {
        return await withTaskCancellationHandler {
            await lookup.wait()
        } onCancel: {
            lookup.cancel()
        }
    }

    private func copySidecarIfMissing(from sourceAudio: URL, to destinationAudio: URL) {
        let source = Self.sidecarURL(for: sourceAudio.path)
        let destination = Self.sidecarURL(for: destinationAudio.path)
        guard FileManager.default.fileExists(atPath: source.path),
              !FileManager.default.fileExists(atPath: destination.path) else { return }
        try? FileManager.default.copyItem(at: source, to: destination)
    }

    private func writeLyricsSidecar(at audio: URL, plain: String?, synced: String?) {
        let sidecar = Self.sidecarURL(for: audio.path)
        let enhanced = synced?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? synced : nil
        if let enhanced {
            try? enhanced.write(to: sidecar, atomically: true, encoding: .utf8)
            return
        }
        guard let plain, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let existing = try? String(contentsOf: sidecar, encoding: .utf8), Self.containsWordTimings(existing) {
            return
        }
        try? plain.write(to: sidecar, atomically: true, encoding: .utf8)
    }

    private static func containsWordTimings(_ text: String) -> Bool {
        text.range(of: #"<\d{1,3}:\d{2}[.:]\d{1,3}>"#, options: .regularExpression) != nil
    }

    /// One file to copy out, with every folder it belongs in.
    private struct ExportItem: Sendable {
        let request: String
        let source: String
        let name: String
        let folders: [URL]
    }

    /// One queue for every export: two playlists that share a song never race
    /// for the same file, and a long playlist copies one song at a time.
    nonisolated private static let exportQueue = DispatchQueue(label: "app.bitchord.download-export", qos: .utility)

    private var exportsDownloads: Bool {
        PlatformSettings.shared.getBoolean(key: "export_downloads", default: false)
    }

    /// Copies a finished download to the shared Music folder: into the folder
    /// of each playlist that holds it, or the root for a song on its own.
    private func exportCopy(of asset: Asset, for request: String) {
        guard exportsDownloads else { return }
        let names = Set(index.owners.values
            .filter { $0.browseId != nil && $0.requests.contains(request) }
            .map { Self.exportFolderName($0.title) })
        let folders = names.isEmpty ? [legacyFolder]
            : names.sorted().map { legacyFolder.appendingPathComponent($0, isDirectory: true) }
        if let item = exportItem(for: request, asset: asset, folders: folders) { Self.export([item]) }
    }

    /// Copies songs that were already saved when they joined a collection.
    /// They never pass through a transfer, so nothing else would export them.
    private func exportSaved(joining owner: Owner, except known: Set<String>) {
        guard exportsDownloads else { return }
        let folder = legacyFolder.appendingPathComponent(Self.exportFolderName(owner.title), isDirectory: true)
        Self.export(owner.requests.compactMap { request in
            guard !known.contains(request), let asset = index.bindings[request].flatMap({ index.assets[$0] }) else { return nil }
            return exportItem(for: request, asset: asset, folders: [folder])
        })
    }

    private func exportItem(for request: String, asset: Asset, folders: [URL]) -> ExportItem? {
        // A file the app does not manage already lives in the Music folder.
        guard asset.managed else { return nil }
        let name = asset.entry.title.replacingOccurrences(of: "/", with: "-")
        return ExportItem(request: request, source: asset.path, name: "\(name)-\(asset.id.prefix(12))", folders: folders)
    }

    nonisolated private static func export(_ items: [ExportItem]) {
        guard !items.isEmpty else { return }
        exportQueue.async {
            let files = FileManager.default
            for item in items where files.fileExists(atPath: item.source) {
                let source = URL(fileURLWithPath: item.source)
                for folder in item.folders {
                    do {
                        try files.createDirectory(at: folder, withIntermediateDirectories: true)
                        let exported = folder.appendingPathComponent(item.name).appendingPathExtension(source.pathExtension)
                        if !files.fileExists(atPath: exported.path) { try files.copyItem(at: source, to: exported) }
                        let lyrics = sidecarURL(for: item.source), exportedLyrics = sidecarURL(for: exported.path)
                        if files.fileExists(atPath: lyrics.path), !files.fileExists(atPath: exportedLyrics.path) {
                            try files.copyItem(at: lyrics, to: exportedLyrics)
                        }
                    } catch {
                        PlaybackDebugLog.shared.record("download export failed; private asset retained: \(error)", about: item.request)
                    }
                }
            }
        }
    }

    private static func exportFolderName(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = trimmed
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        // A leading dot would hide the folder, and a name stops at 255 bytes.
        var name = String(safe.drop(while: { $0 == "." }))
        while name.utf8.count > 200 { name.removeLast() }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Playlist" : name
    }

    @discardableResult private func finishJob(_ job: Job, asset: Asset) -> Bool {
        guard let i = jobs.firstIndex(where: {
            $0.id == job.id && $0.runID == job.runID && $0.status == .running
        }) else { return false }
        index.bindings[job.id] = asset.id
        noteRequestEntry(job.id, job.entry)
        jobs[i].status = .done; jobs[i].message = nil; jobs[i].cancelled = false
        jobs[i].retryAt = nil; jobs[i].requiresNetwork = nil
        refreshDownloadedEntryKeys()
        return true
    }
    private func discardTemporary(_ path: String) { for path in [path, path + ".len", path + ".grow", path + ".complete"] { try? FileManager.default.removeItem(atPath: path) } }
    struct ResolvedDownload: Codable {
        var url: String; var provider: String; var recordingIdentity: String?; var codec: String?; var mimeType: String?
        var kbps: Int?; var sampleRate: Int?; var bitDepth: Int?; var lossless: Bool?; var youtubeVideoId: String?; var headers: [String: String]?
    }
    private struct DownloadError: LocalizedError { let message: String; init(_ message: String) { self.message = message }; var errorDescription: String? { message } }
}
private extension String { var downloadNonEmpty: String? { isEmpty ? nil : self } }

private final class LyricLookup: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<DownloadLyrics, Never>?
    private var result: DownloadLyrics?
    private var completed = false

    func wait() async -> DownloadLyrics {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func complete(plain: String?, synced: String?) {
        let result = DownloadLyrics(plain: plain, synced: synced)
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: result)
    }

    func cancel() { complete(plain: nil, synced: nil) }
}
