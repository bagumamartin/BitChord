import SwiftUI
import BitChordShared

/// Apple equivalent of upstream `SongActionsSheet` / `BrowseActionsSheet`:
/// context menu on both platforms, swipe actions on iOS.
struct SongActionButtons: View {
    let entry: QueueEntry
    var playlistBrowseId: String? = nil
    var setVideoId: String? = nil
    var playlistOwned: Bool = false
    var showSleepTimer: Bool = true
    var showDebugLog: Bool = false
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast

    var body: some View {
        let _ = LikeStore.shared.epoch
        Button("Play", systemImage: "play.fill") { controller.play([entry], at: 0) }
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            controller.playNext(entry)
            toast.queueNotice(String(localized: "Playing next: \(entry.title)"))
        }
        Button("Add to Queue", systemImage: "text.badge.plus") {
            controller.addToQueue(entry)
            toast.queueNotice(String(localized: "Added to queue: \(entry.title)"))
        }
        Button("Start Radio", systemImage: "dot.radiowaves.left.and.right") { controller.playRadio(entry) }
        if auth.signedIn, let vid = entry.videoId {
            Divider()
            Button(SongRatingActions.likeTitle(vid), systemImage: LibraryActions.cachedLike(vid) == "LIKE" ? "star.fill" : "star") {
                Task { await SongRatingActions.toggleLike(videoId: vid, controller: controller, toast: toast) }
            }
            Button(SongRatingActions.dislikeTitle(vid), systemImage: LibraryActions.cachedLike(vid) == "DISLIKE" ? "hand.thumbsdown.fill" : "hand.thumbsdown") {
                Task { await SongRatingActions.toggleDislike(videoId: vid, controller: controller, toast: toast) }
            }
            Button("Add to Playlist…", systemImage: "music.note.list") {
                appModel.playlistPicker = PlaylistPickerRequest(videoId: vid, title: entry.title, cover: entry.thumbnailUrl)
            }
            // Only history rows carry a feedback token, so this row appears
            // only on the History screen — same gate as upstream's
            // `onRemoveFromHistory`.
            if let feedbackToken = entry.feedbackToken {
                Button("Remove from History", systemImage: "clock.badge.xmark", role: .destructive) {
                    let title = entry.title
                    toast.requestConfirmation(ConfirmationRequest(
                        title: String(localized: "Remove from history?"),
                        message: String(localized: "“\(title)” will be removed from your listening history. This cannot be undone."),
                        confirm: String(localized: "Remove from History")
                    ) {
                        Task {
                            if let failure = await LibraryActions.removeFromHistory(token: feedbackToken) {
                                toast.show(String(localized: "Couldn't remove it — \(failure)"), kind: .failure)
                            } else {
                                NotificationCenter.default.post(
                                    name: .historyItemRemoved,
                                    object: nil,
                                    userInfo: ["videoId": vid]
                                )
                                toast.show(String(localized: "Removed from history"))
                            }
                        }
                    })
                }
            }
            if playlistOwned, let setVideoId, let playlistBrowseId {
                Button("Remove from Playlist", systemImage: "trash", role: .destructive) {
                    let title = entry.title
                    toast.requestConfirmation(ConfirmationRequest(
                        title: String(localized: "Remove from playlist?"),
                        message: String(localized: "“\(title)” will be removed from this playlist. This cannot be undone."),
                        confirm: String(localized: "Remove from Playlist")
                    ) {
                        Task {
                            // These wrappers return nil on success and the failure
                            // message otherwise, so the toast reports whichever came
                            // back rather than assuming the write landed.
                            if let failure = await LibraryActions.removeFromPlaylist(
                                playlistId: playlistBrowseId, setVideoId: setVideoId, videoId: vid
                            ) {
                                toast.show(String(localized: "Couldn't remove it — \(failure)"), kind: .failure)
                            } else {
                                toast.show(String(localized: "Removed from playlist"))
                            }
                        }
                    })
                }
            }
        }
        // Revert / upgrade are two halves of one decision, so they are offered on
        // opposite sides of it and never both. Upstream gates them on the
        // player's copy of the track specifically — a row opened from a list has
        // no stream to change, and a track playing off a file the listener saved
        // has nothing a substitute could replace. The controller holds both
        // answers so the menu cannot disagree with the resolution path about
        // what a revert means.
        if entry.id == controller.current?.id {
            if controller.canRevertToOriginal {
                Divider()
                Button("Revert to Original", systemImage: "arrow.uturn.backward") { controller.revertToOriginalSayingSo() }
            }
            if controller.canUpgradeQuality {
                Divider()
                Button("Upgrade Quality", systemImage: "arrow.up.to.line") { controller.upgradeQualitySayingSo() }
            }
        }
        if !entry.isLocal {
            downloadRow(entry)
        }
        if WebDavStore.shared.canUpload(path: entry.source, id: entry.id) {
            Button("Upload to WebDAV", systemImage: "arrow.up.doc") {
                toast.show(String(localized: "Uploading \(entry.title)…"), kind: .info)
                Task {
                    do {
                        let fileName = try await WebDavStore.shared.upload(
                            path: entry.source, title: entry.title, artist: entry.artist
                        )
                        toast.show(String(localized: "Uploaded \(fileName)"), kind: .success)
                    } catch {
                        toast.show(error.localizedDescription, kind: .failure)
                    }
                }
            }
        }
        if entry.canOpenAlbum {
            Button("Open Album", systemImage: "square.stack") { appModel.openAlbum(of: entry) }
        }
        if entry.canOpenArtist {
            OpenArtistAction(artist: entry.artist, artistId: entry.artistId)
        }
        if SongInfoLoader.supports(entry) {
            Button("Song Info…", systemImage: "info.circle") {
                SongInfoPresenter.shared.show(entry)
            }
        }
        ShareLink(item: shareURL) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        if showSleepTimer {
            SleepTimerMenu()
        }
        if showDebugLog {
            Button("Track Log…", systemImage: "doc.text.magnifyingglass") {
                toast.showTrackLog(entry)
            }
        }
    }

    private var shareURL: URL {
        if let vid = entry.videoId {
            return URL(string: "https://music.youtube.com/watch?v=\(vid)")!
        }
        return URL(string: "https://music.youtube.com")!
    }

    /// Upstream's `DownloadRow`: the one row that tells the truth about where
    /// this song's download is — queued (Cancel), running (Count), failed
    /// (Retry), saved (Delete) — instead of a Download button that lies the
    /// moment a download exists. The label is read when the menu opens; a
    /// context menu does not re-render live.
    @ViewBuilder
    private func downloadRow(_ entry: QueueEntry) -> some View {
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
            Button("Cancel Download", systemImage: "xmark.circle") {
                store.cancel(activeJob.id)
                toast.show(String(localized: "Cancelled \(entry.title)"))
            }
        } else if let failedJob {
            Button("Retry Download", systemImage: "arrow.clockwise") {
                // The same switch the fresh download shows: a retry can be
                // refused on metered data like anything else.
                switch store.download(entry) {
                case .started:
                    toast.show(String(localized: "Retrying \(entry.title)"))
                case .blockedByWifiOnly:
                    toast.show(String(localized: "Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data."), kind: .failure)
                case .alreadyExists:
                    toast.show(String(localized: "\(entry.title) is already downloading or downloaded"), kind: .info)
                case .ignoredLocalTrack:
                    break
                }
            }
        } else if let asset {
            Button("Delete Download", systemImage: "trash", role: .destructive) {
                let title = entry.title
                toast.requestConfirmation(ConfirmationRequest(
                    title: String(localized: "Delete the download?"),
                    message: String(localized: "“\(title)” will be removed from this device. It will download again when played."),
                    confirm: String(localized: "Delete Download")
                ) {
                    DownloadStore.shared.delete(asset.path)
                    toast.show(String(localized: "Deleted \(title)"))
                })
            }
        } else {
            Button("Download", systemImage: "arrow.down.to.line") {
                SongRatingActions.startDownload(entry, toast: toast)
            }
        }
    }
}

#if os(macOS)
/// macOS popover counterpart to `NowPlayingMoreMenuContent`. AppKit's `NSMenu`
/// strips `ControlGroup` and `systemImage` icons on borderless menus, so macOS
/// presents a compact SwiftUI popover with the same top Like / Dislike / Share
/// symbol bar and crisp SF Symbol icons on every row.
struct NowPlayingMorePopover: View {
    let entry: QueueEntry
    @Binding var isPresented: Bool
    @Binding var showSpeedPitch: Bool
    @Binding var showLyricsOffset: Bool
    @Binding var showPipeline: Bool
    @Binding var showOutputDevice: Bool
    @Binding var showMixView: Bool

    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast

    @State private var sleepExpanded = false
    @AppStorage("player_shows_artist") private var showsArtistPhoto = false

    var body: some View {
        let _ = LikeStore.shared.epoch
        let vid = entry.videoId
        let liked = vid.map { LibraryActions.cachedLike($0) == "LIKE" } ?? false
        let disliked = vid.map { LibraryActions.cachedLike($0) == "DISLIKE" } ?? false

        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                // Top 3-symbol action bar: Like, Dislike, Share.
                if auth.signedIn, let vid {
                    HStack(spacing: 6) {
                        popoverTopIcon(
                            systemImage: liked ? "star.fill" : "star",
                            label: liked ? String(localized: "Remove Like") : String(localized: "Like"),
                            active: liked
                        ) {
                            isPresented = false
                            Task { await SongRatingActions.toggleLike(videoId: vid, controller: controller, toast: toast) }
                        }

                        popoverTopIcon(
                            systemImage: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                            label: disliked ? String(localized: "Undo Dislike") : String(localized: "Dislike"),
                            active: disliked
                        ) {
                            isPresented = false
                            Task { await SongRatingActions.toggleDislike(videoId: vid, controller: controller, toast: toast) }
                        }

                        ShareLink(item: shareURL) {
                            Image(systemName: "square.and.arrow.up")
                                .scaledFont(size: 14, weight: .semibold)
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 34)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .help("Share")
                        .accessibilityLabel("Share")
                    }
                    .padding(.bottom, 4)
                } else {
                    ShareLink(item: shareURL) {
                        HStack(spacing: 10) {
                            Image(systemName: "square.and.arrow.up")
                                .scaledFont(size: 13, weight: .medium)
                                .frame(width: 18)
                            Text("Share")
                                .font(.system(size: 13))
                            Spacer()
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }

                Divider().padding(.vertical, 4)

                // Quality / format.
                if entry.id == controller.current?.id {
                    if controller.canUpgradeQuality {
                        popoverRow("Upgrade Quality", systemImage: "sparkles") {
                            controller.upgradeQualitySayingSo()
                        }
                    }
                    if controller.canRevertToOriginal {
                        popoverRow("Revert to Original", systemImage: "arrow.uturn.backward") {
                            controller.revertToOriginalSayingSo()
                        }
                    }
                    if controller.canUpgradeQuality || controller.canRevertToOriginal {
                        Divider().padding(.vertical, 4)
                    }
                }

                // Library & queue.
                popoverRow("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                    controller.playNext(entry)
                    toast.queueNotice(String(localized: "Playing next: \(entry.title)"))
                }
                popoverRow("Add to Queue", systemImage: "text.badge.plus") {
                    controller.addToQueue(entry)
                    toast.queueNotice(String(localized: "Added to queue: \(entry.title)"))
                }
                popoverRow("Start Radio", systemImage: "dot.radiowaves.left.and.right") {
                    controller.playRadio(entry)
                }
                if auth.signedIn, let vid {
                    popoverRow("Add to Playlist…", systemImage: "music.note.list") {
                        appModel.playlistPicker = PlaylistPickerRequest(videoId: vid, title: entry.title, cover: entry.thumbnailUrl)
                    }
                }
                if !entry.isLocal {
                    popoverDownloadRow
                }
                if let vid, StreamFileCache.shared.path(for: vid) != nil {
                    popoverRow("Remove from Cache", systemImage: "trash", destructive: true) {
                        Task { await StreamFileCache.shared.remove(vid) }
                        toast.show(String(localized: "Removed from cache"))
                    }
                }

                // Navigation.
                if entry.canOpenAlbum || entry.canOpenArtist {
                    Divider().padding(.vertical, 4)
                    if entry.canOpenAlbum {
                        popoverRow("Open Album", systemImage: "square.stack") { appModel.openAlbum(of: entry) }
                    }
                    // A collaboration credits several artists; a flat popover
                    // cannot nest a picker, so each credit gets its own row.
                    let credits = CreditedArtists.split(entry.artist, primaryArtistId: entry.artistId)
                    if credits.count > 1 {
                        ForEach(credits, id: \.name) { credit in
                            popoverRow("Open \(credit.name)", systemImage: "person.crop.circle") {
                                appModel.openArtist(named: credit.name, knownId: credit.browseId)
                            }
                        }
                    } else if entry.canOpenArtist {
                        popoverRow("Open Artist", systemImage: "person.crop.circle") {
                            appModel.openArtist(named: entry.artist, knownId: entry.artistId)
                        }
                    }
                }
                if SongInfoLoader.supports(entry) {
                    popoverRow("Song Info…", systemImage: "info.circle") {
                        SongInfoPresenter.shared.show(entry)
                    }
                }

                Divider().padding(.vertical, 4)

                // Player tools.
                if SongInfoLoader.supports(entry) {
                    popoverRow(
                        showsArtistPhoto ? "Show Artwork" : "Show Artist Photo",
                        systemImage: showsArtistPhoto ? "photo" : "person.crop.square"
                    ) { showsArtistPhoto.toggle() }
                }
                if controller.bestPartMs != nil, entry.id == controller.current?.id {
                    popoverRow("Skip to Best Part", systemImage: "forward.end") {
                        controller.skipToBestPart()
                    }
                }
                popoverRow("Track Log…", systemImage: "info.circle") {
                    toast.showTrackLog(entry)
                }

                // Inline expandable Sleep Timer.
                PopoverMenuRow(
                    title: controller.sleepTimerStatus.map { "Sleep timer · \($0)" } ?? "Sleep timer",
                    systemImage: "moon.zzz",
                    trailingSystemImage: sleepExpanded ? "chevron.down" : "chevron.forward"
                ) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        sleepExpanded.toggle()
                    }
                }
                if sleepExpanded {
                    VStack(alignment: .leading, spacing: 2) {
                        popoverRow("Sleep 15 min", systemImage: "clock") { controller.startSleepSayingSo(minutes: 15) }
                        popoverRow("Sleep 30 min", systemImage: "clock") { controller.startSleepSayingSo(minutes: 30) }
                        popoverRow("Sleep 45 min", systemImage: "clock") { controller.startSleepSayingSo(minutes: 45) }
                        popoverRow("Sleep 60 min", systemImage: "clock") { controller.startSleepSayingSo(minutes: 60) }
                        popoverRow("Stop after this track", systemImage: "stop.circle") { controller.startSleepAfterTrackSayingSo() }
                        if controller.sleepTimerStatus != nil {
                            popoverRow("Cancel timer", systemImage: "xmark.circle", destructive: true) {
                                controller.cancelSleepSayingSo()
                            }
                        }
                    }
                    .padding(.leading, 14)
                }

                // The same popup "Mixing" opens mid-blend, on the transition
                // still to come.
                if controller.automixEnabled {
                    popoverRow("Automix overview", systemImage: "waveform") {
                        DispatchQueue.main.async { showMixView = true }
                    }
                }
                popoverRow("Speed & Pitch…", systemImage: "gauge.with.needle") {
                    DispatchQueue.main.async { showSpeedPitch = true }
                }
                if !controller.displayedLyrics.isEmpty {
                    popoverRow("Lyrics Offset…", systemImage: "text.quote") {
                        DispatchQueue.main.async { showLyricsOffset = true }
                    }
                }
                popoverRow("Audio Output…", systemImage: "headphones") {
                    DispatchQueue.main.async { showOutputDevice = true }
                }
                popoverRow("Audio Pipeline…", systemImage: "waveform.path.ecg") {
                    DispatchQueue.main.async { showPipeline = true }
                }
            }
            .padding(8)
        }
        .frame(width: 244)
        .frame(maxHeight: 480)
    }

    private var shareURL: URL {
        if let vid = entry.videoId {
            return URL(string: "https://music.youtube.com/watch?v=\(vid)")!
        }
        return URL(string: "https://music.youtube.com")!
    }

    private func popoverTopIcon(
        systemImage: String,
        label: String,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .scaledFont(size: 14, weight: .semibold)
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(Color.primary.opacity(active ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func popoverRow(
        _ title: LocalizedStringKey,
        systemImage: String,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        PopoverMenuRow(title: title, systemImage: systemImage, destructive: destructive) {
            isPresented = false
            action()
        }
    }

    @ViewBuilder
    private var popoverDownloadRow: some View {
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
            popoverRow("Cancel Download", systemImage: "xmark.circle") {
                store.cancel(activeJob.id)
                toast.show(String(localized: "Cancelled \(entry.title)"))
            }
        } else if let failedJob {
            popoverRow("Retry Download", systemImage: "arrow.clockwise") {
                switch store.download(entry) {
                case .started:
                    toast.show(String(localized: "Retrying \(entry.title)"))
                case .blockedByWifiOnly:
                    toast.show(String(localized: "Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data."), kind: .failure)
                case .alreadyExists:
                    toast.show(String(localized: "\(entry.title) is already downloading or downloaded"), kind: .info)
                case .ignoredLocalTrack:
                    break
                }
            }
        } else if let asset {
            popoverRow("Delete Download", systemImage: "trash", destructive: true) {
                let title = entry.title
                toast.requestConfirmation(ConfirmationRequest(
                    title: String(localized: "Delete the download?"),
                    message: String(localized: "“\(title)” will be removed from this device. It will download again when played."),
                    confirm: String(localized: "Delete Download")
                ) {
                    DownloadStore.shared.delete(asset.path)
                    toast.show(String(localized: "Deleted \(title)"))
                })
            }
        } else {
            popoverRow("Download", systemImage: "arrow.down.to.line") {
                SongRatingActions.startDownload(entry, toast: toast)
            }
        }
    }
}

private struct PopoverMenuRow: View {
    let title: LocalizedStringKey
    let systemImage: String
    var destructive: Bool = false
    var trailingSystemImage: String? = nil
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .scaledFont(size: 13, weight: .medium)
                    .foregroundStyle(destructive ? Color.red : Color.primary.opacity(0.85))
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(destructive ? Color.red : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let trailingSystemImage {
                    Image(systemName: trailingSystemImage)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.10) : Color.clear)
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
#endif

/// The Now Playing `...` floating menu's content: a compact popover with a
/// horizontal `ControlGroup` of the three thumb-actions on top, then grouped
/// sections for everything else. Presented inside a SwiftUI `Menu`, which gives
/// the native floating menu card on both iOS and macOS — no sheet, no
/// scroll-offset bugs.
///
/// Sheet-presenting rows (Speed & Pitch, Lyrics Offset, Audio Output, Audio
/// Pipeline) set a `Binding` the caller owns, dispatched async so the menu
/// finishes dismissing before the sheet presents.
struct NowPlayingMoreMenuContent: View {
    let entry: QueueEntry
    @Binding var showSpeedPitch: Bool
    @Binding var showLyricsOffset: Bool
    @Binding var showPipeline: Bool
    @Binding var showOutputDevice: Bool
    @Binding var showMixView: Bool

    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast

    var body: some View {
        let _ = LikeStore.shared.epoch
        let vid = entry.videoId
        let liked = vid.map { LibraryActions.cachedLike($0) == "LIKE" } ?? false
        let disliked = vid.map { LibraryActions.cachedLike($0) == "DISLIKE" } ?? false

        // Top row: Like / Dislike / Share as a horizontal icon strip. Inside a
        // Menu, ControlGroup renders as the native 3-column top bar and keeps
        // the menu compact. Signed-out listeners get Share as a plain row.
        if auth.signedIn, let vid {
            ControlGroup {
                Button {
                    Task { await SongRatingActions.toggleLike(videoId: vid, controller: controller, toast: toast) }
                } label: {
                    Image(systemName: liked ? "star.fill" : "star")
                }
                .accessibilityLabel(liked ? String(localized: "Remove Like") : String(localized: "Like"))

                Button {
                    Task { await SongRatingActions.toggleDislike(videoId: vid, controller: controller, toast: toast) }
                } label: {
                    Image(systemName: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                }
                .accessibilityLabel(disliked ? String(localized: "Undo Dislike") : String(localized: "Dislike"))

                ShareLink(item: shareURL) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Share")
            }
        } else {
            ShareLink(item: shareURL) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
        Divider()

        // Quality / format — only for the track actually playing, same gate as
        // SongActionButtons: a row opened from a list has no stream to change.
        if entry.id == controller.current?.id {
            if controller.canUpgradeQuality {
                Button("Upgrade Quality", systemImage: "sparkles") {
                    controller.upgradeQualitySayingSo()
                }
            }
            if controller.canRevertToOriginal {
                Button("Revert to Original", systemImage: "arrow.uturn.backward") {
                    controller.revertToOriginalSayingSo()
                }
            }
            if controller.canUpgradeQuality || controller.canRevertToOriginal {
                Divider()
            }
        }

        // Library & queue.
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            controller.playNext(entry)
            toast.queueNotice(String(localized: "Playing next: \(entry.title)"))
        }
        Button("Add to Queue", systemImage: "text.badge.plus") {
            controller.addToQueue(entry)
            toast.queueNotice(String(localized: "Added to queue: \(entry.title)"))
        }
        Button("Start Radio", systemImage: "dot.radiowaves.left.and.right") {
            controller.playRadio(entry)
        }
        if auth.signedIn, let vid {
            Button("Add to Playlist…", systemImage: "music.note.list") {
                appModel.playlistPicker = PlaylistPickerRequest(videoId: vid, title: entry.title, cover: entry.thumbnailUrl)
            }
        }
        if !entry.isLocal {
            downloadRow
        }
        if let vid, StreamFileCache.shared.path(for: vid) != nil {
            Button("Remove from Cache", systemImage: "trash", role: .destructive) {
                Task { await StreamFileCache.shared.remove(vid) }
                toast.show(String(localized: "Removed from cache"))
            }
        }
        Divider()

        // Navigation.
        if entry.canOpenAlbum {
            Button("Open Album", systemImage: "square.stack") { appModel.openAlbum(of: entry) }
        }
        if entry.canOpenArtist {
            OpenArtistAction(artist: entry.artist, artistId: entry.artistId)
        }
        if SongInfoLoader.supports(entry) {
            Button("Song Info…", systemImage: "info.circle") {
                SongInfoPresenter.shared.show(entry)
            }
        }
        if entry.canOpenAlbum || entry.canOpenArtist {
            Divider()
        }

        // Player tools. Sheet rows dispatch async so the menu tears down
        // before the sheet presents.
        if controller.bestPartMs != nil, entry.id == controller.current?.id {
            Button("Skip to Best Part", systemImage: "forward.end") {
                controller.skipToBestPart()
            }
        }
        Button("Track Log…", systemImage: "info.circle") {
            toast.showTrackLog(entry)
        }
        SleepTimerMenu()
        // The same popup "Mixing" opens mid-blend, on the transition still to
        // come.
        if controller.automixEnabled {
            Button("Automix overview", systemImage: "waveform") {
                DispatchQueue.main.async { showMixView = true }
            }
        }
        Button("Speed & Pitch…", systemImage: "gauge.with.needle") {
            DispatchQueue.main.async { showSpeedPitch = true }
        }
        if !controller.displayedLyrics.isEmpty {
            Button("Lyrics Offset…", systemImage: "text.quote") {
                DispatchQueue.main.async { showLyricsOffset = true }
            }
        }
        Button("Audio Output…", systemImage: "headphones") {
            DispatchQueue.main.async { showOutputDevice = true }
        }
        Button("Audio Pipeline…", systemImage: "waveform.path.ecg") {
            DispatchQueue.main.async { showPipeline = true }
        }
    }

    private var shareURL: URL {
        if let vid = entry.videoId {
            return URL(string: "https://music.youtube.com/watch?v=\(vid)")!
        }
        return URL(string: "https://music.youtube.com")!
    }

    /// The same state-aware download row `SongActionButtons` uses: Cancel while
    /// queued/running, Retry on failure, Delete when saved, Download otherwise.
    @ViewBuilder
    private var downloadRow: some View {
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
            Button("Cancel Download", systemImage: "xmark.circle") {
                store.cancel(activeJob.id)
                toast.show(String(localized: "Cancelled \(entry.title)"))
            }
        } else if let failedJob {
            Button("Retry Download", systemImage: "arrow.clockwise") {
                switch store.download(entry) {
                case .started:
                    toast.show(String(localized: "Retrying \(entry.title)"))
                case .blockedByWifiOnly:
                    toast.show(String(localized: "Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data."), kind: .failure)
                case .alreadyExists:
                    toast.show(String(localized: "\(entry.title) is already downloading or downloaded"), kind: .info)
                case .ignoredLocalTrack:
                    break
                }
            }
        } else if let asset {
            Button("Delete Download", systemImage: "trash", role: .destructive) {
                let title = entry.title
                toast.requestConfirmation(ConfirmationRequest(
                    title: String(localized: "Delete the download?"),
                    message: String(localized: "“\(title)” will be removed from this device. It will download again when played."),
                    confirm: String(localized: "Delete Download")
                ) {
                    DownloadStore.shared.delete(asset.path)
                    toast.show(String(localized: "Deleted \(title)"))
                })
            }
        } else {
            Button("Download", systemImage: "arrow.down.circle") {
                SongRatingActions.startDownload(entry, toast: toast)
            }
        }
    }
}

/// One implementation of "rate the playing track" and "download it".
///
/// A context menu and the Mac's menu bar both act on the current track, and the
/// dislike rule — the second tap is an undo and must **not** skip — is exactly the
/// kind of rule that drifts when it is written twice. Same for the download
/// switches, whose four answers (started, refused on metered data, already there,
/// local track) each have their own answer to the listener.
@MainActor
enum SongRatingActions {
    /// The label, which is upstream's: the second tap is an undo and says so.
    static func likeTitle(_ videoId: String) -> String {
        LibraryActions.cachedLike(videoId) == "LIKE" ? String(localized: "Remove Like") : String(localized: "Like")
    }

    static func dislikeTitle(_ videoId: String) -> String {
        LibraryActions.cachedLike(videoId) == "DISLIKE" ? String(localized: "Undo Dislike") : String(localized: "Dislike")
    }

    static func toggleLike(videoId: String, controller: PlaybackController, toast: ToastCenter) async {
        // The optimistic write and its rollback live in
        // `LibraryActions.toggleLike`, and a refusal is said out loud instead of
        // being written to `_`.
        if let failure = await controller.toggleLikeAndWait(videoId: videoId) {
            toast.show(failure, kind: .failure)
        }
    }

    /// Thumb down, and move on if this is the track that is playing.
    ///
    /// The decision is `shouldSkipAfterDislike` in the shared module rather than
    /// anything written here, because it is a rule with an edge case — the second
    /// tap is an undo and must *not* skip — and the edge case is the whole reason
    /// the rule exists. The previous status is read before the write, so the answer
    /// describes what the track was and not what it became.
    static func toggleDislike(videoId: String, controller: PlaybackController, toast: ToastCenter) async {
        let wasDisliked = LibraryActions.cachedLike(videoId) == "DISLIKE"
        let previous = wasDisliked
            ? LikeStatus.dislike
            : (LibraryActions.cachedLike(videoId) == "LIKE" ? LikeStatus.like : .indifferent)
        let next = wasDisliked ? "INDIFFERENT" : "DISLIKE"
        if let failure = await controller.rateTrack(videoId: videoId, status: next) {
            toast.show(failure, kind: .failure)
            return
        }
        let currentId = controller.current?.videoId
        if DislikeSkipKt.shouldSkipAfterDislike(
            previousStatus: previous,
            targetVideoId: videoId,
            currentVideoId: currentId
        ) {
            controller.next()
        }
    }

    /// Ask for a download and say what came of it.
    static func startDownload(_ entry: QueueEntry, toast: ToastCenter) {
        switch DownloadStore.shared.download(entry) {
        case .started:
            toast.show(String(localized: "Downloading \(entry.title)"))
        case .blockedByWifiOnly:
            toast.show(String(localized: "Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data."), kind: .failure)
        case .alreadyExists:
            toast.show(String(localized: "\(entry.title) is already downloading or downloaded"), kind: .info)
        case .ignoredLocalTrack:
            break
        }
    }
}

/// The card iOS draws above a lifted row's actions, the way Apple Music does:
/// artwork big enough to recognise, then the title and its second line.
///
/// System context menus take an arbitrary view here, and every song, album and
/// playlist menu in the app passes through the modifiers below, so a long press
/// looks the same wherever the row lives.
struct ContextMenuPreview: View {
    var artworkUrl: String?
    var artworkData: Data?
    var title: String
    var subtitle: String?
    /// Artists are drawn round and everything else square, as in the app.
    var roundArtwork: Bool = false

    /// 280 wide, less the 16pt padding either side: the sleeve is the card.
    private let side: CGFloat = 248

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ArtworkView(url: artworkUrl, data: artworkData, side: side)
                .clipShape(roundArtwork
                    ? AnyShape(.circle)
                    : AnyShape(.rect(cornerRadius: 12, style: .continuous)))
                .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(16)
        .frame(width: 280, alignment: .leading)
    }

    init(artworkUrl: String?, artworkData: Data? = nil, title: String, subtitle: String?, roundArtwork: Bool = false) {
        self.artworkUrl = artworkUrl
        self.artworkData = artworkData
        self.title = title
        self.subtitle = subtitle
        self.roundArtwork = roundArtwork
    }

    init(entry: QueueEntry) {
        self.init(
            artworkUrl: entry.thumbnailUrl, artworkData: entry.artworkData,
            title: entry.title, subtitle: entry.artist
        )
    }

    init(card: ShelfCard, roundArtwork: Bool = false) {
        self.init(
            artworkUrl: card.thumbnailUrl, title: card.title,
            subtitle: card.subtitle, roundArtwork: roundArtwork
        )
    }
}

extension View {
    /// A menu with an Apple Music style lift preview on iOS.
    ///
    /// macOS keeps the plain right-click menu: its context menus are a pointer
    /// gesture with no lift, and the preview view has nothing to attach to.
    @ViewBuilder
    func liftPreview<Menu: View, Preview: View>(
        @ViewBuilder menu: () -> Menu,
        @ViewBuilder preview: () -> Preview
    ) -> some View {
        #if os(iOS)
        contextMenu(menuItems: menu, preview: preview)
        #else
        contextMenu(menuItems: menu)
        #endif
    }

    /// The shared song actions, with the lifted sleeve on iOS.
    func songContextMenu(
        _ entry: QueueEntry,
        playlistBrowseId: String? = nil,
        playlistOwned: Bool = false
    ) -> some View {
        liftPreview {
            SongActionButtons(
                entry: entry, playlistBrowseId: playlistBrowseId,
                setVideoId: entry.setVideoId, playlistOwned: playlistOwned
            )
        } preview: {
            ContextMenuPreview(entry: entry)
        }
    }

    /// A shelf card's actions: the track menu when the card is a track, the
    /// browse menu (play, shuffle, pin, save) when it is a collection.
    func shelfCardContextMenu(_ card: ShelfCard, roundArtwork: Bool = false) -> some View {
        liftPreview {
            ShelfCardActionButtons(card: card)
        } preview: {
            ContextMenuPreview(card: card, roundArtwork: roundArtwork)
        }
    }
}

/// A shelf card's actions, whichever kind of card it is: a card carrying a
/// video id is a track and gets the track menu; everything else is a
/// collection and gets play/shuffle/pin/save.
struct ShelfCardActionButtons: View {
    let card: ShelfCard

    var body: some View {
        if let videoId = card.videoId, !videoId.isEmpty {
            SongActionButtons(entry: QueueEntry.youtube(
                videoId: videoId, title: card.title, artist: card.subtitle ?? "",
                thumbnailUrl: card.thumbnailUrl, isExplicit: card.isExplicit
            ))
        } else {
            BrowseActionButtons(card: card)
        }
    }
}

struct BrowseActionButtons: View {
    let card: ShelfCard
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        if let videoId = card.videoId, !videoId.isEmpty {
            let entry = QueueEntry.youtube(
                videoId: videoId, title: card.title, artist: card.subtitle ?? "",
                thumbnailUrl: card.thumbnailUrl, isExplicit: card.isExplicit
            )
            Button("Play", systemImage: "play.fill") { controller.playRadio(entry) }
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { controller.playNext(entry) }
            Button("Add to Queue", systemImage: "text.badge.plus") { controller.addToQueue(entry) }
        }
        if let browseId = card.browseId, !browseId.isEmpty {
            #if os(macOS)
            Button("Open in New Window", systemImage: "macwindow.badge.plus") {
                openWindow(
                    id: MacBrowseWindow.sceneID,
                    value: MacBrowseWindowRoute.detail(browseId: browseId, title: card.title)
                )
            }
            #endif
            if browseId.hasPrefix("UC") {
                // Upstream leaves artists out of the browse menu entirely
                // (MainActivity.kt:1851) — there is nothing to download, pin,
                // rename or save about a channel from a card. Ours keeps the
                // one action a card can honestly offer, because a context
                // menu with no rows is worse than a short one.
                Button("Open", systemImage: "arrow.up.right.square") {
                    appModel.openPage(browseId: browseId, title: card.title)
                }
            } else {
                browseRows(browseId)
            }
        }
    }

    @ViewBuilder
    private func browseRows(_ browseId: String) -> some View {
        Button("Open", systemImage: "arrow.up.right.square") {
            appModel.openPage(browseId: browseId, title: card.title)
        }
        Button("Play", systemImage: "play.fill") {
            Task { await playCollection(browseId, shuffle: false) }
        }
        Button("Shuffle", systemImage: "shuffle") {
            Task { await playCollection(browseId, shuffle: true) }
        }
        // Pinning is a local list of ids, not an account write — upstream
        // offers it signed out too, and only for playlists
        // (MainActivity.kt:4672).
        if isPlaylist(browseId) {
            let pinned = PlatformSettings.shared.getString(key: "pinned_playlists", default: "")
                .split(separator: ",").map(String.init)
            Button(pinned.contains(browseId) ? "Unpin" : "Pin", systemImage: pinned.contains(browseId) ? "pin.slash" : "pin") {
                if !PlaylistPinning.toggle(browseId: browseId) {
                    appModel.pinLimitAlert = true
                }
            }
        }
        if auth.signedIn {
            if browseId.hasPrefix("VL") || browseId.hasPrefix("PL") {
                Button("Rename Playlist…", systemImage: "pencil") {
                    appModel.playlistRename = PlaylistRenameRequest(browseId: browseId, title: card.title)
                }
            }
            if browseId.hasPrefix("VL") || browseId.hasPrefix("MPRE") || browseId.hasPrefix("OLAK") {
                Button("Save to Library", systemImage: "plus.app") {
                    Task {
                        let pid = browseId.hasPrefix("VL") ? String(browseId.dropFirst(2)) : browseId
                        let failure = await LibraryActions.ratePlaylist(playlistId: pid, saved: true)
                        toast.libraryEdit(failure, done: String(localized: "Saved to Library"))
                    }
                }
            }
            // Albums and playlists can load their tracks through the same
            // browse path Play uses, so the whole collection can be filed to
            // a playlist from the card without opening the page first.
            if browseId.hasPrefix("MPRE") || browseId.hasPrefix("OLAK")
                || browseId.hasPrefix("VL") || browseId.hasPrefix("PL") {
                Button("Add to Playlist…", systemImage: "music.note.list") {
                    Task { await addCollectionToPlaylist(browseId) }
                }
            }
        }
        downloadRow(browseId)
        // Album and playlist only, like upstream's share gate
        // (MainActivity.kt:4747): a channel link is not a thing to pass
        // around, and the other browse kinds have no page of their own.
        if isPlaylist(browseId) {
            ShareLink(item: URL(string: "https://music.youtube.com/playlist?list=\(browseId.hasPrefix("VL") ? String(browseId.dropFirst(2)) : browseId)")!) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        } else if browseId.hasPrefix("MPRE") || browseId.hasPrefix("OLAK") {
            ShareLink(item: URL(string: "https://music.youtube.com/browse/\(browseId)")!) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
    }

    private func isPlaylist(_ browseId: String) -> Bool {
        browseId.hasPrefix("VL") || browseId.hasPrefix("PL")
    }

    /// Shared with the release page's overflow — see [CollectionDownloadActions].
    private func downloadRow(_ browseId: String) -> some View {
        CollectionDownloadActions(browseId: browseId, title: card.title)
    }

    private func playCollection(_ browseId: String, shuffle: Bool) async {
        guard let page = try? await InnertubeDetail.shared.browse(browseId: browseId) else { return }
        let entries = page.songs.map { $0.asEntry(fallbackArt: page.thumbnailUrl) }
        if !entries.isEmpty {
            controller.play(entries, context: page.title, contextID: browseId, shuffleRequested: shuffle || controller.shuffleEnabled, shuffleStart: true)
        }
    }

    /// Loads every page of the collection's tracks, then opens the shared picker with every song in order.
    private func addCollectionToPlaylist(_ browseId: String) async {
        toast.queueNotice(String(localized: "Loading all songs…"))
        let videoIds: [String]
        do {
            videoIds = try await LibraryActions.collectionVideoIds(browseId: browseId)
        } catch is CancellationError {
            return
        } catch {
            toast.show(String(localized: "Couldn't load \(card.title)"), kind: .failure)
            return
        }
        guard !videoIds.isEmpty else {
            toast.show(String(localized: "There are no playable songs to add."), kind: .failure)
            return
        }
        appModel.playlistPicker = PlaylistPickerRequest(videoIds: videoIds, title: card.title, covers: [card.thumbnailUrl])
    }
}

/// Upstream's download-all row carries the collection's state in its label
/// (BrowseActionsSheet.kt:259), and a downloaded collection offers its delete
/// (:309). The label is read when the menu opens — a context menu does not
/// re-render live — and downloading again over an existing collection is a
/// re-sync, which the store dedupes. Shared by the browse menu and the
/// release page's overflow.
struct CollectionDownloadActions: View {
    let browseId: String
    let title: String
    @Environment(ToastCenter.self) private var toast

    var body: some View {
        let store = DownloadStore.shared
        let owner = store.collections.first { $0.browseId == browseId }
        let downloading = owner.map { downloadOwner in
            store.jobs.contains { downloadOwner.requests.contains($0.id) && ($0.status == .queued || $0.status == .running) }
        } ?? false
        let requests = owner?.requests ?? []
        let downloadedCount = store.savedEntries(for: browseId).count
        let downloaded = !requests.isEmpty && downloadedCount == requests.count
        let stateLabel = downloading ? String(localized: "Waiting") : downloaded ? String(localized: "Downloaded") : nil

        Button {
            Task {
                switch await DownloadStore.shared.downloadCollection(browseId: browseId) {
                case .started:
                    toast.show(String(localized: "Downloading \(title)"))
                case .blockedByWifiOnly:
                    toast.show(String(localized: "Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data."), kind: .failure)
                case .alreadyExists:
                    toast.show(String(localized: "\(title) is already downloading or downloaded"), kind: .info)
                case .ignoredLocalTrack:
                    break
                }
            }
        }
        label: {
            HStack {
                Label("Download All", systemImage: "arrow.down.to.line")
                Spacer()
                if let stateLabel {
                    Text(stateLabel).foregroundStyle(.secondary)
                }
            }
        }

        if let owner, !downloading, owner.requests.allSatisfy({ request in
            store.jobs.first { $0.id == request }?.status != .failed
        }) {
            Button("Delete Download", systemImage: "trash", role: .destructive) {
                toast.requestConfirmation(ConfirmationRequest(
                    title: String(localized: "Delete the download?"),
                    message: String(localized: "The downloaded songs from “\(title)” will be removed from this device and will stream again when played."),
                    confirm: String(localized: "Delete Download")
                ) {
                    DownloadStore.shared.removeOwner(owner.id)
                    toast.show(String(localized: "Deleted \(title)"))
                })
            }
        }
    }
}

struct PlaylistPickerRequest: Identifiable {
    let id = UUID()
    let videoIds: [String]
    let title: String
    /// What is being added, to be seen at the head of the sheet.
    let covers: [String]

    init(videoIds: [String], title: String, covers: [String?] = []) {
        self.videoIds = videoIds
        self.title = title
        var seen = Set<String>()
        self.covers = Array(covers.compactMap { $0 }.filter { seen.insert($0).inserted }.prefix(3))
    }

    /// Single-song convenience, kept so every existing call site — including
    /// those passing an empty videoId just to create a playlist — works as-is.
    init(videoId: String, title: String, cover: String? = nil) {
        self.init(videoIds: videoId.isEmpty ? [] : [videoId], title: title, covers: [cover])
    }
}

private struct PlaylistPickerHost: ViewModifier {
    let active: Bool
    @Environment(AppModel.self) private var appModel

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { active ? appModel.playlistPicker : nil },
            set: { if active && $0 == nil { appModel.playlistPicker = nil } }
        )) { request in
            PlaylistPickerView(request: request).toastHost()
        }
    }
}

extension View {
    /// Hosts the playlist picker. A covered view can't present a sheet, so the
    /// iPhone player hosts its own and the root stands down while it is up.
    func playlistPickerHost(active: Bool = true) -> some View {
        modifier(PlaylistPickerHost(active: active))
    }
}

struct PlaylistPickerView: View {
    let request: PlaylistPickerRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast
    @State private var playlists: [UserPlaylistDTO] = []
    @State private var loading = true
    /// The new playlist's own fields are open.
    @State private var creating = false
    @FocusState private var naming: Bool
    @State private var title = ""
    @State private var privacy = "PRIVATE"
    @State private var error: String?
    /// Several at once (upstream v1.8): tick the playlists, then Add.
    @State private var selected: Set<String> = []
    @State private var adding = false
    /// Finds a playlist by name, narrowing the list as it is typed. Ticks on
    /// playlists the search hides are kept — the selection is a set of ids,
    /// not of rows — so a search cannot quietly drop one already chosen
    /// (upstream's `PlaylistSearchField`).
    @State private var query = ""

    /// The playlists the search currently shows.
    private var shownPlaylists: [UserPlaylistDTO] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return playlists }
        return playlists.filter { list in
            words.allSatisfy { list.title.localizedStandardContains($0) }
        }
    }

    /// Opened only to make a playlist, with nothing to put in one.
    private var onlyCreates: Bool { request.videoIds.isEmpty }

    /// One song by its title, many by their number.
    private var addingLabel: String {
        request.videoIds.count > 1 ? String(localized: "\(request.videoIds.count) songs") : request.title
    }

    var body: some View {
        VStack(spacing: 0) {
            head
            if onlyCreates {
                newPlaylist.padding(.horizontal, 20)
                problem
                Spacer(minLength: 20)
            } else {
                search
                ScrollView {
                    LazyVStack(spacing: 0) {
                        newPlaylist
                        list
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 16)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { foot }
            }
        }
        .interactiveDismissDisabled(adding)
        .task {
            guard !onlyCreates else { creating = true; naming = true; return }
            playlists = await LibraryActions.userPlaylists()
            loading = false
        }
        #if os(macOS)
        .frame(width: 420, height: onlyCreates ? 250 : 600)
        #else
        .presentationDetents(onlyCreates ? [.medium] : [.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private var head: some View {
        HStack(spacing: 14) {
            if !onlyCreates { CoverStack(covers: request.covers, side: 54) }
            VStack(alignment: .leading, spacing: 2) {
                Text(onlyCreates ? "New Playlist" : "Add to Playlist")
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                if !onlyCreates, !addingLabel.isEmpty {
                    Text(addingLabel)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            SheetCloseButton(label: String(localized: "Cancel")) { dismiss() }
                .disabled(adding)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    private var search: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find a playlist", text: $query)
                .textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear playlist search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(.quaternary.opacity(0.6), in: Capsule())
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    /// Opens in place, so naming one never leaves the list.
    @ViewBuilder
    private var newPlaylist: some View {
        if creating {
            VStack(spacing: 0) {
                TextField("Title", text: $title)
                    .textFieldStyle(.plain)
                    .font(.body.weight(.medium))
                    .focused($naming)
                    .onSubmit(createPlaylist)
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                Divider().padding(.leading, 14)
                HStack {
                    Picker("Privacy", selection: $privacy) {
                        Text("Private").tag("PRIVATE")
                        Text("Unlisted").tag("UNLISTED")
                        Text("Public").tag("PUBLIC")
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    Button("Create", action: createPlaylist)
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || adding)
                }
                .padding(.horizontal, 14)
                .frame(height: 52)
            }
            .sheetCard()
            .padding(.vertical, 6)
            .transition(.opacity)
        } else if query.isEmpty {
            Button {
                withAnimation(.snappy(duration: 0.25)) { creating = true }
                naming = true
            } label: {
                row(title: String(localized: "New Playlist"), subtitle: "") {
                    Image(systemName: "plus")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(.tint)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary.opacity(0.7))
                } mark: { EmptyView() }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var list: some View {
        if loading {
            ForEach(0..<6, id: \.self) { _ in
                HStack(spacing: 12) {
                    SkeletonBlock(height: 48).frame(width: 48)
                    SkeletonBlock(height: 14).frame(width: 160)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
        } else if shownPlaylists.isEmpty {
            Text(playlists.isEmpty
                ? String(localized: "No playlists yet")
                : String(localized: "No playlists match “\(query.trimmingCharacters(in: .whitespaces))”."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
        }
        ForEach(shownPlaylists) { list in
            let on = selected.contains(list.playlistId)
            Button {
                Haptics.play(.tap)
                if on { selected.remove(list.playlistId) } else { selected.insert(list.playlistId) }
            } label: {
                row(title: list.title, subtitle: Self.size(list.subtitle)) {
                    ArtworkView(url: list.thumbnailUrl, data: nil, side: 48, fill: true)
                } mark: {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .symbolRenderingMode(on ? .palette : .monochrome)
                        .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.tertiary), .tint)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .buttonStyle(.plain)
            .disabled(adding)
            .accessibilityAddTraits(on ? .isSelected : [])
        }
    }

    private func row<Art: View, Mark: View>(
        title: String, subtitle: String, @ViewBuilder art: () -> Art, @ViewBuilder mark: () -> Mark
    ) -> some View {
        HStack(spacing: 12) {
            art()
                .frame(width: 48, height: 48)
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                if !subtitle.isEmpty {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            mark()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .modifier(SheetRowHover())
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// Comes up with the first tick.
    @ViewBuilder
    private var foot: some View {
        VStack(spacing: 0) {
            problem
            if !selected.isEmpty {
                Button(action: addToSelected) {
                    Group {
                        if adding { ProgressView().controlSize(.small) }
                        else { Text(selected.count > 1 ? "Add to \(selected.count)" : "Add") }
                    }
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(adding)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background { if !selected.isEmpty || error != nil { Rectangle().fill(.bar).ignoresSafeArea() } }
        .animation(.snappy(duration: 0.25), value: selected.isEmpty)
    }

    @ViewBuilder
    private var problem: some View {
        if let error {
            Text(error)
                .font(.callout)
                .foregroundStyle(.red)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.top, 12)
        }
    }

    /// The number of songs alone: every playlist here is the listener's own, so
    /// their name on each row says nothing.
    private static func size(_ subtitle: String) -> String {
        subtitle.components(separatedBy: "•").last?.trimmingCharacters(in: .whitespaces) ?? subtitle
    }

    /// Creates the playlist with every song in order, then dismisses. A
    /// failure stays on screen naming what went wrong.
    private func createPlaylist() {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        adding = true
        error = nil
        let selectedPrivacy = privacy
        let ids = request.videoIds
        Task {
            guard let json = await LibraryActions.createPlaylist(
                title: name, privacy: selectedPrivacy, videoIds: ids
            ), let created = try? JSONDecoder().decode(CreatedPlaylist.self, from: Data(json.utf8)) else {
                adding = false
                let message = String(localized: "Couldn't create \(name).")
                error = message
                toast.show(message, kind: .failure)
                return
            }
            adding = false
            if created.failed > 0 {
                toast.show(String(localized: "Created \(name), but \(created.failed) songs couldn't be added"), kind: .failure)
            } else if ids.isEmpty {
                toast.show(String(localized: "Created \(name)"))
            } else {
                toast.show(String(localized: "Added to \(name)"))
            }
            NotificationCenter.default.post(name: .libraryPlaylistsChanged, object: nil)
            dismiss()
        }
    }

    /// Adds every song to every ticked playlist, one playlist after another: a
    /// burst of parallel edits is what YouTube answers with a rate limit. Stays
    /// open naming any playlist that refused; adding again there only sends the
    /// songs it is still missing.
    private func addToSelected() {
        guard !request.videoIds.isEmpty else {
            error = String(localized: "There are no playable songs to add.")
            return
        }
        adding = true
        error = nil
        let ids = playlists.map(\.playlistId).filter(selected.contains)
        let videoIds = request.videoIds
        Task {
            var failures: [String] = []
            var added = 0
            for playlistId in ids {
                let outcome = await LibraryActions.addToPlaylist(playlistId: playlistId, videoIds: videoIds)
                added += outcome.added
                if outcome.failure != nil { failures.append(playlistId) }
            }
            adding = false
            if failures.isEmpty {
                if added == 0 {
                    toast.show(String(localized: "Already in the playlist"), kind: .info)
                } else if ids.count == 1 {
                    toast.show(String(localized: "Added to playlist"))
                } else {
                    toast.show(String(localized: "Added to \(ids.count) playlists"))
                }
                NotificationCenter.default.post(name: .libraryPlaylistsChanged, object: nil)
                dismiss()
            } else {
                let names = playlists.filter { failures.contains($0.playlistId) }.map(\.title)
                let message = String(localized: "Couldn't add to \(names.joined(separator: ", "))")
                error = message
                selected = Set(failures)
                toast.show(message, kind: .failure)
            }
        }
    }

    private struct CreatedPlaylist: Decodable {
        let playlistId: String
        let failed: Int
    }
}

/// The pointer's place on a list drawn without one of its own.
private struct SheetRowHover: ViewModifier {
    @State private var over = false
    func body(content: Content) -> some View {
        content
            .background(.primary.opacity(over ? 0.06 : 0), in: .rect(cornerRadius: 10, style: .continuous))
            .onHover { over = $0 }
    }
}

/// The choices, for any menu headed by the sleep timer.
struct SleepTimerOptions: View {
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        ForEach([15, 30, 45, 60], id: \.self) { minutes in
            Button(Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide))) {
                controller.startSleepSayingSo(minutes: minutes)
            }
        }
        Button("Stop after this track", systemImage: controller.sleepAfterTrack ? "checkmark" : "stop.circle") {
            controller.startSleepAfterTrackSayingSo()
        }
        if controller.sleepDeadline != nil || controller.sleepAfterTrack {
            Divider()
            Button("Cancel timer", systemImage: "xmark.circle", role: .destructive) {
                controller.cancelSleepSayingSo()
            }
        }
    }
}

struct SleepTimerMenu: View {
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        Menu {
            SleepTimerOptions()
        } label: {
            if let status = controller.sleepTimerStatus {
                Label("Sleep timer · \(status)", systemImage: "moon.zzz")
            } else {
                Label("Sleep timer", systemImage: "moon.zzz")
            }
        }
    }
}

struct PlaylistRenameRequest: Identifiable {
    let id = UUID()
    let browseId: String
    let title: String
}

struct RenamePlaylistAlert: View {
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast
    @State private var title = ""

    var body: some View {
        TextField("Title", text: $title)
            .onAppear { title = appModel.playlistRename?.title ?? "" }
        Button("Save") {
            if let req = appModel.playlistRename {
                let name = title
                Task {
                    let failure = await LibraryActions.renamePlaylist(playlistId: req.browseId, title: name)
                    toast.libraryEdit(failure, done: String(localized: "Playlist renamed"))
                }
            }
            appModel.playlistRename = nil
        }
        Button("Cancel", role: .cancel) { appModel.playlistRename = nil }
    }
}

/// Upstream `ConfirmationAlert`: a two-action confirmation in the Apple idiom.
///
/// Presented from `ToastHost` via a `ConfirmationRequest` (see `ToastCenter`),
/// because the destructive actions it guards — remove from playlist, clear
/// queue, delete download — are raised from song menus whose content is torn
/// down on tap. Title names the action, the message names what is lost, and the
/// destructive button carries the verb — so the reader never confirms a
/// sentence they did not read.
struct ConfirmationDialog<ConfirmLabel: View>: View {
    let title: String
    let message: String
    let destructive: Bool
    @ViewBuilder let confirmLabel: () -> ConfirmLabel
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    /// Convenience for the common text-labelled case.
    init(
        title: String,
        message: String,
        confirm: String,
        destructive: Bool = true,
        onConfirm: @escaping () -> Void
    ) where ConfirmLabel == Text {
        self.title = title
        self.message = message
        self.destructive = destructive
        self.confirmLabel = { Text(confirm) }
        self.onConfirm = onConfirm
    }

    init(
        title: String,
        message: String,
        destructive: Bool = true,
        onConfirm: @escaping () -> Void,
        @ViewBuilder confirmLabel: @escaping () -> ConfirmLabel
    ) {
        self.title = title
        self.message = message
        self.destructive = destructive
        self.confirmLabel = confirmLabel
        self.onConfirm = onConfirm
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(action: { onConfirm(); dismiss() }) {
                    confirmLabel()
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(destructive ? .red : .accentColor)
                Button("Cancel", role: .cancel) { dismiss() }
                    .frame(maxWidth: .infinity)
            }
            .padding(20)
            .navigationTitle("Confirm")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 340, minHeight: 220)
        #endif
    }
}

/// Upstream song-menu "Track Log": the last playback-engine events for one track.
///
/// The lines are the real `PlaybackDebugLog` ring filtered to this track's
/// identifiers — the same lines "Copy Log" used to copy whole — newest last, so
/// the story of a resolve/upgrade/swap reads top to bottom. A track the engine
/// has never touched has no lines, and says so rather than showing a sample.
struct TrackLogSheet: View {
    let entry: QueueEntry
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast

    var body: some View {
        NavigationStack {
            Group {
                if lines.isEmpty {
                    ContentUnavailableView(
                        "No log lines for this track",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text("The engine has not logged anything about “\(entry.title)” yet.")
                    )
                } else {
                    List(lines, id: \.self) { line in
                        Text(line)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    #if os(iOS)
                    .listStyle(.plain)
                    #endif
                }
            }
            .navigationTitle("Track Log")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if !lines.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Copy") {
                            PlayerParity.copyToPasteboard(lines.joined(separator: "\n"))
                            toast.show(String(localized: "Track log copied"))
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }

    /// Every ring line that names this track, oldest first.
    ///
    /// Matched on both the YouTube id and the queue id because the engine logs
    /// whichever identifier the decision was made with — a resolve names the
    /// videoId, a queue move the entry id — and matching one would drop the
    /// other's half of the story.
    private var lines: [String] {
        let dump = PlaybackDebugLog.shared.dump()
        guard !dump.isEmpty else { return [] }
        let needles = [entry.videoId, entry.id].compactMap { $0 }.filter { !$0.isEmpty }
        return dump.split(separator: "\n").map(String.init).filter { line in
            needles.contains { line.contains($0) }
        }
    }
}

/// Upstream `SpotifyCanvasAuthScreen`: the full Canvas setup, Apple Settings style.
///
/// The `sp_dc` cookie (persisted through the shared settings like the rest of
/// the canvas configuration), plus the two switches upstream puts on the same
/// screen: auto-hide the motion art when the still sleeve tells the story, and
/// prefer Spotify's catalogue when looking motion art up. The lookup itself runs
/// in the shared `CanvasBridge`, which reads these same keys — so these rows
/// steer the selection logic rather than duplicating it.
struct SpotifyCanvasSettingsView: View {
    @State private var cookie = PlatformSettings.shared.getString(key: "spotify_spdc_token", default: "")
    @State private var autoHide = PlatformSettings.shared.getBoolean(key: "canvas_autohide", default: false)
    @State private var prioritizeSpotify = PlatformSettings.shared.getBoolean(key: "prioritize_spotify_canvas", default: false)

    /// Whether motion art should play over this track right now.
    ///
    /// The still sleeve wins when auto-hide is on and nothing is moving — the
    /// caller decides what "nothing is moving" means for the artwork it holds.
    static func shouldShowCanvas(hasCanvasURL: Bool) -> Bool {
        guard PlatformSettings.shared.getBoolean(key: "animated_canvas", default: true) else { return false }
        if PlatformSettings.shared.getBoolean(key: "canvas_autohide", default: false), !hasCanvasURL {
            return false
        }
        return hasCanvasURL
    }

    var body: some View {
        Form {
            Section {
                SecureField("sp_dc cookie", text: $cookie)
                    #if os(iOS)
                    .textContentType(.password)
                    #endif
            } header: {
                Text("Spotify Cookie")
            } footer: {
                Text("Paste the sp_dc cookie from an open Spotify web session. BitChord uses it only to look up looping motion art. Leave blank to skip.")
            }
            Section {
                Toggle("Auto-hide motion art", isOn: $autoHide)
                Toggle("Prefer Spotify catalogue", isOn: $prioritizeSpotify)
            } footer: {
                Text("Auto-hide keeps the still sleeve when no motion clip was found. Prefer Spotify asks Spotify's catalogue first when looking one up.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Spotify Canvas")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onChange(of: cookie) { _, value in AppSettings.shared.setSpotifySpdc(value: value) }
        .onChange(of: autoHide) { _, value in PlatformSettings.shared.putBoolean(key: "canvas_autohide", value: value) }
        .onChange(of: prioritizeSpotify) { _, value in PlatformSettings.shared.putBoolean(key: "prioritize_spotify_canvas", value: value) }
    }
}
