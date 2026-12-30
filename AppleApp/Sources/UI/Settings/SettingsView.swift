import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Settings on every platform: a short list of pages, each a few groups of rows.
///
/// On iPhone the list is the first screen and a page is pushed from it, as in
/// the system's Settings app. On iPad and Mac the list is a sidebar beside the
/// page. Search looks through every row on every page.
struct SettingsView: View {
    var embedded: Bool = false
    /// Leaves Settings, where the iPad's split view shows its own Back button.
    var onBack: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(PlaybackController.self) var controller
    @Environment(AuthController.self) var auth
    @Environment(AppModel.self) var appModel

    @State var crossfade = Int(PlatformSettings.shared.getInt(key: "crossfade_seconds", default: 0))
    @AppStorage("dolby_atmos") var dolbyAtmos = true
    @AppStorage("hide_lyrics_preview") var hideLyricsPreview = false
    @AppStorage(LyricModelFile.switchKey) var lyricWordTiming = false
    @AppStorage("keep_screen_on") var keepScreenOn = false
    @AppStorage("show_total_duration") var showTotalDuration = false
    @State var offlineOnly = OfflinePlaybackPolicy.isEnabled
    #if os(macOS)
    @AppStorage("menu_bar_player") var menuBarPlayer = true
    @AppStorage("mac_single_click_play") var singleClickToPlay = true
    #endif
    #if os(macOS)
    @AppStorage(PlaybackController.appleSpatialAudioKey) var appleSpatialAudio = false
    #endif
    @State var spatial = PlatformSettings.shared.getBoolean(key: "spatial_audio", default: false)
    @State var automix = PlatformSettings.shared.getBoolean(key: "smart_fade_enabled", default: true)
    @State var automixSequence = PlatformSettings.shared.getBoolean(key: "automix_smart_sequence", default: true)
    @State var trimEdges = PlatformSettings.shared.getBoolean(key: "trim_edge_silence", default: false)
    @State var skipNonMusic = PlatformSettings.shared.getBoolean(key: "skip_non_music", default: false)
    @State var skipSilence = PlatformSettings.shared.getBoolean(key: "skip_silence", default: false)
    @State var wifiQuality = PlatformSettings.shared.getString(key: "audio_quality_wifi", default: "LOSSLESS")
    @State var cellQuality = PlatformSettings.shared.getString(key: "audio_quality_cellular", default: "HIGH")
    @AppStorage(BatterySaverMode.key) var batterySaverMode = BatterySaverMode.auto.rawValue
    @AppStorage(BackgroundAnalysisMode.key) var backgroundAnalysisMode = BackgroundAnalysisMode.cachedOnly.rawValue
    @AppStorage("lock_screen_animated_artwork") var lockScreenAnimatedArtwork = true
    @State var ytmCodecPreference = PlatformSettings.shared.getString(key: "ytm_codec_preference", default: "AUTO")
    @State var youtubePremium = PlatformSettings.shared.getBoolean(key: "youtube_premium_audio", default: false)
    @State var downloadQuality = PlatformSettings.shared.getString(key: "download_quality", default: "LOSSLESS")
    @State var wifiOnlyDownloads = PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true)
    @State var nerdStats = PlatformSettings.shared.getBoolean(key: "show_nerd_stats", default: false)
    @State var canvas = PlatformSettings.shared.getBoolean(key: "animated_canvas", default: true)
    @AppStorage("disable_artist_video") var artistVideoOff = false
    @State var canvasCellular = PlatformSettings.shared.getBoolean(key: "canvas_over_cellular", default: false)
    @State var reduceBlur = PlatformSettings.shared.getBoolean(key: "reduce_dynamic_blur", default: false)
    @State var update = UpdateChecker.shared
    @State var reduceAnimation = PlatformSettings.shared.getBoolean(key: "reduce_animation", default: false)
    @State var fullBleed = PlatformSettings.shared.getBoolean(key: "full_bleed_artwork", default: true)
    @AppStorage("lyrics_blur") var lyricsBlur = true
    @AppStorage("player_lyric_line") var playerLyricLine = true
    @AppStorage("show_music_videos") var showMusicVideos = false
    @AppStorage("preload_videos_for_toggle") var preloadVideosForToggle = false
    @State var videoOverCellular = PlatformSettings.shared.getBoolean(key: "video_over_cellular", default: false)
    @AppStorage("translation_language") var translationLanguage = ""
    @State var syncedLyrics = PlatformSettings.shared.getBoolean(key: "synced_lyrics", default: true)
    @State var convertVideo = PlatformSettings.shared.getBoolean(key: "convert_video_to_audio", default: true)
    @State var swipeNext = PlatformSettings.shared.getBoolean(key: "swipe_to_play_next", default: false)
    @State var dontRepeat = PlatformSettings.shared.getBoolean(key: "dont_repeat_suggestions", default: false)
    @State var hideVolume = PlatformSettings.shared.getBoolean(key: "hide_volume_bar", default: false)
    @State var hideSongStatus = PlatformSettings.shared.getBoolean(key: "hide_song_status", default: false)
    @State var outputPcm = PlaybackController.migrateOutputPcmMode()
    @State var matchSourceRate = PlatformSettings.shared.getBoolean(key: "match_source_sample_rate", default: true)
    @State var bitPerfect = PlatformSettings.shared.getBoolean(key: "bit_perfect_output", default: false)
    @State var preferUsbDac = PlatformSettings.shared.getBoolean(key: "prefer_usb_dac", default: false)
    @State var loudness = PlaybackController.storedLoudnessMode() != .off
    @State var loudnessModeSelection = PlatformSettings.shared.getString(key: "loudness_mode", default: "TRACK") == "ALBUM" ? "ALBUM" : "TRACK"
    @State var loudnessOffOnSpeaker = PlatformSettings.shared.getBoolean(key: "loudness_off_on_speaker", default: true)
    @State var automixPerf = PlatformSettings.shared.getString(key: "automix_performance", default: "BALANCED")
    @State var highPerf = PlatformSettings.shared.getBoolean(key: "high_performance_mode", default: false)
    @State var refreshRate: Int = Int(PlatformSettings.shared.getInt(key: "performance_refresh_rate", default: 60))
    @State var localFolderName: String? = SettingsView.storedLocalFolderName()
    @State var pickingFolder = false
    @State var filterNonMusic = PlatformSettings.shared.getBoolean(key: "filter_non_music_audio", default: true)
    @State var exportDownloads = PlatformSettings.shared.getBoolean(key: "export_downloads", default: false)
    @State var smartAlign = PlatformSettings.shared.getBoolean(key: "smart_version_alignment", default: true)
    @State var legacyMesh = PlatformSettings.shared.getBoolean(key: "legacy_mesh_gradient", default: false)
    @State var preferMusicOnly = PlatformSettings.shared.getBoolean(key: "prefer_music_only", default: false)
    @State var theme = PlatformSettings.shared.getString(key: "theme_mode", default: "dark")
    @State var lyricsSources = LyricsSourceNames.normalizeList(
        PlatformSettings.shared.getString(key: "lyrics_sources", default: LyricsSourceNames.defaultEnabled)
    )
    @State var lyricsSourceOrder = LyricsSourceNames.normalizeList(
        PlatformSettings.shared.getString(key: "lyrics_source_order", default: LyricsSourceNames.defaultEnabled)
    )
    @State var playbackSpeed = Double(PlatformSettings.shared.getFloat(key: "playback_speed", default: 1))
    @State var bestPartEnabled = PlatformSettings.shared.getBoolean(key: "best_part_enabled", default: true)
    @State var stopBackground = PlatformSettings.shared.getBoolean(key: "stop_when_backgrounded", default: false)
    @State var stopMusicOnClose = PlatformSettings.shared.getBoolean(key: "stop_music_on_close", default: false)
    @State var hidePlayerStatusBar = PlatformSettings.shared.getBoolean(key: "hide_status_bar_in_player", default: false)
    @State var showQueueHistory = PlatformSettings.shared.getBoolean(key: "show_queue_history", default: false)
    @State var artistSignatures = PlatformSettings.shared.getBoolean(key: "artist_signatures_enabled", default: true)
    @State var artistSignaturesWikimediaUrl = PlatformSettings.shared.getString(key: "artist_signatures_wikimedia_url", default: "")
    @State var syllableSync = PlatformSettings.shared.getBoolean(key: "prioritize_syllable_sync", default: true)
    @State var language = PlatformSettings.shared.getString(key: "app_language", default: "")
    @State var spotifyCookie = PlatformSettings.shared.getString(key: "spotify_spdc_token", default: "")
    @State var replayGenres = PlatformSettings.shared.getBoolean(key: "replay_genres", default: true)
    @State var hapticFeedback = PlatformSettings.shared.getBoolean(key: "haptic_feedback_enabled", default: true)
    @State var cacheLimitMB = SettingsView.cacheLimitMegabytes()
    @State var cacheUnlimited = SettingsView.cacheIsUnlimited()
    @AppStorage(SettingsDeepLink.requestKey) var requestedSettingsPage = ""
    /// Whether the Library's folder list offers the cached-songs browser. Off by
    /// default, as upstream's storage switch is: the cache is a storage detail,
    /// not a music library, until somebody asks to browse it.
    @AppStorage("show_cached_songs_in_library") var showCachedSongs = false
    @State var loginPresented = false
    @State var discordPresented = false
    /// The Automix models offer, raised when Automix is switched on without the
    /// beat model that makes it worth having.
    @State private var offerModelsSheet = false
    @State var songCacheBytes: Int64?
    @State var imageCacheCleared = false
    @State var confirmClearSongCache = false
    @State var confirmClearImageCache = false
    /// The settings search box. Empty means "no filter", not "nothing" — clearing
    /// it must bring the whole screen back.
    @State private var search = ""
    /// The section selected in the regular-width split view's sidebar. Shared
    /// across iPad and macOS; the compact form does not use it.
    @State private var selectedSection: SettingsSection? = .account
    /// The page pushed from the iPhone's list.
    @State private var openSection: SettingsSection?
    @State var showingPipeline = false
    /// The track the saved quality was last applied to by hand.
    @State var qualityAppliedTo: String?
    /// The pages open in the detail column. Held here so that choosing a
    /// section can close them.
    @State private var settingsHistory = PathNavigator()

    var metered: Bool { NetworkQuality.shared.metered }

    var body: some View {
        Group {
            if embedded {
                settingsContent
            } else {
                #if os(macOS)
                regularSplitView
                    .environment(\.inBrowseStack, true)
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        MacHistoryButtons(navigator: settingsHistory)
                    }
                }
                .background(UnifiedTitlebar())
                #else
                NavigationStack {
                    settingsContent
                        .navigationTitle("Settings")
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { dismiss() }
                            }
                        }
                }
                #endif
            }
        }
        #if os(macOS)
        .frame(minWidth: 740, idealWidth: 800, minHeight: 480, idealHeight: 660)
        #endif
        .alert("Clear Song Cache?", isPresented: $confirmClearSongCache) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                Task {
                    await StreamFileCache.shared.clear()
                    songCacheBytes = 0
                }
            }
        } message: {
            Text("Your library and downloads aren’t affected.")
        }
        .alert("Clear Image Cache?", isPresented: $confirmClearImageCache) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                ArtworkCache.shared.clear()
                imageCacheCleared = true
            }
        } message: {
            Text("Artwork downloads again as you browse.")
        }
        .sheet(isPresented: $showingPipeline) {
            NavigationStack {
                AudioPipelineSheet()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showingPipeline = false }
                        }
                    }
            }
            .toastHost()
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                LocalLibrary.shared.scanPicked(url)
                localFolderName = SettingsView.storedLocalFolderName()
                    ?? url.lastPathComponent
            }
        }
        .onAppear {
            // The tuner holds a display link while high performance is on, so it
            // has to be (re)applied every time this screen appears — and a value
            // written by another build that is not a rate offered here snaps to
            // 60 rather than requesting a mode the picker cannot name.
            if !PerformanceTuner.supportedRates.contains(refreshRate) { refreshRate = 60 }
            PerformanceTuner.shared.apply(highPerformance: highPerf, refreshRateHz: refreshRate)
            localFolderName = SettingsView.storedLocalFolderName()
        }
        .preferredColorScheme(appModel.preferredScheme)
        .onChange(of: dolbyAtmos) { _, value in AppSettings.shared.setDolbyAtmos(value: value) }
        .onChange(of: loudnessOffOnSpeaker) { _, value in
            AppSettings.shared.setLoudnessOffOnSpeaker(value: value)
            controller.updateLoudnessMode(controller.loudnessMode)
        }
        .onChange(of: hidePlayerStatusBar) { _, value in AppSettings.shared.setHideStatusBarInPlayer(value: value) }
        .onChange(of: showQueueHistory) { _, value in AppSettings.shared.setShowQueueHistory(value: value) }
        .onChange(of: stopMusicOnClose) { _, value in AppSettings.shared.setStopMusicOnClose(value: value) }
        .onChange(of: videoOverCellular) { _, value in
            PlatformSettings.shared.putBoolean(key: "video_over_cellular", value: value)
            VideoPlayback.shared.refreshNetworkPolicy()
        }
        .onChange(of: lyricsBlur) { _, value in AppSettings.shared.setLyricsBlur(value: value) }
        .onChange(of: translationLanguage) { _, value in AppSettings.shared.setTranslationLanguage(value: value) }
        .sheet(isPresented: $loginPresented) { loginSheet }
        .sheet(isPresented: $discordPresented) { DiscordLoginView() }
        // The offer again, from inside Settings, when Automix is switched on with
        // no beat model to time it. Presented here rather than through the root
        // binding because on macOS this screen is its own window and has no root
        // view above it.
        .sheet(isPresented: $offerModelsSheet) { AutomixModelsSheet().toastHost() }
        .modifier(SettingsPlaybackPersist(
            controller: controller,
            crossfade: $crossfade,
            spatial: $spatial,
            automix: $automix,
            automixSequence: $automixSequence,
            automixPerf: $automixPerf,
            skipSilence: $skipSilence,
            playbackSpeed: $playbackSpeed,
            hapticFeedback: $hapticFeedback,
            onAutomixEnabled: {
                if appModel.mayAskForAutomixModels() { offerModelsSheet = true }
            }
        ))
        .modifier(SettingsQualityPersist(
            controller: controller,
            wifiQuality: $wifiQuality,
            cellQuality: $cellQuality,
            ytmCodecPreference: $ytmCodecPreference,
            youtubePremium: $youtubePremium,
            downloadQuality: $downloadQuality,
            wifiOnlyDownloads: $wifiOnlyDownloads,
            outputPcm: $outputPcm,
            matchSourceRate: $matchSourceRate,
            bitPerfect: $bitPerfect,
            preferUsbDac: $preferUsbDac,
            loudness: $loudness,
            loudnessModeSelection: $loudnessModeSelection
        ))
        .modifier(SettingsExperiencePersist(
            controller: controller,
            appModel: appModel,
            nerdStats: $nerdStats,
            canvas: $canvas,
            canvasCellular: $canvasCellular,
            reduceBlur: $reduceBlur,
            reduceAnimation: $reduceAnimation,
            fullBleed: $fullBleed,
            syncedLyrics: $syncedLyrics,
            convertVideo: $convertVideo,
            swipeNext: $swipeNext,
            dontRepeat: $dontRepeat,
            hideVolume: $hideVolume,
            legacyMesh: $legacyMesh,
            preferMusicOnly: $preferMusicOnly,
            theme: $theme
        ))
        .modifier(SettingsAdvancedPersist(
            controller: controller,
            smartAlign: $smartAlign,
            hideSongStatus: $hideSongStatus,
            exportDownloads: $exportDownloads,
            filterNonMusic: $filterNonMusic,
            highPerf: $highPerf,
            refreshRate: $refreshRate,
            reduceAnimation: $reduceAnimation,
            reduceBlur: $reduceBlur
        ))
        .modifier(SettingsExtrasPersist(
            lyricsSources: $lyricsSources,
            lyricsSourceOrder: $lyricsSourceOrder,
            stopBackground: $stopBackground,
            syllableSync: $syllableSync,
            language: $language,
            spotifyCookie: $spotifyCookie,
            replayGenres: $replayGenres,
            appModel: appModel
        ))
    }

    /// The list of pages on compact (iPhone), a sidebar beside the page on
    /// regular (iPad, Mac, split-screen).
    @ViewBuilder
    private var settingsContent: some View {
        if sizeClass == .compact {
            compactList
        } else {
            regularSplitView
        }
    }

    /// The pages of Settings. Raw values are the names deep links use, so they
    /// outlive the titles.
    enum SettingsSection: String, CaseIterable, Identifiable {
        case account, listenTogether
        case sources, audioQuality, playback, transitions, lyrics
        case appearance, nowPlaying
        case downloads, yourData
        case advanced, about

        var id: String { rawValue }

        /// The list's own grouping: you, what plays, how it looks, what is
        /// kept, and the rest.
        static let grouped: [[SettingsSection]] = [
            [.account, .listenTogether],
            [.sources, .audioQuality, .playback, .transitions, .lyrics],
            [.appearance, .nowPlaying],
            [.downloads, .yourData],
            [.advanced, .about],
        ]

        var title: String {
            switch self {
            case .account: return String(localized: "Accounts")
            case .listenTogether: return String(localized: "Listen Together")
            case .sources: return String(localized: "Sources")
            case .audioQuality: return String(localized: "Audio")
            case .playback: return String(localized: "Playback")
            case .transitions: return String(localized: "Transitions")
            case .lyrics: return String(localized: "Lyrics")
            case .appearance: return String(localized: "Appearance")
            case .nowPlaying: return String(localized: "Now Playing")
            case .downloads: return String(localized: "Downloads & Storage")
            case .yourData: return String(localized: "Replay & Backup")
            case .advanced: return String(localized: "Advanced")
            case .about: return String(localized: "About")
            }
        }

        var systemImage: String {
            switch self {
            case .account: return "person.crop.circle"
            case .listenTogether: return "person.2"
            case .sources: return "square.stack.3d.up"
            case .audioQuality: return "hifispeaker"
            case .playback: return "play.circle"
            case .transitions: return "arrow.triangle.merge"
            case .lyrics: return "quote.bubble"
            case .appearance: return "paintbrush"
            case .nowPlaying: return "opticaldisc"
            case .downloads: return "arrow.down.circle"
            case .yourData: return "clock.arrow.circlepath"
            case .advanced: return "gearshape.2"
            case .about: return "info.circle"
            }
        }
    }

    // MARK: - Rows

    /// A page and the groups the search field left on it.
    private struct BuiltSection: Identifiable {
        let section: SettingsSection
        let groups: [SettingsRowGroup]
        var id: String { section.id }
        var count: Int { groups.reduce(0) { $0 + $1.rows.count } }
    }

    /// Every page that still has rows under the current search.
    private func searchResults() -> [BuiltSection] {
        SettingsSection.allCases.compactMap { section in
            let groups = groups(for: section)
            return groups.isEmpty ? nil : BuiltSection(section: section, groups: groups)
        }
    }

    private func groups(for section: SettingsSection) -> [SettingsRowGroup] {
        var rows = SettingsRows(query: search, sectionTitle: section.title)
        switch section {
        case .account: buildAccountRows(&rows)
        case .listenTogether: buildListenTogetherRows(&rows)
        case .sources: buildSourcesRows(&rows)
        case .audioQuality: buildAudioRows(&rows)
        case .playback: buildPlaybackRows(&rows)
        case .transitions: buildTransitionRows(&rows)
        case .lyrics: buildLyricsRows(&rows)
        case .appearance: buildAppearanceRows(&rows)
        case .nowPlaying: buildNowPlayingRows(&rows)
        case .downloads: buildStorageRows(&rows)
        case .yourData: buildYourDataRows(&rows)
        case .advanced: buildAdvancedRows(&rows)
        case .about: buildAboutRows(&rows)
        }
        return rows.groups
    }

    // MARK: - Pages

    /// A page. Four of them are screens of their own; the rest are groups of rows.
    @ViewBuilder
    private func page(_ section: SettingsSection) -> some View {
        switch section {
        case .account:
            AccountIntegrationsView(loginPresented: $loginPresented, discordPresented: $discordPresented).settingsPage()
        case .listenTogether:
            ListenTogetherView().settingsPage()
        case .sources:
            SourcesView().settingsPage()
        default:
            Form {
                ForEach(groups(for: section)) { group in
                    Section {
                        ForEach(group.rows) { $0.content }
                    } header: {
                        if let header = group.header { Text(header) }
                    } footer: {
                        if let footer = group.footer { Text(footer) }
                    }
                }
            }
            .formStyle(.grouped)
            .settingsPage()
            .navigationTitle(LocalizedStringKey(section.title))
            .task(id: section) {
                guard section == .downloads else { return }
                songCacheBytes = await StreamFileCache.shared.entries().reduce(0) { $0 + $1.bytes }
            }
        }
    }

    /// What the search found, under the page each row lives on.
    private var searchResultsForm: some View {
        let results = searchResults()
        return Form {
            ForEach(results) { result in
                Section(LocalizedStringKey(result.section.title)) {
                    ForEach(result.groups) { group in
                        ForEach(group.rows) { $0.content }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .overlay {
            if results.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .task(id: search) {
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            announce("\(searchResults().reduce(0) { $0 + $1.count }) results")
        }
    }

    // MARK: - iPhone

    private var compactList: some View {
        Group {
            if search.isEmpty {
                List {
                    ForEach(SettingsSection.grouped, id: \.self) { sections in
                        Section {
                            ForEach(sections) { section in
                                Button { openSection = section } label: { listRow(section) }
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                #endif
            } else {
                searchResultsForm
            }
        }
        .navigationTitle("Settings")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search")
        #else
        .searchable(text: $search, prompt: "Search")
        #endif
        .navigationDestination(item: $openSection) { page($0) }
        .onAppear(perform: consumeDeepLink)
        .onChange(of: requestedSettingsPage) { _, _ in consumeDeepLink() }
    }

    @ViewBuilder
    private func listRow(_ section: SettingsSection) -> some View {
        HStack(spacing: 14) {
            if section == .account, auth.signedIn {
                Avatar(url: auth.accountPhotoUrl, name: auth.accountName ?? "", side: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(auth.accountName ?? String(localized: "Signed In")).font(.headline)
                    Text("YouTube Music, Discord, scrobbling")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                Image(systemName: section.systemImage)
                    .scaledFont(size: 18, weight: .medium)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 26)
                    .accessibilityHidden(true)
                Text(LocalizedStringKey(section.title))
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.forward")
                .scaledFont(size: 13, weight: .semibold)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }

    // MARK: - iPad and Mac

    private var regularSplitView: some View {
        SettingsSplitView(
            groups: SettingsSection.grouped,
            selection: Binding(get: { selectedSection }, set: { section in
                // Choosing the open section again goes back to its first page.
                if section == selectedSection {
                    search = ""
                    resetHistory()
                }
                selectedSection = section
            }),
            searchText: $search,
            onBack: onBack,
            sidebarLabel: { section, isSelected in
                HStack(spacing: 10) {
                    Image(systemName: section.systemImage)
                        .scaledFont(size: SettingsSidebarMetrics.symbol, weight: .medium)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.80))
                        .frame(width: SettingsSidebarMetrics.symbol + 6)
                    Text(LocalizedStringKey(section.title))
                        .foregroundStyle(Color.primary)
                }
            },
            detail: { section in
                NavigationStack(path: Bindable(settingsHistory).path) {
                    detailPage(section)
                        // Each section opens at its top.
                        .id(section)
                        .navigationDestination(for: PushRoute.self) { route in
                            route.make()
                                #if os(macOS)
                                .navigationBarBackButtonHidden(true)
                                #endif
                        }
                }
                .environment(\.inBrowseStack, true)
            }
        )
        .onAppear(perform: consumeDeepLink)
        .onChange(of: requestedSettingsPage) { _, _ in consumeDeepLink() }
        .onChange(of: selectedSection) { _, _ in
            search = ""
            resetHistory()
        }
        .onChange(of: search.isEmpty) { _, _ in resetHistory() }
    }

    @ViewBuilder
    private func detailPage(_ section: SettingsSection) -> some View {
        if search.isEmpty {
            page(section)
        } else {
            searchResultsForm.navigationTitle("Search Results")
        }
    }

    private func resetHistory() {
        settingsHistory = PathNavigator()
    }

    // MARK: - Deep links

    /// Opens the page a `bitchord://settings/…` link asked for.
    private func consumeDeepLink() {
        guard !requestedSettingsPage.isEmpty,
              let section = SettingsSectionName.canonical(requestedSettingsPage)
                .flatMap(SettingsSection.init(rawValue:))
        else { return }
        requestedSettingsPage = ""
        search = ""
        resetHistory()
        selectedSection = section
        openSection = section
    }

    private func announce(_ message: String) {
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: message)
        #else
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
        #endif
    }
}
