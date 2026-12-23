import Foundation
#if os(iOS)
import UIKit
#endif

/// The backup engine: snapshot writing, folder listing, restore and rollback.
///
/// Upstream keeps this in `DriveBackup`/`ReplaySync` against Google Drive's
/// API with an OAuth grant the app holds itself. This port goes through Apple's
/// document providers instead — the system save and open panels — so there is
/// no account to connect, no token to keep and no background schedule: the
/// listener picks the destination (iCloud Drive, Google Drive's file provider,
/// a folder) each time, and the app holds no grant beyond the one document or
/// folder picked. What is kept from upstream is the shape of the data: a
/// device record inside every snapshot, a folder of snapshots listing every
/// device's backups, a preview before anything is replaced, and a rollback
/// snapshot taken before a restore so a migration can be undone.
///
/// Limits, deliberately: no automatic sync, no per-month partitions and no
/// merging of other devices' listening into Replay (upstream's peer model has
/// no meaning without a server both devices can reach), and a restore never
/// adopts the snapshot's device identity — there is no partition here to take
/// over, so the id in the file is provenance only.
@MainActor
enum BackupStore {

    // MARK: - This device

    /// The name a snapshot is stamped with until the listener changes it.
    static func defaultDeviceName() -> String {
        #if os(iOS)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "This Mac"
        #endif
    }

    /// Builds the v2 snapshot text for this device as it is right now.
    ///
    /// Pure: recording that an export happened belongs to the caller, so
    /// merely rendering the save button does not mark one as taken.
    static func makeSnapshotText() -> String {
        let store = BackupSettingsStore.shared
        let prefs = BackupSecrets.strip(BitChordBackup.prefsObject()).kept
        let listeningObject = ListeningStore.shared.exportJSON()
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()
        let monthKeys = ((listeningObject as? [String: Any])?["months"] as? [[String: Any]])
            .map { $0.compactMap { $0["month"] as? String }.sorted() } ?? []
        let device: [String: Any] = [
            "deviceId": store.deviceId,
            "name": store.deviceName,
            "updatedAt": Date().timeIntervalSince1970 * 1000,
            "versionName": versionName(),
            "months": monthKeys,
        ]
        var obj: [String: Any] = [
            "app": BackupSnapshotCodec.appTag,
            "version": BackupSnapshotCodec.schemaVersion,
            "kind": BackupSnapshotCodec.kindTag,
            "device": device,
            "exportedAt": BackupSnapshotCodec.iso8601.string(from: Date()),
            "prefs": prefs,
            "listening": listeningObject,
        ]
        // Carry this device's imported baselines so a restore on another
        // device can resolve chains of restores without double-counting.
        let imported = ReplayMerge.importedBaselines
        if !imported.isEmpty,
           let importedData = try? JSONEncoder().encode(imported),
           let importedObj = try? JSONSerialization.jsonObject(with: importedData) {
            obj["imported"] = importedObj
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    /// A dated filename so successive snapshots do not collide, named after
    /// the device so a shared folder says whose file is whose. The formatter
    /// uses a fixed POSIX locale and Gregorian calendar so filenames sort
    /// identically on every device regardless of region.
    static func suggestedFilename() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        let name = BackupSettingsStore.shared.deviceName
            .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        let stub = name.isEmpty ? "device" : name
        return "bitchord-backup-\(stub)-\(formatter.string(from: Date())).json"
    }

    private static func versionName() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    // MARK: - The backup folder

    /// Remembers a picked folder as a security-scoped bookmark, so the
    /// snapshots list can be rebuilt when the page reopens without asking
    /// again. The bookmark is the only persistence of the folder; the app
    /// never keeps a path it could not re-derive.
    @discardableResult
    static func rememberFolder(_ url: URL) -> Bool {
        // A picked folder only yields a bookmark while access to it is open.
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = []
        #endif
        guard let bookmark = try? url.bookmarkData(
            options: options, includingResourceValuesForKeys: nil, relativeTo: nil
        ) else { return false }
        BackupSettingsStore.shared.folderBookmark = bookmark
        return true
    }

    /// Resolves the remembered folder bookmark, recreating it when stale.
    ///
    /// A stale bookmark (`isDataStale`) means the system wants it refreshed —
    /// the folder moved or the provider re-synced. If the URL still resolves,
    /// we start access, save a fresh bookmark, and return the URL rather than
    /// treating the folder as missing. Only a genuinely unresolvable bookmark
    /// returns nil.
    static func rememberedFolder() -> URL? {
        guard let bookmark = BackupSettingsStore.shared.folderBookmark else { return nil }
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
                BackupSettingsStore.shared.folderBookmark = fresh
            }
        }
        return url
    }

    /// Every BitChord snapshot in a picked folder, newest first. Files that
    /// are not BitChord backups are skipped rather than listed as broken.
    /// Reads every file, so call it off the main thread.
    nonisolated static func listSnapshots(in folder: URL) -> [BackupSnapshotInfo] {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [BackupSnapshotInfo] = []
        for url in urls where url.pathExtension.lowercased() == "json" {
            guard let data = try? Data(contentsOf: url),
                  let parsed = try? BackupSnapshotCodec.parse(data: data, fileSize: sizeOf(url)) else {
                continue
            }
            let p = parsed.preview
            out.append(BackupSnapshotInfo(
                fileURL: url,
                fileName: url.lastPathComponent,
                deviceName: p.deviceName,
                exportedAt: p.exportedAt,
                exportedAtText: p.exportedAtText,
                schemaVersion: p.schemaVersion,
                isLegacy: p.isLegacy,
                monthCount: p.monthCount,
                settingsCount: p.settingsCount,
                sizeBytes: p.fileSizeBytes,
                refusal: p.refusal
            ))
        }
        return out.sorted { ($0.exportedAt ?? .distantPast) > ($1.exportedAt ?? .distantPast) }
    }

    /// Reads and parses one listed snapshot for the preview sheet. The folder
    /// is re-scoped for the read: a security-scoped URL only yields its bytes
    /// while access is active.
    static func loadPreview(for info: BackupSnapshotInfo) -> ParsedBackup? {
        guard let folder = rememberedFolder() else { return nil }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: info.fileURL) else { return nil }
        return try? BackupSnapshotCodec.parse(data: data, fileSize: info.sizeBytes)
    }

    nonisolated private static func sizeOf(_ url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    // MARK: - Restore

    /// Applies a parsed backup, keeping a rollback snapshot of the current
    /// data first. Nothing is applied when the rollback cannot be written — a
    /// restore that cannot be undone is not started.
    ///
    /// When the snapshot comes from a different device, the exact imported
    /// months are recorded as a baseline under that device's id (see
    /// `ReplayMergeCore`). This is what prevents double-counting: the local
    /// store now holds a copy of the source's plays, and the baseline lets
    /// the merge subtract them when the source's own file is also counted.
    /// A restore of this device's own id clears any existing baseline for it.
    static func restore(_ parsed: ParsedBackup) -> BackupRestoreReport {
        if let refusal = parsed.preview.refusal {
            return BackupRestoreReport(error: refusal)
        }
        do {
            try captureRollback()
        } catch {
            let message = String(localized: "Couldn't keep a rollback snapshot, so nothing was changed. \(error.localizedDescription)")
            BackupSettingsStore.shared.recordError(message)
            return BackupRestoreReport(error: message)
        }
        let myDeviceId = BackupSettingsStore.shared.deviceId
        switch parsed.kind {
        case .snapshot:
            if let listening = parsed.listeningData {
                ListeningStore.shared.importJSON(listening)
            }
            let removed = parsed.prefs.isEmpty ? [] : BitChordBackup.applyPrefs(parsed.prefs)
            let applied = parsed.prefs.count - removed.count

            // Only when listening was replaced: a settings-only file leaves
            // the store, and what it was restored from, as they were.
            if parsed.listeningData != nil {
                ReplayMerge.recordRestore(
                    sourceDeviceId: parsed.preview.deviceId,
                    ownDeviceId: myDeviceId,
                    months: parsed.months,
                    sourceImported: parsed.imported
                )
            }

            BackupSettingsStore.shared.recordImport(
                deviceName: parsed.preview.deviceName,
                months: parsed.months.count,
                settings: applied,
                sourceVersion: parsed.preview.sourceVersion
            )
            return BackupRestoreReport(
                months: parsed.months.count,
                settings: applied,
                deviceName: parsed.preview.deviceName,
                sourceVersion: parsed.preview.sourceVersion,
                ignoredSecretKeys: removed
            )
        case .legacy:
            BitChordBackup.importText(parsed.rawText)
            if !parsed.months.isEmpty { ReplayMerge.replaceAllBaselines([:]) }
            BackupSettingsStore.shared.recordImport(
                deviceName: parsed.preview.deviceName,
                months: parsed.months.count,
                settings: parsed.preview.settingsCount,
                sourceVersion: parsed.preview.sourceVersion
            )
            return BackupRestoreReport(
                months: parsed.months.count,
                settings: parsed.preview.settingsCount,
                deviceName: parsed.preview.deviceName,
                sourceVersion: parsed.preview.sourceVersion
            )
        }
    }

    // MARK: - Rollback

    /// Where the rollback snapshot lives: this device's own storage, never the
    /// picked folder, so a restore cannot destroy its own way back.
    private static var backupDirectory: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("BitChord/Backup", isDirectory: true)
    }

    private static var rollbackURL: URL {
        backupDirectory.appendingPathComponent("rollback.json")
    }

    /// Writes the current state as a snapshot of this device to the rollback
    /// slot, atomically. The snapshot includes this device's imported
    /// baselines, so a rollback restores them along with the listening and
    /// settings.
    static func captureRollback() throws {
        let dir = backupDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destination = rollbackURL
        guard let data = makeSnapshotText().data(using: .utf8) else {
            throw BackupError.unreadable
        }
        // Data.write(.atomic) writes to a system temp file and renames — no
        // remove-then-move window where the only rollback copy could be lost.
        try data.write(to: destination, options: .atomic)
    }

    static var hasRollback: Bool {
        FileManager.default.fileExists(atPath: rollbackURL.path)
    }

    /// One line describing what the rollback slot holds, for the settings page.
    static func rollbackSummary() -> String? {
        guard hasRollback,
              let data = try? Data(contentsOf: rollbackURL),
              let parsed = try? BackupSnapshotCodec.parse(data: data) else { return nil }
        let p = parsed.preview
        let when = p.exportedAt.map { BackupSnapshotCodec.dateText($0) } ?? p.exportedAtText ?? String(localized: "an earlier time")
        let months = p.monthCount.map { String(localized: "\($0) months") } ?? String(localized: "no listening")
        let settings = String(localized: "\(p.settingsCount) settings")
        return [String(localized: "Snapshot of \(p.deviceName) from \(when)"), months, settings].joined(separator: " · ")
    }

    /// Puts the rollback snapshot back and discards it: one level of undo,
    /// which is what "roll back the last restore" promises. The imported
    /// baselines captured in the rollback snapshot are restored too, so the
    /// merge returns to its pre-restore state.
    static func applyRollback() -> BackupRestoreReport {
        guard let data = try? Data(contentsOf: rollbackURL),
              let parsed = try? BackupSnapshotCodec.parse(data: data),
              parsed.preview.refusal == nil else {
            let message = String(localized: "The rollback snapshot could not be read; nothing was changed.")
            BackupSettingsStore.shared.recordError(message)
            return BackupRestoreReport(error: message)
        }
        if let listening = parsed.listeningData {
            ListeningStore.shared.importJSON(listening)
        }
        let removed = parsed.prefs.isEmpty ? [] : BitChordBackup.applyPrefs(parsed.prefs)

        // Restore the imported baselines from the rollback snapshot. The
        // rollback was captured before the restore, so its `imported` map is
        // the pre-restore state.
        ReplayMerge.replaceAllBaselines(parsed.imported)

        try? FileManager.default.removeItem(at: rollbackURL)
        BackupSettingsStore.shared.recordRollback()
        return BackupRestoreReport(
            months: parsed.months.count,
            settings: parsed.prefs.count - removed.count,
            deviceName: parsed.preview.deviceName,
            sourceVersion: parsed.preview.sourceVersion,
            ignoredSecretKeys: removed
        )
    }
}

/// One snapshot found in a picked folder, for the list on the settings page.
struct BackupSnapshotInfo: Identifiable {
    var fileURL: URL
    var fileName: String
    var deviceName: String
    var exportedAt: Date?
    var exportedAtText: String?
    var schemaVersion: Int
    var isLegacy: Bool
    var monthCount: Int?
    var settingsCount: Int
    var sizeBytes: Int?
    var refusal: String?

    var id: URL { fileURL }

    /// The row's second line, skipping what the file does not say.
    var subtitle: String {
        var parts: [String] = []
        if let exportedAt { parts.append(BackupSnapshotCodec.dateText(exportedAt)) }
        else if let exportedAtText { parts.append(exportedAtText) }
        if let monthCount { parts.append(String(localized: "\(monthCount) months")) }
        parts.append(String(localized: "\(settingsCount) settings"))
        if let size = BackupSnapshotCodec.sizeText(sizeBytes) { parts.append(size) }
        if isLegacy { parts.append(String(localized: "legacy")) }
        return parts.joined(separator: " · ")
    }
}

/// What a restore or rollback turned out to do, for the line shown afterwards.
struct BackupRestoreReport {
    var months: Int = 0
    var settings: Int = 0
    var deviceName: String = ""
    var sourceVersion: String = ""
    var ignoredSecretKeys: [String] = []
    var error: String?
}

/// The backup's own settings, kept outside `AppSettings` on purpose.
///
/// Upstream gives Drive backup its own preference file because a restore
/// replaces `AppSettings` wholesale and must not also reset which device this
/// install is or when it last synced. The same guarantee here comes from the
/// keys living outside every list `exportPrefsJson` reads and `importPrefsJson`
/// writes: a restore cannot touch them, and a snapshot never carries them.
/// They stay in the standard defaults under a `backup.` prefix rather than a
/// suite of their own, because a suite name that is not an app group does not
/// persist on iOS — the prefix buys the same separation without an entitlement.
@MainActor
final class BackupSettingsStore {
    static let shared = BackupSettingsStore()

    private let defaults = UserDefaults.standard

    private init() {}

    private enum Keys {
        static let deviceName = "backup.deviceName"
        static let deviceId = "backup.deviceId"
        static let lastExportAt = "backup.lastExportAt"
        static let lastImportAt = "backup.lastImportAt"
        static let lastImportSummary = "backup.lastImportSummary"
        static let lastRollbackAt = "backup.lastRollbackAt"
        static let lastError = "backup.lastError"
        static let folderBookmark = "backup.folderBookmark"
        static let automaticBackupEnabled = "backup.automaticBackupEnabled"
        static let lastAutoBackupAt = "backup.lastAutoBackupAt"
        static let lastAutoBackupResult = "backup.lastAutoBackupResult"
        static let lastAutoBackupWasError = "backup.lastAutoBackupWasError"
        static let replayMergeEnabled = "backup.replayMergeEnabled"
    }

    /// What this device's snapshots are stamped with. 60 characters, upstream's
    /// rename limit.
    var deviceName: String {
        get { defaults.string(forKey: Keys.deviceName) ?? BackupStore.defaultDeviceName() }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)
            // An empty name is not saved: the field reverts to the default on
            // the next read rather than stamping snapshots with a blank.
            guard !trimmed.isEmpty else { return }
            defaults.set(String(trimmed), forKey: Keys.deviceName)
        }
    }

    /// This install's backup identity, minted once. Never adopted from a
    /// snapshot and never written into one as a claim — see `BackupStore`.
    var deviceId: String {
        if let existing = defaults.string(forKey: Keys.deviceId), !existing.isEmpty {
            return existing
        }
        let minted = UUID().uuidString
        defaults.set(minted, forKey: Keys.deviceId)
        return minted
    }

    var lastExportAt: Date? {
        let value = defaults.double(forKey: Keys.lastExportAt)
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }

    var lastImportSummary: String? {
        defaults.string(forKey: Keys.lastImportSummary)
    }

    var lastRollbackAt: Date? {
        let value = defaults.double(forKey: Keys.lastRollbackAt)
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }

    var lastError: String? {
        defaults.string(forKey: Keys.lastError)
    }

    var folderBookmark: Data? {
        get { defaults.data(forKey: Keys.folderBookmark) }
        set { defaults.set(newValue, forKey: Keys.folderBookmark) }
    }

    // MARK: - Automatic backup

    /// Whether the app writes a snapshot to the remembered folder at most
    /// daily when it becomes active or backgrounds. Off by default — the
    /// listener opts in after picking a folder.
    var automaticBackupEnabled: Bool {
        get { defaults.bool(forKey: Keys.automaticBackupEnabled) }
        set { defaults.set(newValue, forKey: Keys.automaticBackupEnabled) }
    }

    var lastAutoBackupAt: Date? {
        let value = defaults.double(forKey: Keys.lastAutoBackupAt)
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }

    /// The outcome of the last automatic run — a success line or the reason
    /// it failed — shown on the settings page until the next run replaces it.
    var lastAutoBackupResult: String? {
        defaults.string(forKey: Keys.lastAutoBackupResult)
    }

    /// Whether the last automatic run failed. Stored explicitly rather than
    /// derived from `lastAutoBackupAt == nil`: an error after an earlier
    /// success must still show as an error, and deriving it from the
    /// timestamp would hide that.
    var lastAutoBackupWasError: Bool {
        defaults.bool(forKey: Keys.lastAutoBackupWasError)
    }

    func recordAutoBackupSuccess() {
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastAutoBackupAt)
        defaults.set(
            String(localized: "Backed up \(BackupSnapshotCodec.dateText(Date()))"),
            forKey: Keys.lastAutoBackupResult
        )
        defaults.set(false, forKey: Keys.lastAutoBackupWasError)
        defaults.removeObject(forKey: Keys.lastError)
    }

    func recordAutoBackupResult(_ message: String, isError: Bool) {
        defaults.set(message, forKey: Keys.lastAutoBackupResult)
        defaults.set(isError, forKey: Keys.lastAutoBackupWasError)
        if !isError {
            defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastAutoBackupAt)
        }
    }

    // MARK: - Replay merge

    /// Whether Replay adds other devices' listening from the backup folder
    /// into its totals. Off returns Replay to local-only figures. Read
    /// directly from `UserDefaults` by `ReplayMerge` (nonisolated) under the
    /// same key.
    var replayMergeEnabled: Bool {
        get { defaults.bool(forKey: Keys.replayMergeEnabled) }
        set { defaults.set(newValue, forKey: Keys.replayMergeEnabled) }
    }

    func recordExport() {
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastExportAt)
        defaults.removeObject(forKey: Keys.lastError)
    }

    func recordImport(deviceName: String, months: Int, settings: Int, sourceVersion: String) {
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastImportAt)
        let from = sourceVersion.isEmpty ? deviceName : String(localized: "\(deviceName) (written by \(sourceVersion))")
        defaults.set(
            [String(localized: "Last restore: \(BackupSnapshotCodec.dateText(Date())) from \(from)"),
             String(localized: "\(months) months"), String(localized: "\(settings) settings")].joined(separator: " · "),
            forKey: Keys.lastImportSummary
        )
        defaults.removeObject(forKey: Keys.lastError)
    }

    func recordRollback() {
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastRollbackAt)
        defaults.set(String(localized: "Rolled back: \(BackupSnapshotCodec.dateText(Date()))"), forKey: Keys.lastImportSummary)
        defaults.removeObject(forKey: Keys.lastError)
    }

    func recordError(_ message: String) {
        defaults.set(message, forKey: Keys.lastError)
    }
}
