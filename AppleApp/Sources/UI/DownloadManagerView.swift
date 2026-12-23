import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Upstream `DownloadManagerSheet`: what is on its way, what went wrong, and
/// what is saved, each song once with its cover.
///
/// On the Mac it hangs from the titlebar as a popover, no taller than what it
/// holds; elsewhere it is a sheet with the system's own list. Cancel, retry and
/// delete act on the real `DownloadStore`; whatever destroys a file asks first.
struct DownloadManagerView: View {
    /// Shown as a sheet on the Mac, which has no other way out of it.
    var asSheet = false
    @Environment(\.dismiss) private var dismiss
    private var store: DownloadStore { DownloadStore.shared }
    @Environment(PlaybackController.self) private var controller
    @Environment(ToastCenter.self) private var toast
    @State private var searchText = ""
    @State private var cachedBytes: Int64 = 0
    @State private var deleting: DownloadedTrack?
    @State private var clearingAll = false

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func matches(_ text: String) -> Bool { query.isEmpty || text.localizedCaseInsensitiveContains(query) }
    private var active: [DownloadStore.Job] {
        store.jobs.filter { ($0.status == .queued || $0.status == .running) && matches("\($0.title) \($0.entry.artist)") }
    }
    private var failed: [DownloadStore.Job] {
        store.jobs.filter { $0.status == .failed && matches("\($0.title) \($0.entry.artist)") }
    }
    /// Finished downloads are these: the job that fetched a song is not listed
    /// beside the song itself.
    private var saved: [DownloadedTrack] { store.items.filter { matches("\($0.title) \($0.artist)") } }
    private var collections: [DownloadStore.Owner] {
        guard !query.isEmpty else { return store.collections }
        return store.collections.filter { owner in
            let pending = owner.requests.compactMap { id in store.jobs.first(where: { $0.id == id })?.entry }
            let kept = owner.browseId.map { store.savedEntries(for: $0) } ?? []
            return matches(([owner.title] + (pending + kept).map { "\($0.title) \($0.artist)" }).joined(separator: " "))
        }
    }
    private var approvals: [DownloadSync.PendingApproval] {
        query.isEmpty ? DownloadSync.shared.pendingApprovals.filter { !$0.isHeld } : []
    }
    private var isEmpty: Bool { active.isEmpty && failed.isEmpty && saved.isEmpty && collections.isEmpty && approvals.isEmpty }

    var body: some View {
        content
            .onAppear {
                store.refresh()
                Task { cachedBytes = await Self.fetchCachedBytes() }
            }
            .confirmationDialog(
                "Delete this download?",
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                presenting: deleting
            ) { track in
                Button("Delete Download", role: .destructive) { store.delete(track.path) }
            } message: { track in
                Text("“\(track.title)” will be removed from this device. The stream stays in your library.")
            }
            .confirmationDialog("Clear all downloads?", isPresented: $clearingAll) {
                Button("Clear All Downloads", role: .destructive) { store.clearDownloads() }
            } message: {
                Text("All downloaded files (\(store.items.count)) will be removed from this device. Streams stay in your library.")
            }
    }

    // MARK: - Mac

    #if os(macOS)
    /// Enough rows to want a search field, and a scroller.
    private var long: Bool {
        store.items.count + store.collections.count + store.activeCount + store.failedCount > 6
    }

    // A popover has no title bar of its own: a navigation title, a search
    // field or toolbar items here would land in the window behind it.
    private var content: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Downloads").font(.title3.weight(.bold))
                    if !store.items.isEmpty {
                        Text(Counted.songs(store.items.count) + " · " + Self.size(store.downloadedBytes))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if hasActions {
                    Menu { actions } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .background(.primary.opacity(0.08), in: Circle())
                            .contentShape(Circle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Manage")
                    .accessibilityLabel("Manage")
                }
                if asSheet { Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 10)

            if long {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    TextField("Search downloads", text: $searchText).textFieldStyle(.plain)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(.primary.opacity(0.07), in: Capsule())
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
            }

            if isEmpty {
                emptyState
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 36)
            } else if long || asSheet {
                ScrollView { LazyVStack(alignment: .leading, spacing: 0) { rows }.padding(.horizontal, 8).padding(.bottom, 8) }
                    .frame(height: 380)
            } else {
                VStack(alignment: .leading, spacing: 0) { rows }.padding(.horizontal, 8).padding(.bottom, 8)
            }

            Divider().opacity(0.6)
            HStack(spacing: 6) {
                Text("Stream cache")
                Text(Self.size(cachedBytes)).monospacedDigit().foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                Button("Clear", action: clearCache)
                    .buttonStyle(.plain)
                    .foregroundStyle(cachedBytes == 0 ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Theme.accent))
                    .disabled(cachedBytes == 0)
                    .accessibilityLabel("Clear Stream Cache")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .help("Saved downloads stay until you remove them. The stream cache can be cleared and may be rebuilt during online playback.")
        }
        .frame(width: 360)
        // Covers behind the glass would otherwise show through the text.
        .presentationBackground(.thickMaterial)
    }

    @ViewBuilder private var rows: some View {
        if !approvals.isEmpty {
            header("Playlist updates")
            ForEach(approvals) { DownloadSyncApprovalRow(approval: $0).padding(.horizontal, 8).padding(.vertical, 6) }
        }
        if !active.isEmpty {
            header("Downloading")
            ForEach(active) { activeRow($0) }
        }
        if !failed.isEmpty {
            header("Failed")
            ForEach(failed) { failedRow($0) }
        }
        if !collections.isEmpty {
            header("Playlists")
            ForEach(collections) { collectionRow($0) }
        }
        if !saved.isEmpty {
            if !(approvals.isEmpty && active.isEmpty && failed.isEmpty && collections.isEmpty) { header("Songs") }
            ForEach(saved) { savedRow($0) }
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
    #else

    // MARK: - iPhone and iPad

    private var content: some View {
        NavigationStack {
            List {
                if isEmpty {
                    emptyState.frame(maxWidth: .infinity).padding(.vertical, 24).listRowBackground(Color.clear)
                }
                if !approvals.isEmpty {
                    Section("Playlist updates") { ForEach(approvals) { DownloadSyncApprovalRow(approval: $0) } }
                }
                if !active.isEmpty {
                    Section("Downloading") { ForEach(active) { activeRow($0) } }
                }
                if !failed.isEmpty {
                    Section("Failed") { ForEach(failed) { failedRow($0) } }
                }
                if !collections.isEmpty {
                    Section("Playlists") { ForEach(collections) { collectionRow($0) } }
                }
                if !saved.isEmpty {
                    Section("Songs") {
                        ForEach(saved) { track in
                            savedRow(track).swipeActions {
                                Button("Delete Download", systemImage: "trash") { deleting = track }.tint(.red)
                            }
                        }
                    }
                }
                Section {
                    LabeledContent("Saved downloads", value: Self.size(store.downloadedBytes))
                    LabeledContent("Stream cache", value: Self.size(cachedBytes))
                    Button("Clear Stream Cache", action: clearCache).disabled(cachedBytes == 0)
                } header: {
                    Text("Storage")
                } footer: {
                    Text("Saved downloads stay until you remove them. The stream cache can be cleared and may be rebuilt during online playback.")
                }
            }
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search downloads")
            .toolbar {
                if hasActions {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu("Manage", systemImage: "ellipsis") { actions }
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
    #endif

    // MARK: - Rows

    private func activeRow(_ job: DownloadStore.Job) -> some View {
        let activity = store.activity(for: job)
        return DownloadRow(title: job.title, detail: activity?.label ?? label(job.status), art: (job.entry.thumbnailUrl, job.entry.artworkData)) { _ in
            Button {
                store.cancel(job.id)
                toast.show(String(localized: "Download cancelled"), kind: .info)
            } label: {
                ZStack {
                    Circle().stroke(.primary.opacity(0.15), lineWidth: 2.5)
                    Circle().trim(from: 0, to: activity?.fraction ?? 0)
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.2), value: activity?.fraction)
                    RoundedRectangle(cornerRadius: 1.5).fill(Theme.accent).frame(width: 7, height: 7)
                }
                .frame(width: 22, height: 22)
                .contentShape(Circle().inset(by: -8))
            }
            .buttonStyle(.plain)
            .help("Cancel")
            .accessibilityLabel("Cancel")
        }
    }

    private func failedRow(_ job: DownloadStore.Job) -> some View {
        DownloadRow(title: job.title, detail: job.message ?? label(job.status), warns: true, art: (job.entry.thumbnailUrl, job.entry.artworkData)) { _ in
            glyphButton("arrow.clockwise", label: "Retry") { retry(job) }
        }
    }

    private func collectionRow(_ owner: DownloadStore.Owner) -> some View {
        let kept = owner.browseId.map { store.savedEntries(for: $0) } ?? []
        let count = kept.count >= owner.requests.count
            ? Counted.songs(owner.requests.count)
            : "\(kept.count.formatted()) / \(owner.requests.count.formatted())"
        let art = kept.first ?? owner.requests.lazy.compactMap { id in store.jobs.first(where: { $0.id == id })?.entry }.first
        return DownloadRow(
            title: owner.title, detail: count + estimate(owner), art: (art?.thumbnailUrl, art?.artworkData),
            play: kept.isEmpty ? nil : { controller.play(kept, context: owner.title, contextID: owner.browseId) }
        ) { _ in
            Menu {
                collectionActions(owner)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .contextMenu { collectionActions(owner) }
    }

    @ViewBuilder private func collectionActions(_ owner: DownloadStore.Owner) -> some View {
        if let id = owner.browseId {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { _ = await store.downloadCollection(browseId: id) } }
        }
        if store.jobs.contains(where: { $0.status == .failed && owner.requests.contains($0.id) }) {
            Button("Retry", systemImage: "arrow.counterclockwise") { store.retryOwner(owner) }
        }
        Button("Remove", systemImage: "trash", role: .destructive) { store.removeOwner(owner.id) }
    }

    private func savedRow(_ track: DownloadedTrack) -> some View {
        DownloadRow(title: track.title, detail: track.artist, art: (track.artworkURL, track.artwork), play: { play(track) }) { hovered in
            #if os(macOS)
            // Within reach of the pointer, out of the way otherwise.
            glyphButton("trash", label: "Delete Download") { deleting = track }.opacity(hovered ? 1 : 0)
            #endif
        }
        .contextMenu {
            Button("Play", systemImage: "play") { play(track) }
            Button("Play Next", systemImage: "text.insert") { controller.playNext(entry(track)) }
            #if os(macOS)
            Button("Show in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: track.path)])
            }
            #endif
            Divider()
            Button("Delete Download", systemImage: "trash", role: .destructive) { deleting = track }
        }
    }

    private func glyphButton(_ symbol: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: query.isEmpty ? "arrow.down.circle" : "magnifyingglass")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Group {
                if query.isEmpty {
                    Text("No downloads yet. Save a track from Now Playing or a collection menu.")
                } else {
                    Text("No downloads match “\(query)”")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
    }

    // MARK: - Actions

    private var hasActions: Bool { store.activeCount > 0 || store.failedCount > 0 || !store.items.isEmpty }

    @ViewBuilder private var actions: some View {
        if store.activeCount > 0 {
            Button("Cancel All", systemImage: "xmark") {
                store.cancelAll()
                toast.show(String(localized: "Downloads cancelled"), kind: .info)
            }
        }
        if store.failedCount > 0 {
            Button("Retry All Failed", systemImage: "arrow.clockwise") {
                switch store.retryAllFailed() {
                case .started(let count): toast.show(String(localized: "Retrying \(count) failed downloads"))
                case .waitingForWiFi(let count): toast.show(String(localized: "\(count) retries queued. Waiting for Wi-Fi."), kind: .info)
                case .waitingForNetwork(let count): toast.show(String(localized: "\(count) retries queued. Waiting for a connection."), kind: .info)
                case .noFailedJobs: toast.show(String(localized: "No failed downloads to retry"), kind: .info)
                }
            }
            Button("Clear finished jobs", systemImage: "checkmark") { store.clearFinishedJobs() }
        }
        if !store.items.isEmpty {
            Divider()
            Button("Clear downloads on this device", systemImage: "trash", role: .destructive) { clearingAll = true }
        }
    }

    private func entry(_ track: DownloadedTrack) -> QueueEntry {
        QueueEntry.from(LocalTrack(
            path: track.path, title: track.title, artist: track.artist, album: track.album, durationSeconds: 0,
            artwork: track.artwork, trackNumber: 0, dateAdded: nil, dateModified: nil, artworkURL: track.artworkURL
        ))
    }

    private func play(_ track: DownloadedTrack) {
        let tracks = saved
        controller.play(
            tracks.map(entry), at: tracks.firstIndex(of: track) ?? 0,
            context: String(localized: "Downloads"), contextID: "downloads:songs"
        )
    }

    private func clearCache() {
        Task {
            await StreamFileCache.shared.clear()
            cachedBytes = await Self.fetchCachedBytes()
            toast.show(String(localized: "Stream cache cleared"), kind: .info)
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

/// A cover, two lines and what can be done about it. With `play`, the cover and
/// the words play it; on the Mac the pointer brings out a highlight and the
/// play mark.
private struct DownloadRow<Trailing: View>: View {
    let title: String
    let detail: String
    var warns = false
    let art: (url: String?, data: Data?)
    var play: (() -> Void)?
    @ViewBuilder let trailing: (_ hovered: Bool) -> Trailing
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 10) {
            if let play {
                Button(action: play) { words }
                    .buttonStyle(.plain)
                    .accessibilityHint("Play")
            } else {
                words
            }
            trailing(hovered)
        }
        #if os(macOS)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.primary.opacity(hovered ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { hovered = $0 }
        #endif
    }

    private var words: some View {
        HStack(spacing: 10) {
            ArtworkView(url: art.url, data: art.data, side: 40)
                .overlay {
                    if hovered, play != nil {
                        Color.black.opacity(0.45)
                        Image(systemName: "play.fill").font(.system(size: 14)).foregroundStyle(.white)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).lineLimit(1)
                HStack(spacing: 4) {
                    if warns { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red) }
                    Text(detail).lineLimit(1)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
