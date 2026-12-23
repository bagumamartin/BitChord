import SwiftUI
import BitChordShared

// Downloads, music already on the device, and the cache.
extension SettingsView {
    func buildStorageRows(_ rows: inout SettingsRows) {
        rows.group("Downloads")
        rows.row("Download Quality", "bitrate", "lossless", "flac", "offline") {
            SettingsPicker("Quality", selection: $downloadQuality) {
                AudioQualityOption.choices(AudioQualityOption.download)
            }
        }
        rows.row("Download over Cellular", "wifi only", "wi-fi only", "hotspot", "mobile data") {
            Toggle(MeteredNetwork.downloads, isOn: Binding(
                get: { !wifiOnlyDownloads }, set: { wifiOnlyDownloads = !$0 }
            ))
        }
        rows.row("Copy Downloads to Music Folder", "export", "files", "shared", "other apps") {
            SettingsToggle("Copy Downloads to Music Folder", detail: "So other apps can play them", isOn: $exportDownloads)
        }
        rows.row("Download Liked Songs", "liked", "likes", "heart", "automatic") {
            DownloadLikedSongsToggle()
        }
        rows.row("Keep Playlists Updated", "sync", "playlists", "automatic", "new songs") {
            KeepPlaylistsUpdatedToggle()
        }
        // Playlists with more new songs than the sync may fetch without
        // asking wait here for the listener's answer.
        for approval in DownloadSync.shared.pendingApprovals where !approval.isHeld {
            rows.row("\(approval.title) has \(approval.newCount) new songs", "sync", "approval", "new songs") {
                DownloadSyncApprovalRow(approval: approval)
            }
        }

        #if os(macOS)
        rows.group("Music on This Mac")
        #else
        rows.group("Music on This Device")
        #endif
        rows.row("Folder", "local music", "library", "scan", "files") {
            #if os(macOS)
            LabeledContent("Folder") {
                if let localFolderName { Text(localFolderName) }
                Button("Choose…", action: pickLocalFolder)
            }
            #else
            Button(action: pickLocalFolder) {
                LabeledContent("Folder") {
                    Text(localFolderName ?? String(localized: "Choose…"))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #endif
        }
        rows.row("Hide Clips and Recordings", "filter non-music", "podcast", "ringtone", "voice", when: localFolderName != nil) {
            SettingsToggle("Hide Clips and Recordings", detail: "Leaves out ringtones, voice notes and very short files", isOn: $filterNonMusic)
        }
        rows.row("Remove Folder", "forget", "local music", when: localFolderName != nil) {
            Button("Remove Folder", role: .destructive) {
                LocalLibrary.shared.forgetFolder()
                withAnimation { localFolderName = nil }
            }
        }

        rows.group("Cache", footer: "Songs you play are kept so they start at once next time.")
        rows.row("Song Cache Limit", "storage", "disk", "space", "size", "unlimited") {
            SettingsPicker("Limit", selection: cacheLimit) {
                ForEach(cacheChoices, id: \.self) { Text(Self.formatCache($0)).tag($0) }
                Divider()
                Text("Unlimited").tag(0)
            }
        }
        rows.row("Show Cached Songs in Library", "folder", "cached") {
            Toggle("Show in Library", isOn: $showCachedSongs)
        }
        rows.row("Clear Song Cache", "free space", "delete", "storage") {
            clearRow("Song Cache", clear: "Clear Song Cache", size: songCacheBytes, empty: songCacheBytes == 0) {
                confirmClearSongCache = true
            }
        }
        rows.row("Clear Image Cache", "artwork", "free space", "delete", "storage") {
            clearRow("Image Cache", clear: "Clear Image Cache", size: nil, empty: imageCacheCleared) {
                confirmClearImageCache = true
            }
        }
    }

    /// The Mac names the cache and puts the button at the end of the row. A
    /// phone makes the row itself the button.
    @ViewBuilder
    private func clearRow(
        _ title: LocalizedStringKey,
        clear: LocalizedStringKey,
        size: Int64?,
        empty: Bool,
        action: @escaping () -> Void
    ) -> some View {
        #if os(macOS)
        LabeledContent(title) {
            if let size { Text(size, format: .byteCount(style: .file)) }
            Button("Clear…", action: action).disabled(empty)
        }
        #else
        Button(role: .destructive, action: action) {
            LabeledContent {
                if let size { Text(size, format: .byteCount(style: .file)) }
            } label: {
                Text(clear)
            }
        }
        .disabled(empty)
        #endif
    }

    private func pickLocalFolder() {
        #if os(macOS)
        LocalLibrary.shared.chooseFolder()
        localFolderName = SettingsView.storedLocalFolderName()
        #else
        pickingFolder = true
        #endif
    }

    /// The chosen library folder's display name, from the persisted bookmark.
    ///
    /// Read from the bookmark rather than held in state: the library owns the
    /// bookmark and this screen only reports it, so resolving it fresh is what
    /// keeps the row honest after a pick made from the Library tab.
    static func storedLocalFolderName() -> String? {
        let stored = PlatformSettings.shared.getString(key: "local_library_path", default: "")
        guard !stored.isEmpty, let data = Data(base64Encoded: stored) else { return nil }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else { return nil }
        let name = url.lastPathComponent
        return name.isEmpty ? nil : name
    }

    // MARK: - Cache limit

    /// The limit in megabytes, with 0 standing for no limit.
    private var cacheLimit: Binding<Int> {
        Binding(
            get: { cacheUnlimited ? 0 : cacheLimitMB },
            set: { megabytes in
                cacheUnlimited = megabytes == 0
                if megabytes > 0 { cacheLimitMB = megabytes }
                AppSettings.shared.setAudioCacheLimitBytes(
                    value: megabytes == 0 ? Int64.max : Int64(megabytes) * 1024 * 1024
                )
                Task { await StreamFileCache.shared.trim() }
            }
        )
    }

    /// The usual sizes, and whatever size is already set.
    private var cacheChoices: [Int] {
        let usual = [512, 1024, 2048, 5120, 10240]
        return cacheUnlimited || usual.contains(cacheLimitMB) ? usual : (usual + [cacheLimitMB]).sorted()
    }

    static func cacheLimitMegabytes() -> Int {
        let bytes = PlatformSettings.shared.getLong(key: "audio_cache_limit_bytes", default: Int64(512) * 1024 * 1024)
        guard bytes < Int64.max else { return 1024 }
        return max(512, Int(bytes / (1024 * 1024)))
    }

    static func cacheIsUnlimited() -> Bool {
        PlatformSettings.shared.getLong(key: "audio_cache_limit_bytes", default: 0) >= Int64.max
    }

    private static func formatCache(_ mb: Int) -> String {
        if mb >= 1024 {
            let gb = Double(mb) / 1024
            return String(format: gb == floor(gb) ? "%.0f GB" : "%.1f GB", gb)
        }
        return "\(mb) MB"
    }
}

/// The two automatic-download switches keep their state here rather than on
/// SettingsView: they write straight to the shared defaults under the keys
/// DownloadSync reads, and tell it what the change sets in motion. Both
/// default to off, as upstream's do — they spend data and storage without
/// being asked each time.
private struct DownloadLikedSongsToggle: View {
    @AppStorage(DownloadSyncPolicy.likedSongsSettingKey) private var isOn = false

    var body: some View {
        SettingsToggle(
            "Download Liked Songs",
            detail: "Downloads your Liked Music and every song you like from now on. Checks when the app opens or comes to the foreground, and shortly after each new like.",
            isOn: $isOn
        )
        .onChange(of: isOn) { _, on in DownloadSync.shared.settingsChanged(turnedOn: on) }
    }
}

private struct KeepPlaylistsUpdatedToggle: View {
    @AppStorage(DownloadSyncPolicy.playlistsSettingKey) private var isOn = false

    var body: some View {
        SettingsToggle(
            "Keep Playlists Updated",
            detail: "Checks twice a day when the system allows, and when the app opens or comes to the foreground, and downloads songs newly added to your downloaded playlists.",
            isOn: $isOn
        )
        .onChange(of: isOn) { _, on in DownloadSync.shared.settingsChanged(turnedOn: on) }
    }
}
