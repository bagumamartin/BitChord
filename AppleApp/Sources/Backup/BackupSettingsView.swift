import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Settings → Your Data & Backup → Backup & Restore: a page of its own.
///
/// Upstream's `DriveBackupScreen` is the model — the account, which device
/// this is, the devices in the backup and what the last run did — minus the
/// account, because the transport here is the system's document providers
/// rather than a grant the app holds. What the page answers:
///
/// - **This Device** — the name snapshots are stamped with.
/// - **Automatic Backup** — a folder picked once, written to at most daily
///   when the app becomes active or backgrounds, with the last run's result.
///   The folder can be changed; turning the toggle on without a folder asks
///   for one, and cancelling that picker turns the toggle back off.
/// - **Snapshot** — write one through the save panel (iCloud Drive, Google
///   Drive's file provider, any folder).
/// - **Replay Merge** — add other devices' listening from the backup folder
///   into Replay's totals, or keep Replay local-only. The peer list comes
///   from the merge cache, not from a fresh folder read.
/// - **Device Snapshots** — every snapshot in a picked folder, each previewed
///   before anything is replaced.
/// - **Last Restore** — what the last restore did, and the rollback snapshot
///   kept before it, which puts the previous data back on demand.
struct BackupSettingsView: View {
    @State private var deviceName = BackupSettingsStore.shared.deviceName
    @State private var automaticBackup = BackupSettingsStore.shared.automaticBackupEnabled
    @State private var replayMerge = BackupSettingsStore.shared.replayMergeEnabled
    @State private var exportPresented = false
    @State private var picking = false
    /// What the one importer is asking for. SwiftUI presents only one
    /// `fileImporter` per view, so the folder and the file picker share it.
    @State private var pickTarget = PickTarget.folder
    /// Whether the folder picker was opened by turning the toggle on (as
    /// opposed to the explicit Choose/Change Folder button). Cancelling in
    /// this state turns the toggle back off.
    @State private var folderPickedForToggle = false
    @State private var snapshots: [BackupSnapshotInfo] = []
    @State private var folderName: String?
    @State private var preview: ParsedBackup?
    @State private var previewPresented = false
    @State private var confirmRollback = false
    @State private var note: String?
    @State private var errorNote: String?
    @State private var lastExport: String?
    @State private var lastAutoBackup: String?
    @State private var lastAutoBackupResult: String?
    @State private var lastAutoBackupWasError = false
    @State private var lastRestore: String?
    @State private var rollbackSummary: String?
    @State private var peerDevices: [(deviceId: String, deviceName: String)] = []
    @State private var backupRunning = false

    private enum PickTarget { case folder, file }

    private func pick(_ target: PickTarget, forToggle: Bool = false) {
        folderPickedForToggle = forToggle
        pickTarget = target
        picking = true
    }

    var body: some View {
        Form {
            Section {
                SettingsField("Name", text: $deviceName)
                    .onSubmit { saveDeviceName() }
                    .accessibilityLabel("Device name")
                    .accessibilityHint("The name stamped on snapshots this device creates.")
            } header: {
                Text("This Device")
            } footer: {
                Text("Backups are labeled with this name.")
            }

            Section {
                Toggle("Automatic Backup", isOn: $automaticBackup)
                    .onChange(of: automaticBackup) { _, newValue in
                        BackupSettingsStore.shared.automaticBackupEnabled = newValue
                        if newValue && BackupSettingsStore.shared.folderBookmark == nil {
                            // Turning on with no folder: ask for one. If the
                            // listener cancels, the toggle goes back off (see
                            // the fileImporter handler).
                            pick(.folder, forToggle: true)
                        } else if newValue {
                            // Folder already set — refresh the cache so the
                            // next backup has fresh peer data.
                            refreshMergeCache()
                        }
                    }
                    .accessibilityHint("Writes a backup to the chosen folder at most once a day.")

                if let folderName {
                    LabeledContent("Folder") {
                        Text(folderName)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    Button("Change Folder…") {
                        pick(.folder)
                    }
                    .accessibilityLabel("Change Backup Folder")
                    .accessibilityHint("Picks a different folder for automatic backups.")
                } else {
                    Button("Choose Folder…") {
                        pick(.folder)
                    }
                    .accessibilityLabel("Choose Backup Folder")
                    .accessibilityHint("Picks the folder automatic backups are written to.")
                }

                HStack {
                    Button("Back Up Now") {
                        AutoBackupEngine.runNow()
                        backupRunning = AutoBackupEngine.isRunning
                    }
                    .disabled(BackupSettingsStore.shared.folderBookmark == nil || backupRunning)
                    .accessibilityLabel("Back Up Now")
                    .accessibilityHint("Writes a backup to the chosen folder immediately.")
                    if backupRunning {
                        Spacer()
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Backup in progress")
                    }
                }

                if let lastAutoBackup {
                    Text(lastAutoBackup)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let lastAutoBackupResult {
                    Text(lastAutoBackupResult)
                        .font(.caption)
                        .foregroundStyle(lastAutoBackupWasError ? .red : .secondary)
                }
            } header: {
                Text("Automatic Backup")
            } footer: {
                Text("At most once a day, when BitChord becomes active or goes to the background. The folder can be in iCloud Drive, Google Drive, or anywhere Files can reach. Passwords are never included.")
            }

            Section {
                Toggle("Merge Other Devices", isOn: $replayMerge)
                    .onChange(of: replayMerge) { _, newValue in
                        BackupSettingsStore.shared.replayMergeEnabled = newValue
                        refreshMergeCache()
                        refresh()
                    }
                    .accessibilityHint("Adds other devices' listening from the backup folder into Replay's totals.")
                if replayMerge && !peerDevices.isEmpty {
                    ForEach(peerDevices, id: \.deviceId) { peer in
                        Label(peer.deviceName, systemImage: "rectangle.on.rectangle.angled")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if replayMerge {
                    Text("No other devices found in the backup folder yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Replay Merge")
            } footer: {
                Text("Each device writes its own listening stats to the backup folder. When this is on, Replay shows the combined totals across every device that has backed up there. Turn it off to see only this device's listening.")
            }

            Section {
                Button("Save a Copy…") { exportPresented = true }
                    .accessibilityLabel("Create Snapshot")
                    .accessibilityHint("Opens the save panel to write a backup file.")
                if let lastExport {
                    Text(lastExport)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Manual Snapshot")
            } footer: {
                Text("Saves your settings and listening history as one file, wherever you choose. Passwords are never included.")
            }

            Section {
                if folderName == nil {
                    Button("Choose Folder…") { pick(.folder) }
                        .accessibilityLabel("Choose Backup Folder")
                        .accessibilityHint("Picks a folder to list device snapshots from.")
                }
                Button("Choose File…") { pick(.file) }
                    .accessibilityLabel("Choose Snapshot File")
                    .accessibilityHint("Picks a single snapshot file to preview and restore.")
                if let folderName {
                    Text("Folder: \(folderName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(snapshots) { snapshot in
                    Button { openPreview(snapshot) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(snapshot.deviceName)
                                    .foregroundStyle(.primary)
                                Text(snapshot.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if snapshot.refusal != nil {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            }
                            Image(systemName: "chevron.forward")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(snapshot.deviceName), \(snapshot.subtitle)")
                    .accessibilityHint(snapshot.refusal != nil ? "This snapshot cannot be restored. Tap for details." : "Tap to preview this snapshot.")
                }
                if snapshots.isEmpty && folderName != nil {
                    Text("No backups in this folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Restore")
            } footer: {
                Text("You’ll see what a backup holds before anything changes.")
            }

            if rollbackSummary != nil || lastRestore != nil || errorNote != nil || note != nil {
                Section {
                    if let rollbackSummary {
                        Button("Undo Last Restore…", role: .destructive) { confirmRollback = true }
                            .accessibilityLabel("Roll Back Last Restore")
                            .accessibilityHint("Restores the data from before the last restore.")
                        Text(rollbackSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let lastRestore {
                        Text(lastRestore)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let errorNote {
                        Text(errorNote)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    if let note {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Last Activity")
                }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("Backup & Restore")
        .fileExporter(
            isPresented: $exportPresented,
            // Built when the panel opens, not on every redraw of the page.
            document: exportPresented ? BackupDocument(text: BackupStore.makeSnapshotText()) : nil,
            contentType: .json,
            defaultFilename: BackupStore.suggestedFilename()
        ) { result in
            if case .success = result {
                BackupSettingsStore.shared.recordExport()
                note = String(localized: "Backup saved")
                errorNote = nil
                refresh()
            }
        }
        .fileImporter(
            isPresented: $picking,
            allowedContentTypes: pickTarget == .folder ? [.folder] : [.json],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first else { return pickEnded() }
            switch pickTarget {
            case .folder: useFolder(url)
            case .file: previewFile(url)
            }
        } onCancellation: {
            pickEnded()
        }
        .sheet(isPresented: $previewPresented) {
            if let parsed = preview {
                BackupPreviewSheet(parsed: parsed) { restorePreview() }
            }
        }
        .alert("Undo the last restore?", isPresented: $confirmRollback) {
            Button("Cancel", role: .cancel) {}
            Button("Undo Restore", role: .destructive) { rollBack() }
        } message: {
            Text("Your settings and listening history go back to what they were before it.")
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AutoBackupEngine.didFinishNotification)) { _ in
            // A backup run finished — refresh the status lines and the
            // running indicator.
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: ReplayMerge.didChangeNotification)) { _ in
            // The merge cache updated — refresh the peer list.
            peerDevices = ReplayMerge.cache.peerDevices()
        }
    }

    // MARK: - Actions

    /// The picker closed without a folder. The switch that asked for one goes
    /// back off, so it never reads as on while nothing can be written.
    private func pickEnded() {
        guard folderPickedForToggle else { return }
        folderPickedForToggle = false
        automaticBackup = false
        BackupSettingsStore.shared.automaticBackupEnabled = false
    }

    private func useFolder(_ url: URL) {
        guard BackupStore.rememberFolder(url) else {
            errorNote = String(localized: "BitChord could not keep access to that folder. Choose another one.")
            return pickEnded()
        }
        folderPickedForToggle = false
        note = nil
        errorNote = nil
        refreshMergeCache()
        refresh()
        AutoBackupEngine.scheduleIfDue()
        backupRunning = AutoBackupEngine.isRunning
    }

    private func previewFile(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            errorNote = String(localized: "That file could not be read.")
            return
        }
        do {
            preview = try BackupSnapshotCodec.parse(
                data: data,
                fileSize: (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            )
            previewPresented = true
            errorNote = nil
        } catch {
            errorNote = error.localizedDescription
        }
    }

    private func saveDeviceName() {
        BackupSettingsStore.shared.deviceName = deviceName
        deviceName = BackupSettingsStore.shared.deviceName
    }

    private func openPreview(_ snapshot: BackupSnapshotInfo) {
        guard let parsed = BackupStore.loadPreview(for: snapshot) else {
            errorNote = String(localized: "That snapshot could not be read.")
            return
        }
        preview = parsed
        previewPresented = true
        errorNote = nil
    }

    private func restorePreview() {
        guard let parsed = preview else { return }
        let report = BackupStore.restore(parsed)
        preview = nil
        previewPresented = false
        if let error = report.error {
            errorNote = error
            note = nil
        } else {
            let secrets = report.ignoredSecretKeys.isEmpty
                ? ""
                : " " + String(localized: "\(report.ignoredSecretKeys.count) credential entries were ignored.")
            note = String(localized: "Restored \(report.months) months and \(report.settings) settings from \(report.deviceName). Reopen Settings to see them.") + secrets
            errorNote = nil
        }
        // A restore changes this device's imported baselines — refresh the
        // merge cache so Replay reflects the new state.
        refreshMergeCache()
        refresh()
    }

    private func rollBack() {
        let report = BackupStore.applyRollback()
        if let error = report.error {
            errorNote = error
            note = nil
        } else {
            note = String(localized: "Rolled back \(report.months) months and \(report.settings) settings. Reopen Settings to see them.")
            errorNote = nil
        }
        refreshMergeCache()
        refresh()
    }

    /// Asks the merge cache to re-read the backup folder, off the main thread.
    private func refreshMergeCache() {
        Task.detached(priority: .utility) {
            ReplayMerge.cache.refresh()
        }
    }

    /// Re-reads everything the page shows from the stores, so returning to the
    /// page — or finishing an action — never leaves a stale line behind.
    private func refresh() {
        let store = BackupSettingsStore.shared
        deviceName = store.deviceName
        automaticBackup = store.automaticBackupEnabled
        replayMerge = store.replayMergeEnabled
        backupRunning = AutoBackupEngine.isRunning
        lastExport = store.lastExportAt.map { String(localized: "Last snapshot: \(BackupSnapshotCodec.dateText($0))") }
        lastAutoBackup = store.lastAutoBackupAt.map { String(localized: "Last automatic backup: \(BackupSnapshotCodec.dateText($0))") }
        lastAutoBackupResult = store.lastAutoBackupResult
        lastAutoBackupWasError = store.lastAutoBackupWasError
        lastRestore = store.lastImportSummary
        if errorNote == nil { errorNote = store.lastError }
        rollbackSummary = BackupStore.rollbackSummary()
        peerDevices = ReplayMerge.cache.peerDevices()
        if let folder = BackupStore.rememberedFolder() {
            folderName = folder.lastPathComponent
            Task {
                let found = await Task.detached(priority: .userInitiated) {
                    BackupStore.listSnapshots(in: folder)
                }.value
                // The folder may have been changed while this one was read.
                if folderName == folder.lastPathComponent { snapshots = found }
            }
        } else {
            folderName = nil
            snapshots = []
        }
    }
}

/// The preview sheet: what a picked file holds, and the one button that
/// applies it. Validation happened at parse time, so a file that must not be
/// restored says why here and disables the button rather than failing
/// halfway through an import.
struct BackupPreviewSheet: View {
    let parsed: ParsedBackup
    var onRestore: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirm = false

    /// Explicit because `@Environment` has no default value, so the memberwise
    /// initializer would demand it.
    init(parsed: ParsedBackup, onRestore: @escaping () -> Void) {
        self.parsed = parsed
        self.onRestore = onRestore
    }

    private var preview: BackupPreview { parsed.preview }

    var body: some View {
        NavigationStack {
            Form {
                if let refusal = preview.refusal {
                    Section {
                        Text(refusal)
                            .foregroundStyle(.red)
                    }
                }
                Section("Snapshot") {
                    LabeledContent("Device") { Text(preview.deviceName) }
                    if let exportedAtText = preview.exportedAtText {
                        LabeledContent("Exported") { Text(exportedAtText) }
                    }
                    LabeledContent("Written by") {
                        Text(preview.sourceVersion.isEmpty ? String(localized: "Unknown version") : preview.sourceVersion)
                    }
                    LabeledContent("Format") {
                        Text(preview.isLegacy
                            ? "Legacy backup (v\(preview.schemaVersion))"
                            : "Device snapshot (v\(preview.schemaVersion))")
                    }
                    if let size = BackupSnapshotCodec.sizeText(preview.fileSizeBytes) {
                        LabeledContent("File size") { Text(size) }
                    }
                }
                Section("Settings") {
                    LabeledContent("Preferences") { Text("\(preview.settingsCount)") }
                    if !preview.ignoredSecretKeys.isEmpty {
                        LabeledContent("Credentials ignored") {
                            Text("\(preview.ignoredSecretKeys.count)")
                        }
                    }
                }
                Section("Listening") {
                    if let monthCount = preview.monthCount {
                        LabeledContent("Months") { Text("\(monthCount)") }
                        if let first = preview.firstMonth, let last = preview.lastMonth {
                            LabeledContent("Range") { Text("\(first) – \(last)") }
                        }
                        if let ms = preview.totalListeningMs {
                            LabeledContent("Listening time") {
                                Text(BackupSnapshotCodec.durationText(ms))
                            }
                        }
                    } else {
                        Text("No listening history in this file")
                            .foregroundStyle(.secondary)
                    }
                }
                if !preview.warnings.isEmpty {
                    Section("Notes") {
                        ForEach(preview.warnings, id: \.self) { warning in
                            Text(warning)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Preview")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Restore", role: .destructive) { confirm = true }
                        .disabled(preview.refusal != nil)
                }
            }
            .alert("Replace this device's data?", isPresented: $confirm) {
                Button("Cancel", role: .cancel) {}
                Button("Restore", role: .destructive) {
                    dismiss()
                    onRestore()
                }
            } message: {
                Text("The backup replaces your settings and listening history. You can undo this afterward.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }
}
