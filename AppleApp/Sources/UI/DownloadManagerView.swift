import SwiftUI

/// Upstream `DownloadManagerSheet`: every track asked for, what became of it,
/// and a way out of the ones still going.
///
/// Per-job Cancel/Retry and Cancel All / Clear all act on the real
/// `DownloadStore`. The destructive ones — deleting a finished file, clearing
/// the on-device library — go through `ConfirmationDialog` first, because a
/// tap that destroys a file is not a tap that should land by accident.
struct DownloadManagerView: View {
    private var store: DownloadStore { DownloadStore.shared }
    @Environment(ToastCenter.self) private var toast
    @State private var searchText = ""
    @State private var cachedBytes: Int64 = 0

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visibleJobs: [DownloadStore.Job] {
        guard !query.isEmpty else { return store.jobs }
        return store.jobs.filter { "\($0.title) \($0.entry.artist)".localizedCaseInsensitiveContains(query) }
    }
    private var activeJobs: [DownloadStore.Job] { visibleJobs.filter { $0.status == .queued || $0.status == .running } }
    private var failedJobs: [DownloadStore.Job] { visibleJobs.filter { $0.status == .failed } }
    private var completedJobs: [DownloadStore.Job] { visibleJobs.filter { $0.status == .done } }
    private var visibleItems: [DownloadedTrack] {
        guard !query.isEmpty else { return store.items }
        return store.items.filter { "\($0.title) \($0.artist)".localizedCaseInsensitiveContains(query) }
    }
    private var visibleCollections: [DownloadStore.Owner] {
        guard !query.isEmpty else { return store.collections }
        return store.collections.filter { owner in
            let pendingText = owner.requests.compactMap { id in store.jobs.first(where: { $0.id == id })?.entry }
                .map { "\($0.title) \($0.artist)" }.joined(separator: " ")
            let savedText = owner.browseId.map { browseId in
                store.savedEntries(for: browseId).map { "\($0.title) \($0.artist)" }.joined(separator: " ")
            } ?? ""
            let songText = pendingText + " " + savedText
            return "\(owner.title) \(songText)".localizedCaseInsensitiveContains(query)
        }
    }
    private var hasSearchMatches: Bool {
        !activeJobs.isEmpty || !failedJobs.isEmpty || !completedJobs.isEmpty || !visibleItems.isEmpty || !visibleCollections.isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Storage on this device") {
                    LabeledContent("Saved downloads", value: Self.size(store.downloadedBytes))
                    LabeledContent("Stream cache", value: Self.size(cachedBytes))
                    Text("Saved downloads stay until you remove them. The stream cache can be cleared and may be rebuilt during online playback.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Clear Stream Cache") {
                        Task {
                            await StreamFileCache.shared.clear()
                            cachedBytes = await Self.fetchCachedBytes()
                            toast.show(String(localized: "Stream cache cleared"), kind: .info)
                        }
                    }
                    .disabled(cachedBytes == 0)
                }
                if !query.isEmpty && !hasSearchMatches {
                    Text("No downloads match “\(query)”").foregroundStyle(.secondary)
                } else if store.jobs.isEmpty && store.items.isEmpty && store.collections.isEmpty {
                    Text("No downloads yet. Save a track from Now Playing or a collection menu.")
                        .foregroundStyle(.secondary)
                }
                let approvals = DownloadSync.shared.pendingApprovals.filter { !$0.isHeld }
                if query.isEmpty && !approvals.isEmpty {
                    Section("Playlist updates") {
                        ForEach(approvals) { DownloadSyncApprovalRow(approval: $0) }
                    }
                }
                if !visibleCollections.isEmpty {
                    Section("Downloaded collections") {
                        ForEach(visibleCollections) { owner in
                            VStack(alignment: .leading) {
                                Text(owner.title)
                                Text(store.progress(owner) + estimate(owner)).font(.caption).foregroundStyle(.secondary)
                                HStack {
                                    Button("Refresh") { Task { if let id = owner.browseId { _ = await store.downloadCollection(browseId: id) } } }
                                    Button("Retry") { store.retryOwner(owner) }
                                    Button("Remove", role: .destructive) { store.removeOwner(owner.id) }
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
                if !activeJobs.isEmpty {
                    Section("Active (\(activeJobs.count))") {
                        ForEach(activeJobs) { job in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(job.title)
                                    Text(store.activity(for: job)?.label ?? label(job.status))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let activity = store.activity(for: job) { DownloadProgressIndicator(activity: activity) }
                                Button("Cancel") {
                                    store.cancel(job.id)
                                    toast.show(String(localized: "Download cancelled"), kind: .info)
                                }
                            }
                        }
                    }
                }
                if !failedJobs.isEmpty {
                    Section("Failed (\(failedJobs.count))") {
                        ForEach(failedJobs) { job in
                            jobRow(job)
                        }
                    }
                }
                if !completedJobs.isEmpty {
                    Section("Completed (\(completedJobs.count))") {
                        ForEach(completedJobs) { job in
                            jobRow(job)
                        }
                    }
                }
                if !visibleItems.isEmpty {
                    Section("On this device") {
                        ForEach(visibleItems) { item in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(item.title)
                                    Text(item.artist).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    let item = item
                                    toast.requestConfirmation(ConfirmationRequest(
                                        title: String(localized: "Delete this download?"),
                                        message: String(localized: "“\(item.title)” will be removed from this device. The stream stays in your library."),
                                        confirm: String(localized: "Delete Download")
                                    ) {
                                        store.delete(item.path)
                                    })
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Delete \(item.title)")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Downloads")
            .searchable(text: $searchText, prompt: "Search downloads")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if store.activeCount > 0 {
                        Button("Cancel All") {
                            store.cancelAll()
                            toast.show(String(localized: "Downloads cancelled"), kind: .info)
                        }
                    }
                    if store.failedCount > 0 || store.completedCount > 0 || !store.items.isEmpty {
                        Menu("Manage") {
                            if store.failedCount > 0 {
                                Button("Retry All Failed") {
                                    switch store.retryAllFailed() {
                                    case .started(let count): toast.show(String(localized: "Retrying \(count) failed downloads"))
                                    case .waitingForWiFi(let count): toast.show(String(localized: "\(count) retries queued. Waiting for Wi-Fi."), kind: .info)
                                    case .waitingForNetwork(let count): toast.show(String(localized: "\(count) retries queued. Waiting for a connection."), kind: .info)
                                    case .noFailedJobs: toast.show(String(localized: "No failed downloads to retry"), kind: .info)
                                    }
                                }
                            }
                            if store.completedCount > 0 || store.failedCount > 0 {
                                Button("Clear finished jobs") { store.clearFinishedJobs() }
                            }
                            if !store.items.isEmpty {
                                Button("Clear downloads on this device", role: .destructive) {
                                    let count = store.items.count
                                    toast.requestConfirmation(ConfirmationRequest(
                                        title: String(localized: "Clear all downloads?"),
                                        message: String(localized: "All downloaded files (\(count)) will be removed from this device. Streams stay in your library."),
                                        confirm: String(localized: "Clear All Downloads")
                                    ) {
                                        store.clearDownloads()
                                    })
                                }
                            }
                        }
                    }
                }
            }
            .onAppear {
                store.refresh()
                Task { cachedBytes = await Self.fetchCachedBytes() }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }

    @ViewBuilder private func jobRow(_ job: DownloadStore.Job) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(job.title)
                Text(job.message ?? label(job.status)).font(.caption)
                    .foregroundStyle(job.status == .failed ? .red : .secondary)
            }
            Spacer()
            if job.status == .failed {
                Button("Retry") { retry(job) }
            }
        }
    }

    private func retry(_ job: DownloadStore.Job) {
        switch store.retry(job.id) {
        case .started:
            toast.show(String(localized: "Retrying \(job.title)"))
        case .blockedByWifiOnly:
            toast.show(String(localized: "Retry queued for \(job.title). Waiting for Wi-Fi. Turn off Wi-Fi-only downloads in Settings to use mobile data."), kind: .info)
        case .alreadyExists:
            toast.show(String(localized: "\(job.title) is already downloading or downloaded"), kind: .info)
        case .ignoredLocalTrack:
            break
        }
    }

    private func estimate(_ owner: DownloadStore.Owner) -> String {
        var estimate: Int64 = 0
        var hasUnknown = false
        for id in owner.requests {
            if let bytes = store.storedBytes(for: id) {
                estimate += bytes
                continue
            }
            guard let job = store.jobs.first(where: { $0.id == id }), job.entry.durationSeconds > 0 else {
                hasUnknown = true
                continue
            }
            let bitrate: Int64
            switch job.quality {
            case "STANDARD": bitrate = 128
            case "HIGH": bitrate = 256
            default: hasUnknown = true; continue
            }
            estimate += Int64(job.entry.durationSeconds) * bitrate * 1000 / 8
        }
        if estimate == 0 { return " · " + String(localized: "size unknown") }
        return " · " + String(localized: "approx. \(Self.size(estimate))") + (hasUnknown ? "+" : "")
    }

    private static func fetchCachedBytes() async -> Int64 {
        let entries = await StreamFileCache.shared.entries()
        return entries.reduce(Int64(0)) { $0 + $1.bytes }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func label(_ status: DownloadStore.Job.Status) -> String {
        switch status {
        case .queued: String(localized: "Queued")
        case .running: String(localized: "Downloading")
        case .done: String(localized: "Done")
        case .failed: String(localized: "Failed")
        }
    }
}
