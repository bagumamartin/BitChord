import Foundation
import Synchronization
#if os(iOS)
import UIKit
#endif

/// Automatic backup to a folder the listener picked once.
///
/// Upstream schedules a WorkManager job that syncs to Google Drive daily. This
/// port has no account and no server: the listener picks a folder once (iCloud
/// Drive, Google Drive's file provider, any Files/Finder location), the app
/// keeps a security-scoped bookmark for it, and a snapshot is written there at
/// most once a day when the app becomes active or goes to the background. The
/// folder's own provider handles getting the bytes to wherever they live — the
/// app never talks to iCloud or Google directly.
///
/// Snapshot building runs on the main actor briefly (it reads `@MainActor`
/// settings stores — fast, in-memory JSON encoding). All file I/O — writes,
/// pruning, provider coordination — runs in a `Task.detached` at utility QoS,
/// never blocking launch, playback, or the UI.
///
/// On iOS the detached work is wrapped in `UIApplication.beginBackgroundTask`
/// with an expiration handler, so the system does not suspend the process
/// mid-write when the app backgrounds. The task ends when the write completes
/// or the system's deadline expires, whichever comes first.
///
/// After a successful backup the Replay merge cache is refreshed (off the
/// main thread) so the new stats file is picked up immediately, and a change
/// notification lets an open Replay update.
///
/// The scene-phase hook lives in `BitChordApp`'s `onChange(of: scenePhase)`
/// block, which calls `AutoBackupEngine.scheduleIfDue()` on every activation
/// and backgrounding.
enum AutoBackupEngine {

    /// How often an automatic backup runs. Upstream's `DAILY` is 24h; we use
    /// 20h so a daily rhythm survives timezone changes and daylight-saving
    /// shifts without occasionally skipping a day.
    static let minimumInterval: TimeInterval = 20 * 3600

    /// Whether a run is already in flight. The scene phase can fire
    /// active → background → active in quick succession; without this each
    /// transition would start its own run. Uses `ManagedCriticalState` from
    /// the Synchronization framework (async-safe) rather than `NSLock`.
    private static let running = Mutex(false)

    // MARK: - Public API

    /// Starts a run if one is due and none is already running. Called from
    /// `BitChordApp`'s `onChange(of: scenePhase)` on every activation and
    /// backgrounding. No-op when automatic backup is off, no folder is
    /// remembered, or the last run was less than `minimumInterval` ago.
    @MainActor
    static func scheduleIfDue() {
        let store = BackupSettingsStore.shared
        guard store.automaticBackupEnabled else { return }
        guard store.folderBookmark != nil else { return }
        if let last = store.lastAutoBackupAt,
           Date().timeIntervalSince(last) < minimumInterval {
            return
        }
        beginRun()
    }

    /// Runs a backup now, regardless of when the last one was. Used by the
    /// "Back Up Now" button. Returns immediately; the result lands in
    /// `BackupSettingsStore` and a `.autoBackupDidFinish` notification is
    /// posted so the settings page can refresh.
    @MainActor
    static func runNow() {
        beginRun()
    }

    /// Notification posted when an automatic backup run finishes (success or
    /// failure), so the settings page can refresh its status lines.
    static let didFinishNotification = Notification.Name("app.bitchord.autoBackupDidFinish")

    /// Whether a backup is currently running, for the settings page's
    /// progress indicator.
    @MainActor
    static var isRunning: Bool {
        running.withLock { $0 }
    }

    @MainActor
    private static func beginRun() {
        let alreadyRunning = running.withLock { flag in
            if flag { return true }
            flag = true
            return false
        }
        guard !alreadyRunning else { return }

        // iOS: hold a background task so the system does not suspend the
        // process mid-write when the app backgrounds. The expiration handler
        // fires when the deadline approaches; the task is ended either way in
        // the defer below.
        #if os(iOS)
        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "BitChordAutoBackup") {
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
                backgroundTaskID = .invalid
            }
        }
        #endif

        Task {
            defer {
                running.withLock { $0 = false }
                #if os(iOS)
                if backgroundTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTaskID)
                }
                #endif
                NotificationCenter.default.post(name: didFinishNotification, object: nil)
            }
            await performBackup()
        }
    }

    // MARK: - The run itself

    /// One automatic backup. Builds the snapshot on the main actor, then does
    /// all file I/O detached at utility QoS. Every failure mode lands in
    /// `lastAutoBackupResult` as a human-readable line.
    @MainActor
    private static func performBackup() async {
        let store = BackupSettingsStore.shared

        // Resolve the bookmark. A stale bookmark is recreated by
        // `BackupStore.rememberedFolder()`; only a genuinely unresolvable
        // one comes back nil here.
        guard let folder = BackupStore.rememberedFolder() else {
            store.recordAutoBackupResult(
                String(localized: "The backup folder is no longer available. Choose it again in Backup & Restore."),
                isError: true
            )
            return
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            store.recordAutoBackupResult(
                String(localized: "The backup folder no longer exists. Choose a new one in Backup & Restore."),
                isError: true
            )
            return
        }

        // Build the snapshot on the main actor — it reads AppSettings and
        // BackupSettingsStore, both @MainActor. Fast: JSON encoding of
        // settings and listening month keys, no file I/O.
        let text = BackupStore.makeSnapshotText()
        let deviceId = store.deviceId
        let deviceName = store.deviceName

        // Gather the data for the Replay stats file on the main actor too:
        // the local months and this device's imported baselines.
        let localMonths = ListeningStore.shared.exportMonths()
        let imported = ReplayMerge.importedBaselines

        // All file I/O below runs detached at utility QoS.
        let outcome = await Task.detached(priority: .utility) { () -> AutoBackupOutcome in
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }

            guard let data = text.data(using: .utf8) else {
                return .failure(String(localized: "The backup could not be encoded."))
            }

            let filename = AutoBackupNaming.filename(deviceId: deviceId)
            let destination = folder.appendingPathComponent(filename)

            do {
                try writeAtomically(data: data, to: destination)
            } catch {
                return .failure(describe(error: error))
            }

            // Prune this device's older snapshots, keeping the newest N. Only
            // files that parse as BitChord backups carrying this device's id
            // are touched — another device's snapshots, and files this app
            // never wrote, are left alone.
            pruneOldSnapshots(in: folder, deviceId: deviceId)

            // Write this device's Replay stats for cross-device merging. One
            // file per device, overwritten each run — never another device's.
            // The stats file carries only device info, listening and imported
            // baselines — never prefs. A failure here is reported, not
            // swallowed: the snapshot succeeded but the merge source did not,
            // and the listener should know.
            if let statsError = ReplayMerge.writeOwnStats(
                into: folder,
                deviceId: deviceId,
                deviceName: deviceName,
                months: localMonths,
                imported: imported
            ) {
                return .failure(String(localized: "Backup saved, but Replay stats could not be written: \(statsError)"))
            }

            return .success
        }.value

        switch outcome {
        case .success:
            store.recordAutoBackupSuccess()
            // Refresh the merge cache off the main thread so the new stats
            // file is picked up immediately.
            Task.detached(priority: .utility) {
                ReplayMerge.cache.refresh()
            }
        case .failure(let message):
            store.recordAutoBackupResult(message, isError: true)
        }
    }

    // MARK: - Atomic write via NSFileCoordinator

    /// Writes `data` to `destination` atomically, coordinated through
    /// `NSFileCoordinator` so a file provider (iCloud Drive, Google Drive)
    /// sees a complete file appear rather than a half-written one.
    ///
    /// Uses `Data.write(options: .atomic)` at the coordinated URL: the system
    /// writes to its own temporary file and renames. There is no
    /// remove-then-move window where the only copy could be lost, and no
    /// visible `.tmp` file for cloud providers to sync.
    private static func writeAtomically(data: Data, to destination: URL) throws {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var writeError: Error?
        coordinator.coordinate(
            writingItemAt: destination,
            options: .forMerging,
            error: &coordinatorError
        ) { coordinatedURL in
            do {
                try data.write(to: coordinatedURL, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let writeError { throw writeError }
        if let coordinatorError { throw coordinatorError }
    }

    // MARK: - Pruning

    /// Removes this device's older automatic backups beyond the keep count.
    ///
    /// A file is pruned only when all three hold: the name matches the
    /// auto-backup pattern, the file parses as a BitChord snapshot, and the
    /// device record inside carries this device's id. A hand-placed file,
    /// another device's snapshot, or a corrupt file that will not parse is
    /// never touched. iCloud placeholders that have not downloaded are
    /// skipped (and a download requested) rather than read.
    private static func pruneOldSnapshots(in folder: URL, deviceId: String) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [
                .contentModificationDateKey,
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey
            ],
            options: [.skipsHiddenFiles]
        ) else { return }

        var mine: [(url: URL, date: Date)] = []
        for url in urls {
            let name = url.lastPathComponent
            guard AutoBackupNaming.isAutoBackupFilename(name) else { continue }

            // iCloud placeholder not yet downloaded: request the download and
            // skip for this pass. The next run will consider it.
            if let values = try? url.resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey
            ]),
               values.isUbiquitousItem == true,
               values.ubiquitousItemDownloadingStatus != .current {
                ReplayMerge.requestDownload(of: url)
                continue
            }

            guard let data = try? coordinatedRead(of: url),
                  let parsed = try? BackupSnapshotCodec.parse(data: data),
                  parsed.preview.deviceId == deviceId else { continue }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? parsed.preview.exportedAt
                ?? .distantPast
            mine.append((url, date))
        }

        guard mine.count > AutoBackupNaming.keptSnapshotsPerDevice else { return }
        let sorted = mine.sorted { $0.date > $1.date }
        for entry in sorted.dropFirst(AutoBackupNaming.keptSnapshotsPerDevice) {
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var error: NSError?
            coordinator.coordinate(
                writingItemAt: entry.url,
                options: .forDeleting,
                error: &error
            ) { coordinatedURL in
                try? FileManager.default.removeItem(at: coordinatedURL)
            }
        }
    }

    // MARK: - Coordinated read

    /// Reads a file through `NSFileCoordinator`, which triggers the download
    /// of an iCloud placeholder before the bytes are returned. Throws when
    /// the file cannot be read.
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

    // MARK: - Error description

    /// Turns a write failure into a line the listener can act on. The cases
    /// that need different advice are a full disk and a provider that will
    /// not accept writes (signed out, offline, permission revoke).
    private static func describe(error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC) {
            return String(localized: "The backup disk is full. Free some space and the next automatic backup will retry.")
        }
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileWriteNoPermissionError:
                return String(localized: "The backup folder refused the write. Check that the folder is still shared with BitChord.")
            case NSFileWriteFileExistsError:
                return String(localized: "A file with the same name already exists in the backup folder.")
            default:
                break
            }
        }
        return String(localized: "The automatic backup failed: \(error.localizedDescription)")
    }
}

/// The result of one automatic backup run, passed back from the detached
/// file-I/O task to the main actor.
private enum AutoBackupOutcome {
    case success
    case failure(String)
}
