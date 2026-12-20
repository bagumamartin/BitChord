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
/// - **Snapshot** — write one through the save panel (iCloud Drive, Google
///   Drive's file provider, any folder).
/// - **Device Snapshots** — every snapshot in a picked folder, each previewed
///   before anything is replaced.
/// - **Last Restore** — what the last restore did, and the rollback snapshot
///   kept before it, which puts the previous data back on demand.
struct BackupSettingsView: View {
    @State private var deviceName = BackupSettingsStore.shared.deviceName
    @State private var exportPresented = false
    @State private var pickingFolder = false
    @State private var pickingFile = false
    @State private var snapshots: [BackupSnapshotInfo] = []
    @State private var folderName: String?
    @State private var preview: ParsedBackup?
    @State private var previewPresented = false
    @State private var confirmRollback = false
    @State private var note: String?
    @State private var errorNote: String?
    @State private var lastExport: String?
    @State private var lastRestore: String?
    @State private var rollbackSummary: String?

    var body: some View {
        Form {
            Section {
                TextField("Device name", text: $deviceName)
                    .onSubmit { saveDeviceName() }
                    .accessibilityLabel("Device name")
                    .accessibilityHint("The name stamped on snapshots this device creates.")
                LabeledContent("Device ID") {
                    Text(String(BackupSettingsStore.shared.deviceId.prefix(8)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Device ID")
            } header: {
                Text("This Device")
            } footer: {
                Text("Snapshots record this name so a backup folder shows which device each file came from. The ID is this install's own; a restore never adopts one from a file.")
            }

            Section {
                Button("Create Snapshot…") { exportPresented = true }
                    .accessibilityLabel("Create Snapshot")
                    .accessibilityHint("Opens the save panel to write a backup file.")
                if let lastExport {
                    Text(lastExport)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Snapshot")
            } footer: {
                Text("The save panel lists every document provider on this device — iCloud Drive, Google Drive when its app is installed, USB drives, local folders. Settings and listening history go in one JSON file; credentials never do.")
            }

            Section {
                Button("Choose Backup Folder…") { pickingFolder = true }
                    .accessibilityLabel("Choose Backup Folder")
                    .accessibilityHint("Picks a folder to list device snapshots from.")
                Button("Choose Snapshot File…") { pickingFile = true }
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
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(snapshot.deviceName), \(snapshot.subtitle)")
                    .accessibilityHint(snapshot.refusal != nil ? "This snapshot cannot be restored. Tap for details." : "Tap to preview this snapshot.")
                }
                if snapshots.isEmpty && folderName != nil {
                    Text("No BitChord snapshots in this folder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Device Snapshots")
            } footer: {
                Text("A folder of snapshots — BitChord in iCloud Drive or Google Drive, say — lists every device's backups. Pick one to preview it; nothing on this device changes until a restore is confirmed.")
            }

            Section {
                if let rollbackSummary {
                    Button("Roll Back Last Restore…", role: .destructive) { confirmRollback = true }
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
                Text("Last Restore")
            } footer: {
                Text("Before a restore replaces this device's data, a rollback snapshot of the current data is kept in BitChord's own storage. Rolling back puts it back and discards the rollback snapshot.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Backup & Restore")
        .fileExporter(
            isPresented: $exportPresented,
            document: BackupDocument(text: BackupStore.makeSnapshotText()),
            contentType: .json,
            defaultFilename: BackupStore.suggestedFilename()
        ) { result in
            if case .success = result {
                BackupSettingsStore.shared.recordExport()
                note = "Snapshot saved"
                errorNote = nil
                refresh()
            }
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            BackupStore.rememberFolder(url)
            note = nil
            errorNote = nil
            refresh()
        }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                errorNote = "That file could not be read."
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
        .sheet(isPresented: $previewPresented) {
            if let parsed = preview {
                BackupPreviewSheet(parsed: parsed) { restorePreview() }
            }
        }
        .alert("Roll back the last restore?", isPresented: $confirmRollback) {
            Button("Cancel", role: .cancel) {}
            Button("Roll Back", role: .destructive) { rollBack() }
        } message: {
            Text("This device's settings and listening history return to what they were before the last restore. The rollback snapshot is then discarded.")
        }
        .onAppear { refresh() }
    }

    // MARK: - Actions

    private func saveDeviceName() {
        BackupSettingsStore.shared.deviceName = deviceName
        deviceName = BackupSettingsStore.shared.deviceName
    }

    private func openPreview(_ snapshot: BackupSnapshotInfo) {
        guard let parsed = BackupStore.loadPreview(for: snapshot) else {
            errorNote = "That snapshot could not be read."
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
                : " \(report.ignoredSecretKeys.count) credential entries were ignored."
            note = "Restored \(report.months) months and \(report.settings) settings from \(report.deviceName).\(secrets) Reopen Settings to see them."
            errorNote = nil
        }
        refresh()
    }

    private func rollBack() {
        let report = BackupStore.applyRollback()
        if let error = report.error {
            errorNote = error
            note = nil
        } else {
            note = "Rolled back \(report.months) months and \(report.settings) settings. Reopen Settings to see them."
            errorNote = nil
        }
        refresh()
    }

    /// Re-reads everything the page shows from the stores, so returning to the
    /// page — or finishing an action — never leaves a stale line behind.
    private func refresh() {
        let store = BackupSettingsStore.shared
        deviceName = store.deviceName
        lastExport = store.lastExportAt.map { "Last snapshot: \(BackupSnapshotCodec.dateText($0))" }
        lastRestore = store.lastImportSummary
        if errorNote == nil { errorNote = store.lastError }
        rollbackSummary = BackupStore.rollbackSummary()
        if let folder = BackupStore.rememberedFolder() {
            folderName = folder.lastPathComponent
            snapshots = BackupStore.listSnapshots(in: folder)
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
                        Text(preview.sourceVersion.isEmpty ? "Unknown version" : preview.sourceVersion)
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
                Text("Settings and listening history on this device are replaced by this snapshot. A rollback snapshot of the current data is kept first, so this can be undone from the Backup & Restore page.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }
}
