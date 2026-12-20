import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The Now Playing `...` track-action sheet: every real action for the playing
/// track, grouped the way Apple Music groups them, with SF Symbols on every row.
///
/// Presented as a `.medium`/`.large` sheet with a visible drag indicator. A
/// `ScrollView` inside a sheet opens at offset zero and never bounces back —
/// the iOS `UIMenu` scroll-offset bug that plagued the old `Menu`-based `...`
/// button cannot occur here because there is no `UIMenu`.
///
/// Every row is wired to a real `PlaybackController` / `AppModel` /
/// `DownloadStore` / `ToastCenter` action. No stubs, no dead buttons.
struct TrackMoreSheet: View {
    let entry: QueueEntry
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast
    @Environment(\.dismiss) private var dismiss

    // Sheet presentation state for the player-tool rows that open their own sheet.
    @State private var showSpeedPitch = false
    @State private var showPipeline = false
    @State private var showOutputDevice = false
    @State private var showLyricsOffset = false
    @State private var showEqualizer = false
    @State private var showSleepTimer = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    trackHeader
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .padding(.bottom, 16)

                    playbackSection
                    discoverySection
                    playerToolsSection
                }
                .padding(.bottom, 24)
            }
            .navigationTitle("Track Options")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 420, minHeight: 520)
        #endif
        .sheet(isPresented: $showSpeedPitch) {
            SpeedPitchSheet().environment(controller)
        }
        .sheet(isPresented: $showPipeline) {
            NavigationStack {
                AudioPipelineSheet()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showPipeline = false }
                        }
                    }
            }
            .environment(controller)
        }
        .sheet(isPresented: $showOutputDevice) {
            OutputDeviceSheet()
                .environment(controller)
                #if os(iOS)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                #endif
        }
        .sheet(isPresented: $showLyricsOffset) {
            LyricsOffsetSheet().environment(controller)
        }
        .sheet(isPresented: $showEqualizer) {
            NavigationStack {
                EqualizerView()
                    .navigationTitle("Equalizer")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showEqualizer = false }
                        }
                    }
            }
            .environment(controller)
            #if os(iOS)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            #endif
        }
        .sheet(isPresented: $showSleepTimer) {
            sleepTimerSheet
        }
    }

    // MARK: - Track header

    /// Compact now-playing header: artwork thumb, title, artist, explicit badge.
    private var trackHeader: some View {
        HStack(spacing: 14) {
            ArtworkView(url: entry.thumbnailUrl, data: entry.artworkData, side: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.2), radius: 6, y: 3)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.title)
                        .font(.headline)
                        .lineLimit(2)
                    if entry.isExplicit == true {
                        ExplicitMark(color: .secondary)
                            .layoutPriority(1)
                    }
                }
                Text(entry.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let album = entry.albumName, !album.isEmpty {
                    Text(album)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - Playback section

    private var playbackSection: some View {
        TrackMoreSection("Playback") {
            actionRow("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                controller.playNext(entry)
                toast.queueNotice("Playing next: \(entry.title)")
                dismiss()
            }
            actionRow("Add to Queue", systemImage: "text.badge.plus") {
                controller.addToQueue(entry)
                toast.queueNotice("Added to queue: \(entry.title)")
                dismiss()
            }
            actionRow("Start Radio", systemImage: "dot.radiowaves.left.and.right") {
                controller.playRadio(entry)
                dismiss()
            }
            downloadRow()
            if auth.signedIn, let vid = entry.videoId {
                actionRow("Add to Playlist…", systemImage: "music.note.list") {
                    appModel.playlistPicker = PlaylistPickerRequest(videoId: vid, title: entry.title)
                    dismiss()
                }
                let liked = LibraryActions.cachedLike(vid) == "LIKE"
                actionRow(liked ? "Remove Like" : "Like", systemImage: liked ? "star.fill" : "star") {
                    Task { await SongRatingActions.toggleLike(videoId: vid, controller: controller, toast: toast) }
                }
                let disliked = LibraryActions.cachedLike(vid) == "DISLIKE"
                actionRow(disliked ? "Undo Dislike" : "Dislike", systemImage: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown") {
                    Task { await SongRatingActions.toggleDislike(videoId: vid, controller: controller, toast: toast) }
                }
            }
            // Version / quality rows only make sense for the track that is
            // actually playing — same gate as SongActionButtons.
            if entry.id == controller.current?.id {
                if controller.songVersions[entry.id] != nil {
                    actionRow("Convert to Audio", systemImage: "music.note") {
                        controller.playSongVersion()
                        dismiss()
                    }
                }
                if controller.canRevertToOriginal {
                    actionRow("Revert to Original", systemImage: "arrow.uturn.backward") {
                        controller.revertToOriginal()
                        dismiss()
                    }
                }
                if controller.canUpgradeQuality {
                    actionRow("Upgrade Quality", systemImage: "arrow.up.to.line") {
                        controller.upgradeQuality()
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: - Discovery & info section

    private var discoverySection: some View {
        TrackMoreSection("Discover & Info") {
            if let artistId = entry.artistId {
                actionRow("Go to Artist", systemImage: "person.crop.circle") {
                    appModel.pendingDetail = .detail(browseId: artistId, title: entry.artist)
                    dismiss()
                }
            }
            if let albumId = entry.albumId {
                actionRow("Go to Album", systemImage: "square.stack") {
                    appModel.pendingDetail = .detail(browseId: albumId, title: entry.albumName ?? "Album")
                    dismiss()
                }
            }
            ShareLink(item: shareURL) {
                Label("Share Song", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 12)
            .padding(.horizontal, 16)
            actionRow("Copy Link", systemImage: "link") {
                PlayerParity.copyToPasteboard(shareURL.absoluteString)
                toast.show("Link copied")
            }
        }
    }

    // MARK: - Player tools section

    private var playerToolsSection: some View {
        TrackMoreSection("Player Tools") {
            if controller.bestPartMs != nil, entry.id == controller.current?.id {
                actionRow("Skip to Best Part", systemImage: "sparkles") {
                    controller.skipToBestPart()
                    dismiss()
                }
            }
            actionRow("Speed & Pitch…", systemImage: "speedometer") {
                showSpeedPitch = true
            }
            actionRow(
                controller.sleepTimerStatus != nil ? "Sleep Timer · \(controller.sleepTimerStatus!)" : "Sleep Timer…",
                systemImage: "moon.zzz"
            ) {
                showSleepTimer = true
            }
            if !controller.displayedLyrics.isEmpty {
                actionRow("Lyrics Offset…", systemImage: "textformat.size") {
                    showLyricsOffset = true
                }
            }
            actionRow("Audio Output…", systemImage: "headphones") {
                showOutputDevice = true
            }
            actionRow("Audio Pipeline…", systemImage: "waveform.path") {
                showPipeline = true
            }
            actionRow("Equalizer…", systemImage: "slider.horizontal.3") {
                showEqualizer = true
            }
            actionRow("Track Log…", systemImage: "doc.text.magnifyingglass") {
                toast.showTrackLog(entry)
            }
        }
    }

    // MARK: - Sleep timer sub-sheet

    private var sleepTimerSheet: some View {
        NavigationStack {
            List {
                Section {
                    sleepRow("Sleep 15 min", minutes: 15)
                    sleepRow("Sleep 30 min", minutes: 30)
                    sleepRow("Sleep 45 min", minutes: 45)
                    sleepRow("Sleep 60 min", minutes: 60)
                    Button {
                        controller.startSleepAfterTrack()
                        showSleepTimer = false
                    } label: {
                        Label("Stop After This Track", systemImage: "forward.end")
                    }
                    if controller.sleepTimerStatus != nil {
                        Button(role: .destructive) {
                            controller.cancelSleep()
                            showSleepTimer = false
                        } label: {
                            Label("Cancel Timer", systemImage: "xmark.circle")
                        }
                    }
                }
            }
            .navigationTitle("Sleep Timer")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showSleepTimer = false }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.height(360)])
        .presentationDragIndicator(.visible)
        #endif
    }

    private func sleepRow(_ label: String, minutes: Int) -> some View {
        Button {
            controller.startSleep(minutes: minutes)
            showSleepTimer = false
        } label: {
            Label(label, systemImage: "moon.zzz")
        }
    }

    // MARK: - Download row (state-aware, same logic as SongActionButtons)

    @ViewBuilder
    private func downloadRow() -> some View {
        if entry.isLocal {
            EmptyView()
        } else {
            downloadRowContent()
        }
    }

    @ViewBuilder
    private func downloadRowContent() -> some View {
        let store = DownloadStore.shared
        let asset = store.asset(for: entry)
        let activeJob = store.jobs.first { job in
            job.entry.source == entry.source && job.entry.id == entry.id
                && (job.status == .queued || job.status == .running)
        }
        let failedJob = store.jobs.first { job in
            job.entry.source == entry.source && job.entry.id == entry.id && job.status == .failed
        }
        if let activeJob {
            actionRow("Cancel Download", systemImage: "xmark.circle") {
                store.cancel(activeJob.id)
                toast.show("Cancelled \(entry.title)")
            }
        } else if let failedJob {
            actionRow("Retry Download", systemImage: "arrow.clockwise") {
                switch store.download(entry) {
                case .started:
                    toast.show("Retrying \(entry.title)")
                case .blockedByWifiOnly:
                    toast.show("Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data.", kind: .failure)
                case .alreadyExists:
                    toast.show("\(entry.title) is already downloading or downloaded", kind: .info)
                case .ignoredLocalTrack:
                    break
                }
            }
        } else if let asset {
            actionRow("Delete Download", systemImage: "trash", role: .destructive) {
                let title = entry.title
                toast.requestConfirmation(ConfirmationRequest(
                    title: "Delete the download?",
                    message: "“\(title)” will be removed from this device. It will download again when played.",
                    confirm: "Delete Download"
                ) {
                    DownloadStore.shared.delete(asset.path)
                    toast.show("Deleted \(title)")
                })
            }
        } else {
            actionRow("Download", systemImage: "arrow.down.to.line") {
                SongRatingActions.startDownload(entry, toast: toast)
            }
        }
    }

    // MARK: - Shared row builder

    /// A full-width, icon-led action row in the Apple Settings idiom.
    private func actionRow(
        _ title: String,
        systemImage: String,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.vertical, 12)
        .padding(.horizontal, 16)
    }

    // MARK: - Helpers

    private var shareURL: URL {
        if let vid = entry.videoId {
            return URL(string: "https://music.youtube.com/watch?v=\(vid)")!
        }
        return URL(string: "https://music.youtube.com")!
    }
}

// MARK: - Section helper

/// A grouped section header + rounded card container, Apple Settings style.
private struct TrackMoreSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .padding(.horizontal, 20)
                .padding(.top, 16)
            VStack(spacing: 0) {
                content()
            }
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 16)
        }
    }
}
