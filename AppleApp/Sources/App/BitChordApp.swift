import SwiftUI
import Observation
import BitChordShared

/// The main window's scene identity on macOS. The main scene is a `Window`,
/// which cannot exist twice: an external open — Dock click, Finder, or a
/// `bitchord://` link — reaches the one window instead of growing a second
/// copy of the whole player.
enum MacMainWindow {
    static let sceneID = "mac-main-window"
}

@main
struct BitChordApp: App {
    // The player, the navigation model and the session come from `AppServices`
    // rather than being built here: App Intents (Siri, Shortcuts, Spotlight) run
    // in this process with no scene to read an environment from, and they have to
    // reach these same instances. A second controller would open a second output
    // stream and fight this one for the system's media slot (see the `partySync`
    // note below), so the holder is the only place they are made.
    @State private var controller = AppServices.shared.controller
    @State private var appModel = AppServices.shared.appModel
    @State private var auth = AppServices.shared.auth
    @State private var toast = ToastCenter.shared
    @State private var party = PartyStore.shared
    /// The one binding between a party and this device's player.
    ///
    /// Built in the launch task with *this* session's `PlaybackController`,
    /// not constructed inline: a `@State` initialiser cannot reference its
    /// sibling `controller`, and the old placeholder `PlaybackController()`
    /// here booted a whole second engine every launch — a second output
    /// stream, a second set of remote-command handlers, and on iOS a second
    /// same-id MediaSession fighting the real one for the system slot.
    /// Kept at the app rather than in a view because a party's lifetime is
    /// the listener's and not a view's — most of listening together is the
    /// screen being somewhere else.
    @State private var partySync: PartySync?
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var downloadDelegate
    #endif
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @AppStorage("menu_bar_player") private var menuBarPlayer = true
    #endif

    init() {
        // Bound URLCache memory so URLSession never hoards tens of MB of raw
        // HTTP JSON/image payloads on top of ArtworkCache and StreamFileCache.
        URLCache.shared.memoryCapacity = 8 * 1024 * 1024
        URLCache.shared.diskCapacity = 64 * 1024 * 1024
        #if os(macOS)
        // AppKit mirrors windows only when the whole system is set to a
        // right-to-left language. One picked for this app alone, in System
        // Settings, changes the words and leaves the layout, so ask for it.
        // It reads saved preferences only, not registered defaults.
        let language = Locale.Language(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        for key in ["AppleTextDirection", "NSForceRightToLeftWritingDirection"] {
            if language.characterDirection == .rightToLeft {
                UserDefaults.standard.set(true, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        #endif
        // Before the first page is asked for.
        InnertubeLocaleSync.syncFromSettings()
        PlaylistPinning.updateSavedArtistIds()
        // Before the system performs a widget or Control Center button here.
        TransportIntentHandler.perform = { await AppServices.shared.perform($0) }
        // Music videos are a per-session choice: the owner wants every session
        // to start with the artwork, and the pill's toggle to turn the picture
        // on for this session only.
        UserDefaults.standard.set(false, forKey: "show_music_videos")
        #if os(iOS)
        // Before launching finishes: the system only delivers a background
        // task whose handler was registered in time.
        DownloadSync.registerBackgroundTask()
        AppRenewal.register()
        #endif
    }

    @ViewBuilder
    private var mainRoot: some View {
        RootView()
                #if os(macOS)
                // Inside the environment calls below: the toolbar's button and
                // sheet read the controller, auth and toast models.
                .background(SettingsDeepLinkOpener())
                .modifier(MacWindowAccountToolbar())
                .allowsWindowActivationEvents(true)
                #endif
                .environment(controller)
                .environment(appModel)
                .environment(auth)
                .environment(toast)
                .environment(party)
                .task {
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("--verify-queue") {
                        await controller.verifyQueueBehavior()
                        return
                    }
                    #if os(iOS)
                    if ProcessInfo.processInfo.arguments.contains("--verify-restored-resume") {
                        CipherUnlockWiring.install()
                        ApplePoTokenWiring.install()
                    PlaybackCodecCapabilities.shared.setAppleDolbyAvailable(value: AppleDolbyRenderer.available)
                        let mixing = ProcessInfo.processInfo.arguments.contains("--mixing-on")
                        await controller.verifyRestoredResumeBehavior(mixing: mixing)
                        return
                    }
                    if ProcessInfo.processInfo.arguments.contains("--verify-navigation") {
                        CipherUnlockWiring.install()
                        ApplePoTokenWiring.install()
                    PlaybackCodecCapabilities.shared.setAppleDolbyAvailable(value: AppleDolbyRenderer.available)
                        await controller.verifyRapidNavigation()
                        return
                    }
                    if ProcessInfo.processInfo.arguments.contains("--verify-dolby") {
                        PlaybackCodecCapabilities.shared.setAppleDolbyAvailable(value: AppleDolbyRenderer.available)
                        await controller.verifyDolbyQueue()
                        return
                    }
                    if ProcessInfo.processInfo.arguments.contains("--verify-natural-end") {
                        await controller.verifyNaturalEndFallback()
                        return
                    }
                    if ProcessInfo.processInfo.arguments.contains("--verify-native-resume") {
                        await controller.verifyNativeResumeBehavior()
                        return
                    }
                    #endif
                    if ProcessInfo.processInfo.arguments.contains("--verify-sleep") {
                        await controller.verifySleepBehavior()
                        return
                    }
                    #endif
                    #if os(macOS)
                    MacAppDelegate.controller = controller
                    AppIconPicker.applySavedMacIcon()
                    #endif
                    AppServices.shared.wire()
                    // Listens queued before the app was killed go out now rather
                    // than waiting for the next play to trigger a flush. Placed
                    // after the secret store install: the flush reads the
                    // scrobble accounts back off the Keychain to know which
                    // queued rows are still deliverable.
                    ScrobbleRetry.shared.flushAsync()
                    PartySocket.register()
                    // Update checks are launch-level behavior rather than an About
                    // screen side effect. On iPhone and iPad this raises the update
                    // alert wherever the listener starts; on Mac the About row and
                    // the update sheet remain available.
                    Task { await WhatsNewCenter.shared.checkAfterLaunch() }
                    #if os(iOS)
                    Task { await UpdateChecker.shared.pollOnce() }
                    #else
                    _ = MacUpdateManager.shared
                    #endif
                    // Before anything can reach the coordinator: it needs the platform
                    // clock and somewhere to publish, and a coordinator that has
                    // neither measures against a clock of zero and believes the answer.
                    PartyStore.install()
                    let binding = PartySync(controller: controller)
                    partySync = binding
                    party.attach(player: binding)
                    // The player tells the party when the *listener* presses something,
                    // so a press is not undone by the next frame still describing the
                    // old transport. Wired here, once, because the controller outlives
                    // every view and the party binding is replaced on each launch.
                    controller.onLocalIntent = { [weak binding] in
                        binding?.onLocalIntent()
                    }
                    // Offer what is playing to the listener's other devices. The
                    // offer is (re)published when the answer can change — a new
                    // track, a play/pause, leaving the app; the playhead itself is
                    // written by the activity's own save hook, immediately before
                    // the system sends it to the other device.
                    PlaybackHandoff.shared.refresh(controller: controller)
                    AppShortcutRefresh.schedule()
                    // Reconcile installed models after content appears. Graphs
                    // are loaded off-main when playback starts, so browsing a
                    // library does not keep unused inference models resident.
                    Task {
                        await LaunchReadiness.shared.waitForContent()
                        Task { await PageRequestCoordinator.shared.removeLegacyCache() }
                        await AutomixModelStore.shared.refresh()
                        AutomixModelStore.shared.onChanged = {
                            controller.lyricsTimingChanged()
                            Task {
                                await reloadAutomixModels(playbackStarted: controller.started)
                                if controller.automixEnabled { controller.syncEngineQueueNext() }
                            }
                        }
                        // After onChanged is wired, so a finished update reloads
                        // the analyzer onto the new graph.
                        AutomixModelStore.shared.updateOutdated()
                        // Engine is started on-demand when the user actually begins
                        // playback (via playQueue, togglePlayPause, or remote commands)
                        // so opening the app never interrupts other audio playing on the device.
                        // After the shell is up and the first frame has been drawn: an
                        // offer as the window appears reads as chrome, and one that
                        // arrives a moment later reads as a question.
                        Task {
                            try? await Task.sleep(for: .seconds(1))
                            appModel.offerAutomixModelsIfNeeded()
                        }
                        LocalLibrary.shared.restore()
                        DownloadStore.shared.refresh()
                        // The automatic-download check: due runs go out now
                        // rather than waiting for the next foreground.
                        DownloadSync.shared.handleLaunch()
                        Task.detached(priority: .utility) {
                            let cache = StreamFileCache.shared
                            await cache.trim()
                            let pending = await cache.entries().filter { $0.entry == nil || $0.artworkReference == nil }
                            guard !pending.isEmpty else { return }
                            let names = pending.contains(where: { $0.entry == nil }) ? ListeningStore.savedTrackMetadata() : [:]
                            for item in pending {
                                guard !Task.isCancelled else { return }
                                let entry: QueueEntry?
                                if let saved = item.entry { entry = saved }
                                else if let track = names[item.videoId] {
                                    let source = item.videoId.hasPrefix("src:") || item.videoId.hasPrefix("saavn:") ? item.videoId : "yt:" + item.videoId
                                    entry = QueueEntry(id: item.videoId, title: track.title, artist: track.artist,
                                        source: source, thumbnailUrl: track.art, albumName: track.album, isLocal: false)
                                } else { entry = nil }
                                if let entry { await cache.remember(entry, allowNetwork: false) }
                            }
                        }
                        let token = PlatformSettings.shared.getSecret(key: "discord_token") ?? ""
                        if !token.isEmpty { DiscordGateway.shared.connect(token: token) }
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    appModel.scenePhase = phase
                    // A daily backup goes out on the way in or out of the app,
                    // and listening history picks up what other devices have saved.
                    AutoBackupEngine.scheduleIfDue()
                    if phase == .active { ReplayMerge.cache.refreshIfStale() }
                    LoadingMonitor.shared.setActive(phase == .active)
                    #if os(iOS)
                    AnalysisResourceGovernor.shared.noteInBackground(phase == .background)
                    if phase == .inactive {
                        // Cancel GPU/MPS analysis as soon as the app resigns
                        // active (before screen lock completes) to avoid
                        // BackgroundExecutionNotPermitted aborts.
                        MusicUnderstandingAnalyzer.noteInactive()
                    }
                    #endif
                    if phase == .background {
                        // A sync run stops at its next checkpoint; jobs already
                        // queued are durable and resume on their own.
                        DownloadSync.shared.handleBackground()
                        // No GPU work back here: a Music Understanding inference
                        // caught mid-flight aborts with
                        // BackgroundExecutionNotPermitted and sprays Metal/E5RT
                        // errors. The analyzer suspends the rest of the stretch
                        // and serves Automix from its disk cache instead.
                        MusicUnderstandingAnalyzer.noteBackground()
                        PerformanceTuner.shared.setSuspended(true)
                        Task { await LyricListener.shared.releaseForBackground() }
                        controller.handleBackgroundTransition()
                        controller.persistSession()
                        ListeningStore.shared.writeNow(wait: true)
                        // Keep the offer current as the app goes away. The
                        // playhead is written at save time, so this is about the
                        // track and the paused/running state.
                        PlaybackHandoff.shared.refresh(controller: controller)
                        MemoryRelief.soon(after: 1)
                        if PlatformSettings.shared.getBoolean(key: "stop_when_backgrounded", default: false) {
                            #if os(macOS)
                            // macOS can report the last-window close as a scene
                            // background transition while the app is kept resident.
                            // Let the separate Stop Music on Close setting own that
                            // action; this setting remains for app deactivation/hide.
                            let hasVisibleWindow = NSApp.windows.contains { $0.isVisible }
                            guard NSApp.isHidden || (!NSApp.isActive && hasVisibleWindow) else { return }
                            #endif
                            controller.pauseForBackground()
                        }
                    } else if phase == .active {
                        #if os(iOS)
                        Task { await UpdateChecker.shared.pollOnce() }
                        #endif
                        PerformanceTuner.shared.setSuspended(false)
                        MusicUnderstandingAnalyzer.noteForeground()
                        controller.handleForegroundTransition()
                        controller.reactivateAudioSessionAfterForeground()
                        // Every foreground is a chance to deliver: listens that
                        // failed to send, or queued while the app was away, go
                        // out as soon as there is a living process to send them.
                        ScrobbleRetry.shared.flushAsync()
                        // And a chance to catch the downloaded playlists up,
                        // when the last successful check is stale enough.
                        DownloadSync.shared.handleForeground()
                    }
                }
                // A heart tap anywhere in the app — the player, a menu, a
                // row — starts DownloadSync's settled look at Liked Music.
                .onChange(of: LikeStore.shared.epoch) { _, _ in
                    DownloadSync.shared.ratingChanged()
                }
                #if os(macOS)
                // Bare Space, ←, →, F, M and L live here rather than in the menu: see
                // `MacTransportKeys`.
                .modifier(MacTransportKeys(controller: controller, appModel: appModel))
                #else
                .modifier(HardwareKeys(controller: controller, appModel: appModel))
                #endif
                .onOpenURL { url in
                    if SettingsDeepLink.handle(url) {
                        #if os(iOS)
                        appModel.settingsPresented = true
                        #endif
                        return
                    }
                    // Handling lives here, on the scene, rather than on `RootView`.
                    // It was installed in both places, so whichever ran second
                    // consumed the link and the other was dead — a `bitchord://`
                    // link reached the player only by accident of ordering. On the
                    // scene it runs before the view hierarchy exists, which is what
                    // a cold launch from a link actually needs.
                    if url.absoluteString.contains("open-player") {
                        let requestedScreen = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                            .queryItems?.first(where: { $0.name == "screen" })?.value
                        if requestedScreen?.caseInsensitiveCompare("lyrics") == .orderedSame {
                            PlatformSettings.shared.putString(key: "last_player_screen", value: "LYRICS")
                        }
                        appModel.nowPlayingPresented = true
                    }
                    // An invite is not joined on the spot: it is carried to the
                    // Listen Together screen, which shows who is in the party before
                    // a slot is committed. Same as upstream, where a link is consent
                    // to *look*, not to join. The screen carries its own server editor,
                    // so a link pointing at somebody else's server needs no trip
                    // through Settings to get there.
                    if JamInviteLink.shared.looksLikeInvite(value: url.absoluteString) {
                        appModel.pendingPartyInvite = url.absoluteString
                        appModel.listenTogetherPresented = true
                    }
                    _ = MusicLink.shared.submitUrl(url: url.absoluteString)
                    consumeMusicLink(appModel: appModel, controller: controller)
                }
                // Handoff: the receiving half, plus the two changes that keep the
                // offer current. At the scene for the same reason the URL intake
                // is — a track can start, or an activity can arrive, before the
                // view hierarchy is complete.
                .onChange(of: controller.current?.id) { _, _ in
                    PlaybackHandoff.shared.refresh(controller: controller)
                    // What Siri may match a song title against has changed with
                    // the queue. Throttled inside.
                    AppShortcutRefresh.schedule()
                }
                .onChange(of: controller.isPlaying) { _, _ in
                    PlaybackHandoff.shared.refresh(controller: controller)
                }
                .onContinueUserActivity(PlaybackHandoffPayload.activityType) { activity in
                    guard let payload = PlaybackHandoffPayload(userInfo: activity.userInfo) else { return }
                    PlaybackHandoff.shared.continuePlayback(payload: payload, controller: controller)
                }
    }

    var body: some Scene {
        #if os(macOS)
        Window("BitChord", id: MacMainWindow.sceneID) {
            mainRoot
        }
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        .windowStyle(.automatic)
        .commands {
            SidebarCommands()
            PlaybackCommands(controller: controller, appModel: appModel, auth: auth, toast: toast)
            MiniPlayerCommands()
            UpdateCommands()
        }
        #else
        WindowGroup {
            mainRoot
        }
        #endif
#if os(macOS)
        WindowGroup(id: MacBrowseWindow.sceneID, for: MacBrowseWindowRoute.self) { $route in
            MacBrowseWindowView(route: route)
                .toastHost()
                .allowsWindowActivationEvents(true)
                .environment(controller)
                .environment(appModel)
                .environment(auth)
                .environment(toast)
                .environment(party)
                .preferredColorScheme(appModel.preferredScheme)
        }
        .defaultSize(width: 1000, height: 760)
        Window("Mini Player", id: MiniPlayerWindow.id) {
            MiniPlayerView()
                .allowsWindowActivationEvents(true)
                .environment(controller)
                .environment(appModel)
                .environment(auth)
                .environment(toast)
                .environment(party)
                .preferredColorScheme(appModel.preferredScheme)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.bottomTrailing)
        .windowLevel(.floating)

        MenuBarExtra(isInserted: $menuBarPlayer) {
            MiniPlayerView(compact: true)
                .allowsWindowActivationEvents(true)
                .environment(controller)
                .environment(appModel)
                .environment(auth)
                .environment(toast)
                .environment(party)
        } label: {
            Image(systemName: controller.isPlaying ? "waveform" : "music.note")
                // Static: a pulsing status item redraws the menu bar for as
                // long as music plays, which is CPU in the app and in the
                // WindowServer for an icon nobody is looking at.
        }
        .menuBarExtraStyle(.window)
#endif
#if os(macOS)
        Settings {
            SettingsView()
                .toastHost()
                .allowsWindowActivationEvents(true)
                .environment(controller)
                .environment(appModel)
                .environment(auth)
                .environment(toast)
                .environment(party)
                .preferredColorScheme(appModel.preferredScheme)
                .environment(\.locale, appModel.appLanguage.isEmpty ? .autoupdatingCurrent : Locale(identifier: appModel.appLanguage))
        }
        // One unified titlebar row, as System Settings has: the traffic
        // lights, back and forward, the title and the search field together,
        // rather than a title strip over a second toolbar row.
        .windowToolbarStyle(.unified(showsTitle: true))
        #endif
    }
}

/// Hand the analyzer whatever Automix models this device has.
///
/// The paths are resolved on the main actor — the store's state lives there — and
/// the load itself runs detached. `configureAnalyzer` accepts empty paths and
/// treats them as "unload", which is what a model that was removed, or never
/// downloaded, must mean: Automix falls back to the tempo planner and stops
/// avoiding vocal clashes rather than refusing to transition at all.
///
/// Called at playback startup, preference changes, and model install/removal.
/// Disabling Automix unloads every graph including the Core ML accelerator;
/// Efficient mode unloads vocals and the accelerator.
@MainActor
func reloadAutomixModels(playbackStarted: Bool) async {
    let paths = AutomixModelStore.shared.analyzerPaths
    let accelerator = AutomixModelStore.shared.beatCoreML
    let enabled = PlatformSettings.shared.getBoolean(key: "smart_fade_enabled", default: true)
    let efficient = PlatformSettings.shared.getString(key: "automix_performance", default: "BALANCED") == "EFFICIENT"
    let selected = AutomixModelPolicy.paths(beat: paths.beat, vocal: paths.vocal,
        accelerator: accelerator, playbackStarted: playbackStarted, enabled: enabled, efficient: efficient)
    let ready = await AutomixModelLoader.shared.configure(
        beat: selected.beat,
        vocal: selected.vocal,
        accelerator: selected.accelerator
    )
    DebugLog.shared.d(
        message: "automix models: beat=\(selected.beat) vocal=\(selected.vocal) "
            + "accelerated=\(selected.accelerator != nil) loaded=\(ready)"
    )
}

/// App-level state that is not playback: navigation triggers, external-link
/// intake, tab persistence.
@Observable
final class AppModel {
    var scenePhase: ScenePhase = .active
    /// The queue is raised over the phone's player, and takes over its sheets.
    var playerQueueSheet = false
    var nowPlayingPresented = false {
        // Pages pushed over the player leave with it; reopening the player
        // shows the player, not the last page someone browsed from it.
        didSet { if !nowPlayingPresented, !playerPath.isEmpty { playerPath = [] } }
    }
    /// Presented by the account control in each iPhone tab's own toolbar.
    var settingsPresented = false
    /// Cross-tab navigation request — RootView observes and consumes it.
    var requestedTab: Tab?
    /// Bumped when the already-selected Search tab is tapped again, so the field
    /// can take focus. Upstream's `searchFocusTrigger`.
    ///
    /// A counter rather than a flag: a flag has to be cleared by whoever reads
    /// it, and two taps in quick succession would otherwise be one tap's worth of
    /// intent. Counting means the second tap is honoured even if the first is
    /// still being handled.
    var searchFocusTrigger = 0
    var pendingDetail: BrowseDestination?
    /// A page opened from the player, to push on the Mac window's browse stack
    /// with the player as the step back.
    var pendingArtistPage: BrowseDestination?
    /// Pages pushed over the player on iPhone and iPad. Back pops to the player.
    var playerPath: [PushRoute] = []
    var playlistPicker: PlaylistPickerRequest?
    var downloadManagerPresented = false
    /// The two import flows, reachable from the Mac's File menu from any page:
    /// the command switches to Playlists and asks the page to open its sheet.
    var spotifyImportPresented = false
    var playlistFileImportPresented = false
    /// The first-run Automix models offer. Set by ``offerAutomixModelsIfNeeded()``
    /// and consumed by `RootView`.
    var automixModelsPresented = false
    /// Listen Together, presented over whatever the listener was doing.
    ///
    /// Its own flag rather than a settings row, because a party invite is a request
    /// to *look* at a party, and the screen that answers it has to be the one that
    /// arrives — making somebody find Settings first would put a settings window
    /// between a link and the thing the link is about.
    var listenTogetherPresented = false
    /// Who is listening, from inside the player.
    ///
    /// Its own flag rather than a sheet hung off the playback pill, because the pill
    /// is built twice — once per platform — and two sheets on it means two sheets
    /// fighting over the same presentation.
    var partyMembersPresented = false
    /// An invite link that arrived from outside, waiting to be looked at.
    var pendingPartyInvite: String?
    var focusSearch = false
    var pendingSearchQuery: String?
    /// The song whose album is being looked up, so a second tap does not ask twice.
    @ObservationIgnored private var albumLookup: String?
    /// Whether the iPad's search button is open as a pill. The floating tab
    /// bar steps aside while it is, as the App Store's does, because the pill,
    /// the source switcher and the bar do not fit across one top bar.
    var iPadSearchExpanded = false
    /// Set by the macOS menu commands to ask the player to reveal a pane that is
    /// otherwise behind a toggle. One-shot: the player consumes it and clears it,
    /// so holding ⌘U does not keep re-toggling.
    var queueRevealRequested = false
    var lyricsRevealRequested = false
    /// Counts presses of the L key, which puts the lyrics away again too.
    var lyricsKeyPresses = 0
    var themeMode = PlatformSettings.shared.getString(key: "theme_mode", default: "dark")
    var appLanguage = PlatformSettings.shared.getString(key: "app_language", default: "")
    var pinLimitAlert = false
    var playlistRename: PlaylistRenameRequest?

    var preferredScheme: ColorScheme? {
        switch themeMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    /// Whether the first-run offer has already been made this launch.
    ///
    /// Session-scoped rather than persisted: the persisted flag is the listener's
    /// "no", and it means "stop bringing this up on your own", not "never mention
    /// it again". Turning Automix on is a fresh question, and answering it with
    /// silence would leave the feature quietly half-working.
    @ObservationIgnored private var automixModelsAskedThisLaunch = false

    /// Offer the models, when there is something to offer and nobody has said no.
    ///
    /// The offer covers both graphs: an existing install that predates the vocals
    /// download has the beat graph but not the vocal one, and the app must ask once
    /// rather than silently dropping to the DSP mask. Vocals stay optional; the
    /// sheet's "Not Now" is the answer, and it is remembered. The key is new with
    /// the vocals download: a "not now" given to the beat-only offer said nothing
    /// about a model the app used to ship.
    @MainActor
    func offerAutomixModelsIfNeeded() {
        guard !AutomixModelStore.shared.allInstalled else { return }
        guard !automixModelsPresented else { return }
        guard !automixModelsAskedThisLaunch else { return }
        // The session flag is spent only when the offer is actually shown. A launch
        // that honours a previous "not now" has not asked the listener anything, so
        // switching Automix on later in that session is still free to.
        guard !PlatformSettings.shared.getBoolean(key: "automix_models_prompt_dismissed_v2", default: false) else { return }
        automixModelsAskedThisLaunch = true
        automixModelsPresented = true
    }

    /// Whether switching Automix on may put the offer up again, once per launch.
    ///
    /// Separate from ``offerAutomixModelsIfNeeded()`` because the two present from
    /// different places — the root sheet and the Settings window — and a decline is
    /// about the launch offer, not about the deliberate act of turning the feature
    /// on and being told nothing.
    @MainActor
    func mayAskForAutomixModels() -> Bool {
        guard !AutomixModelStore.shared.allInstalled else { return false }
        guard !automixModelsAskedThisLaunch else { return false }
        automixModelsAskedThisLaunch = true
        return true
    }

    /// Remember a "not now", so the launch offer does not return on its own.
    func declineAutomixModels() {
        PlatformSettings.shared.putBoolean(key: "automix_models_prompt_dismissed_v2", value: true)
    }

    /// Open one credited artist's page from a player credit line.
    ///
    /// A track carries only its first artist's browse id, so every other name
    /// is looked up among YouTube Music's artists and opened only on an exact
    /// name match; a near miss would open somebody else's page, so it falls
    /// back to a search for the name instead.
    ///
    /// The player is not touched until the page is known. It used to be
    /// dismissed first and the page shown after the lookup, so the listener
    /// watched the player close onto whatever page it covered, then the artist
    /// arrive — and back led to that covered page, never to the player.
    @MainActor
    func openArtist(named name: String, knownId: String?) {
        Task { @MainActor in
            var browseId = knownId
            if browseId == nil {
                let hits = (try? await InnertubeSearch.shared.search(name, scope: "artists")) ?? []
                browseId = Self.artistMatch(name, in: hits)?.browseId
            }
            guard let browseId else {
                nowPlayingPresented = false
                pendingSearchQuery = name
                requestedTab = .search
                focusSearch = true
                return
            }
            showPageFromPlayer(.detail(browseId: browseId, title: name))
        }
    }

    /// Open the album a song is from. YouTube often lists a song without it, so
    /// a missing one is asked for here, and a song that has none is said to.
    @MainActor
    func openAlbum(of entry: QueueEntry) {
        if let albumId = entry.albumId {
            openPage(browseId: albumId, title: entry.albumName ?? String(localized: "Album"))
            return
        }
        guard let videoId = entry.youTubeLookupId, albumLookup != videoId else { return }
        albumLookup = videoId
        ToastCenter.shared.queueNotice(String(localized: "Finding the album…"))
        Task { @MainActor in
            defer { if albumLookup == videoId { albumLookup = nil } }
            let song = await PlaylistSuggestions.song(videoId: videoId)
            // A newer request replaces this one.
            guard albumLookup == videoId else { return }
            if let albumId = song?.albumId {
                openPage(browseId: albumId, title: song?.albumName ?? String(localized: "Album"))
            } else if song != nil {
                ToastCenter.shared.show(String(localized: "YouTube Music doesn’t list an album for this song"), kind: .info)
            } else {
                ToastCenter.shared.show(String(localized: "Couldn’t reach YouTube Music. Check your connection and try again."), kind: .failure)
            }
        }
    }

    /// Open a browse page: an album from the player's title, or a page named
    /// by a menu. Over the player it is pushed on the player's own stack,
    /// where a sheet from the window beneath could not appear at all.
    @MainActor
    func openPage(browseId: String, title: String) {
        showPageFromPlayer(.detail(browseId: browseId, title: title))
    }

    /// Every card of a shelf the player shows a few of.
    @MainActor
    func openShelf(_ shelf: FeedShelf, title: String) {
        showPageFromPlayer(.shelf(shelf, title: title))
    }

    /// A page opened from the player is one step forward from the player, so
    /// back returns to it — on every platform.
    ///
    /// iPhone and iPad push it on the player's own navigation stack: the player
    /// stays presented underneath and the system back button (or the edge
    /// swipe) pops straight back to it. The Mac pushes it on the window's
    /// browse history with the player marked as the step before, so the
    /// titlebar's back button (⌘[) reopens the player.
    @MainActor
    private func showPageFromPlayer(_ destination: BrowseDestination) {
        #if os(macOS)
        pendingArtistPage = destination
        #else
        if nowPlayingPresented {
            playerPath.append(PushRoute(id: UUID()) { AnyView(destination.page) })
        } else {
            pendingDetail = destination
        }
        #endif
    }

    static func artistMatch(_ name: String, in hits: [SearchHitDTO]) -> SearchHitDTO? {
        let wanted = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespaces)
        return hits.first { hit in
            guard hit.isBrowse, let id = hit.browseId, id.hasPrefix("UC") else { return false }
            return hit.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .trimmingCharacters(in: .whitespaces) == wanted
        }
    }

    /// Canonical tabs (UI spec §2). macOS Library sub-destinations live as
    /// extra cases so they can group under a `TabSection` in the sidebar.
    enum Tab: Int, Hashable {
        case home = 0, explore = 1, library = 2, search = 3
        case radio = 17
        case libraryYouTube = 4, librarySongs = 5, libraryAlbums = 6
        case libraryArtists = 7, libraryDownloads = 8, libraryWebDav = 10
        case libraryPlaylists = 11, librarySubscriptions = 12, libraryMadeForYou = 15
        case libraryOnDevice = 13
        /// One of the listener's own playlists, opened from the iPad sidebar.
        /// Which one is the sidebar's state; the tab only gives it a page.
        case sidebarPlaylist = 16
    }
}

/// The song a link names. Played by its id alone if YouTube does not answer in time.
private func linkedSong(_ id: String) async -> QueueEntry {
    let answers = AsyncStream<DetailPageModel.SongPayload?> { answer in
        let asking = Task {
            answer.yield(await PlaylistSuggestions.song(videoId: id))
            answer.finish()
        }
        let limit = Task {
            try? await Task.sleep(for: .seconds(5))
            answer.finish()
        }
        answer.onTermination = { _ in asking.cancel(); limit.cancel() }
    }
    guard let song = await answers.first(where: { _ in true }) ?? nil, !song.title.isEmpty else {
        return .youtube(videoId: id, title: "YouTube Music", artist: "", thumbnailUrl: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
    }
    var entry = song.asEntry()
    entry.isVideo = song.isVideo
    return entry
}

@MainActor
func consumeMusicLink(appModel: AppModel, controller: PlaybackController) {
    guard let json = MusicLink.shared.takePendingJson(),
          let data = json.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let kind = obj["kind"] as? String else { return }
    switch kind {
    case "track":
        if let id = obj["id"] as? String {
            let generation = controller.playGeneration
            Task {
                // Lyrics, scrobbles and other sources all go by the name, so it
                // is asked for before playing rather than put in afterwards.
                let entry = await linkedSong(id)
                // Something else was chosen while this was being looked up.
                guard controller.playGeneration == generation else { return }
                controller.play([entry], at: 0)
            }
        }
    case "page":
        if let id = obj["id"] as? String {
            appModel.openPage(browseId: id, title: "")
        }
    case "search":
        if let query = obj["query"] as? String {
            appModel.pendingSearchQuery = query
            appModel.requestedTab = .search
            appModel.focusSearch = true
            if obj["play"] as? Bool == true {
                Task {
                    if let hit = try? await InnertubeSearch.shared.search(query, scope: "songs").first(where: { !$0.isBrowse }) {
                        controller.play([hit.asEntry()], at: 0)
                    }
                }
            }
        }
    case "resume":
        if !controller.isPlaying { controller.togglePlayPause() }
    default:
        break
    }
}
