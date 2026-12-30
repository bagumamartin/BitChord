import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Root navigation shell — one `TabView` with `.sidebarAdaptable` (UI spec §2):
/// bottom tab bar on iOS, Apple Music's leading sidebar on macOS, from a
/// single declaration. Five canonical tabs, upstream icons, search role pinned
/// trailing. `@SceneStorage` keeps the last tab across launches.
struct RootView: View {
    @SceneStorage("bitchord.selectedTab") private var selection: Int = AppModel.Tab.home.rawValue
    @Environment(PlaybackController.self) private var controller
    @Environment(AppModel.self) private var appModel
    @Environment(AuthController.self) private var auth
    @State private var updateChecker = UpdateChecker.shared
    @State private var whatsNew = WhatsNewCenter.shared
    #if os(macOS)
    /// Which side panel is open beside the library, if any (M4).
    @State private var macInspector: MacInspectorKind?
    /// What the sidebar has selected.
    /// The window's history: the sidebar row and the pages pushed on it.
    @State private var navigator = MacNavigator()
    @State private var macColumns: NavigationSplitViewVisibility = .all
    private var macSide: MacSide {
        get { navigator.side }
        nonmutating set { navigator.side = newValue }
    }
    /// Home's scroll position, owned here rather than by HomeView: the detail
    /// column rebuilds on every sidebar row switch, and the reader's place in
    /// the feed should not be one of the things that resets.
    @State private var homeScroll = ScrollPosition()
    /// The listener's own playlists, listed in the sidebar as Music lists them.
    @State private var macPlaylists: [UserPlaylistDTO] = []
    #endif
    @State private var homeFeed = FeedLoader(.home)
    #if os(iOS)
    @Namespace private var nowPlayingZoom
    /// Regular width is the iPad layout — on any device. A Max phone turned
    /// sideways is a regular-width window too, and it has the room.
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The listener's own playlists, listed in the iPad's sidebar as Music
    /// lists them.
    @State private var sidebarPlaylists: [UserPlaylistDTO] = []
    /// The sidebar playlist row being passed through to Library > Playlists.
    @State private var passingPlaylist: String?
    /// Each iPad tab's page history; a playlist chosen in the sidebar is pushed
    /// on Library > Playlists, so the tab bar shows Library rather than a tab
    /// of its own.
    @State private var pageHistories = PageHistories()
    @State private var sidebarGuard = SidebarSelectionGuard()
    /// The adaptable sidebar only honours a section's default visibility with
    /// customisation on, and it keeps the Playlists section out of the tab bar.
    @State private var tabCustomization = TabViewCustomization()
    /// The playlists' artwork for their sidebar rows, by playlist id. A sidebar
    /// row takes an image, not a view, so it is fetched ahead.
    @State private var sidebarArtwork: [String: UIImage] = [:]
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(OnboardingView.doneKey) private var onboardingDone = false
    @State private var onboardingPresented = false
    /// The one selected row in the window, shared by every list.
    @State private var rowSelection = RowSelection()

    @AppStorage(SignerApp.key) private var updateSigner = SignerApp.esignReborn.rawValue
    @Environment(\.openURL) private var openUpdateURL
    @State private var updateDetails: AppReleaseUpdate?

    var body: some View {
        shell
        #if os(iOS)
        .songInfoSheetHost(active: !appModel.nowPlayingPresented)
        .playlistPickerHost(active: !appModel.nowPlayingPresented)
        #else
        .songInfoSheetHost()
        .playlistPickerHost()
        #endif
        .environment(\.rowSelection, rowSelection)
        .accessibilityHidden(onboardingPresented)
        .overlay {
            if onboardingPresented {
                OnboardingView {
                    onboardingDone = true
                    withAnimation(.smooth(duration: reduceMotion ? 0.25 : 0.75)) { onboardingPresented = false }
                }
                .transition(WelcomeParting.transition(reduceMotion))
            }
        }
        .onAppear {
            // Before the first frame, so a new install opens on the welcome
            // rather than on a glimpse of Home.
            if !onboardingDone, !auth.signedIn { onboardingPresented = true }
        }
        .task {
            // First run only. Someone upgrading — signed in, or with a queue
            // to come back to — has already onboarded themselves.
            guard !onboardingDone else { return }
            try? await Task.sleep(for: .milliseconds(700))
            if !onboardingPresented || !controller.queue.isEmpty {
                onboardingDone = true
                onboardingPresented = false
            }
        }
        .onChange(of: appModel.requestedTab) { _, requested in
            guard let requested else { return }
            selection = resolvedTab(requested).rawValue
            #if os(macOS)
            macSide = MacSide(tab: requested)
            #endif
            appModel.requestedTab = nil
        }
        .sheet(isPresented: Binding(
            get: { auth.loginPresented },
            set: { auth.loginPresented = $0 }
        )) {
            NavigationStack {
                YtMusicLoginView(
                    onCaptured: { session, done in
                        auth.accept(session) { accepted in
                            if accepted { auth.loginPresented = false }
                            done(accepted)
                        }
                    },
                    onDismiss: { auth.loginPresented = false }
                )
            }
            #if os(macOS)
            .frame(minWidth: 720, minHeight: 640)
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: Binding(
            get: { appModel.downloadManagerPresented },
            set: { appModel.downloadManagerPresented = $0 }
        )) {
            DownloadManagerView().toastHost()
        }
        #endif
        // Listen Together, presented over whatever the listener was doing. A party
        // invite is a request to look at a party, and the screen that answers it has
        // to be the one that arrives.
        .sheet(isPresented: Binding(
            get: { appModel.listenTogetherPresented },
            set: { appModel.listenTogetherPresented = $0 }
        )) {
            NavigationStack { ListenTogetherView() }.toastHost()
        }
        .sheet(isPresented: Binding(
            get: { appModel.partyMembersPresented },
            set: { appModel.partyMembersPresented = $0 }
        )) {
            PartyMembersSheet()
                .environment(PartyStore.shared)
                .toastHost()
        }
        // The first-run model offer. Its own sheet at the root, because it is the
        // one question the app asks before it has been used at all and it must not
        // be attached to a screen the listener might never open.
        .sheet(isPresented: Binding(
            get: { appModel.automixModelsPresented },
            set: { appModel.automixModelsPresented = $0 }
        )) {
            AutomixModelsSheet(onDecline: { appModel.declineAutomixModels() }).toastHost()
        }
        .sheet(item: Binding(
            get: { appModel.pendingDetail },
            set: { appModel.pendingDetail = $0 }
        )) { dest in
            NavigationStack {
                dest.page
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { appModel.pendingDetail = nil }
                        }
                    }
            }
            .toastHost()
            #if os(macOS)
            .frame(minWidth: 720, minHeight: 640)
            #endif
        }
        .alert("Only 5 playlists can be pinned", isPresented: Binding(
            get: { appModel.pinLimitAlert },
            set: { appModel.pinLimitAlert = $0 }
        )) {
            Button("OK", role: .cancel) {}
        }
        .alert("Rename Playlist", isPresented: Binding(
            get: { appModel.playlistRename != nil },
            set: { if !$0 { appModel.playlistRename = nil } }
        )) {
            RenamePlaylistAlert()
        }
        #if os(iOS)
        .alert("A BitChord update is available", isPresented: Binding(
            get: { updateChecker.available != nil },
            set: { if !$0 { updateChecker.dismiss() } }
        ), presenting: updateChecker.available) { release in
            if let url = SignerApp(rawValue: updateSigner)?.install(release.download?.url) {
                Button("Update with \(updateSigner)") {
                    openUpdateURL(url) { accepted in
                        if !accepted { updateDetails = release }
                    }
                }
            }
            Button("View Update") { updateDetails = release }
            Button("Later", role: .cancel) {}
        } message: { release in
            Text("BitChord \(release.identity.label) is available. Use the same signing team and bundle ID to keep your data.")
        }
        .sheet(item: $updateDetails) { release in UpdateSheet(release: release) }
        .modifier(RenewalPrompts(ready: onboardingDone && !onboardingPresented && whatsNew.entries.isEmpty))
        #endif
        .sheet(isPresented: Binding(
            get: { !whatsNew.entries.isEmpty },
            set: { if !$0 { whatsNew.entries = [] } }
        )) {
            WhatsNewSheet(entries: whatsNew.entries)
        }
        .onChange(of: tabBinding.wrappedValue) { old, new in
            #if os(iOS)
            // A regular-width iPad's field is a button that opens into a pill
            // and moves the tab bar aside; arriving at the page must not do
            // that by itself. Re-tapping the tab, ⌘F and the intents still do.
            if new == .tab(.search), sizeClass != .regular { appModel.focusSearch = true }
            #else
            if new == .search { appModel.focusSearch = true }
            #endif
            _ = old
        }
        #if os(macOS)
        .frame(minWidth: 860, minHeight: 600)
        // A menu item that asks for the queue or the lyrics opens the inspector
        // — unless the full player is up, in which case it owns both panes and
        // answers the request itself.
        .onChange(of: appModel.queueRevealRequested) { _, requested in
            guard requested, !appModel.nowPlayingPresented else { return }
            macInspector = .queue
            appModel.queueRevealRequested = false
        }
        .onChange(of: appModel.lyricsRevealRequested) { _, requested in
            guard requested, !appModel.nowPlayingPresented else { return }
            macInspector = .lyrics
            appModel.lyricsRevealRequested = false
        }
        .onChange(of: appModel.lyricsKeyPresses) { _, _ in
            guard !appModel.nowPlayingPresented else { return }
            macInspector = macInspector == .lyrics ? nil : .lyrics
        }
        // A page opened from the player (an artist from the credit line, the
        // album from the title) is pushed on the window's browse stack with
        // the player as the step back: back, or ⌘[, reopens the player rather
        // than landing on whatever page the player had covered. The player
        // closes in the same update as the push, so nothing in between shows.
        .onChange(of: appModel.pendingArtistPage) { _, destination in
            guard let destination else { return }
            appModel.pendingArtistPage = nil
            let route = PushRoute(id: UUID()) { AnyView(destination.page) }
            if appModel.nowPlayingPresented {
                navigator.pushFromPlayer(route)
                appModel.nowPlayingPresented = false
            } else {
                navigator.path.append(route)
            }
        }
        .onAppear {
            navigator.onReturnToPlayer = { [appModel] in appModel.nowPlayingPresented = true }
        }
        #endif
        .preferredColorScheme(appModel.preferredScheme)
        .environment(\.locale, appModel.appLanguage.isEmpty ? .autoupdatingCurrent : Locale(identifier: appModel.appLanguage))
        .overlay {
            // At the top of the tree, so a notice raised from a context menu is
            // never clipped by the view that raised it. Covers and sheets carry
            // their own host, because nothing here can rise above them.
            ToastHost()
        }
        // Playback failures are reported here rather than as a banner inside each
        // feed. `lastError` is a *playback* error — "Audio engine failed to start"
        // has nothing to do with a feed that happened to be on screen — and it
        // used to be rendered as a hard-coded red bar at the top of Home,
        // Explore and Search results, which is both the wrong place and the wrong
        // severity for a transient failure.
        .background { PlaybackWatcher() }
    }

    @ViewBuilder
    private var shell: some View {
        #if os(macOS)
        macShell
        #else
        contentStack
        .task(id: "\(auth.sessionEpoch)-\(sizeClass == .regular)") { await loadSidebarPlaylists() }
        .onReceive(NotificationCenter.default.publisher(for: .libraryPlaylistsChanged)) { _ in
            Task { await loadSidebarPlaylists() }
        }
        .environment(\.nowPlayingZoomNamespace, nowPlayingZoom)
        .modifier(NowPlayingTakeover(
            isPresented: Binding(
                get: { appModel.nowPlayingPresented },
                set: { appModel.nowPlayingPresented = $0 }
            ),
            zoomNamespace: nowPlayingZoom
        ))
        #endif
    }

    #if os(iOS)
    private var contentStack: some View {
        // Keep every tab and its navigation/scroll state mounted while Settings
        // covers it. Replacing tabShell recreates the feeds when returning.
        ZStack {
            tabShell
                .opacity(appModel.settingsPresented ? 0 : 1)
                .allowsHitTesting(!appModel.settingsPresented)
                .accessibilityHidden(appModel.settingsPresented)
            if appModel.settingsPresented, sizeClass == .regular {
                // The split view is the root here. Inside a stack of its own,
                // links in the detail column pushed nothing.
                SettingsView(embedded: true, onBack: { appModel.settingsPresented = false })
            } else if appModel.settingsPresented {
                NavigationStack {
                    SettingsView(embedded: true)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button { appModel.settingsPresented = false } label: {
                                    Label("Back", systemImage: "chevron.backward")
                                }
                            }
                        }
                }
            }
        }
    }

    private func loadSidebarPlaylists() async {
        guard auth.signedIn, sizeClass == .regular else {
            sidebarPlaylists = []
            return
        }
        var seen = Set<String>()
        let owned = await LibraryActions.userPlaylists().filter { seen.insert($0.playlistId).inserted }
        // Liked Music heads the list, as it heads the Playlists page: YouTube's
        // own playlist of what was liked, which the account's list leaves out.
        sidebarPlaylists = (seen.contains(SidebarArtwork.likedMusicId) ? [] : [
            UserPlaylistDTO(playlistId: SidebarArtwork.likedMusicId, title: "Liked Music", subtitle: "", thumbnailUrl: nil)
        ]) + owned
        sidebarArtwork[SidebarArtwork.likedMusicId] = SidebarArtwork.likedMusic
        for playlist in sidebarPlaylists where sidebarArtwork[playlist.playlistId] == nil {
            guard let url = playlist.thumbnailUrl,
                  let art = await SidebarArtwork.load(url) else { continue }
            sidebarArtwork[playlist.playlistId] = art
        }
    }

    /// The tabs that are pages of the Library rather than tabs of their own.
    private static func isLibrarySection(_ tab: AppModel.Tab) -> Bool {
        tab != .radio && tab.rawValue >= AppModel.Tab.libraryYouTube.rawValue
    }

    private func librarySection(_ section: AppModel.Tab) -> some View {
        Group {
            switch section {
            case .libraryPlaylists: LibraryView(lockedSection: .playlists)
            case .librarySongs: LibraryView(lockedSection: .songs)
            case .libraryAlbums: LibraryView(lockedSection: .albums)
            case .libraryArtists: LibraryView(lockedSection: .artists)
            case .librarySubscriptions: LibraryView(lockedSection: .subscriptions)
            case .libraryMadeForYou: LibraryView(lockedSection: .madeForYou)
            case .libraryDownloads: LibraryView(lockedSection: .downloads)
            case .libraryOnDevice: LibraryView(lockedSection: .ondevice)
            case .libraryWebDav: LibraryView(lockedSection: .webdav)
            default: LibraryView(lockedSection: .youtube)
            }
        }
        .historyStack(pageHistories.navigator(RootPage.tab(section)))
        .modifier(iPadPlaybackChrome())
    }

    /// The sidebar's Library rows: the sections of the phone's one Library page.
    private static let librarySections: [(tab: AppModel.Tab, title: LocalizedStringKey, symbol: String)] = [
        (.libraryYouTube, "Recently Played", "clock"),
        (.libraryArtists, "Artists", "music.mic"),
        (.libraryAlbums, "Albums", "square.stack"),
        (.librarySongs, "Songs", "music.note"),
        (.librarySubscriptions, "Subscriptions", "bell"),
        (.libraryMadeForYou, "Made for You", "person.crop.square"),
        (.libraryDownloads, "Downloads", "arrow.down.circle"),
        (.libraryOnDevice, "On Device", "music.note.house"),
        (.libraryPlaylists, "Playlists", "music.note.list"),
    ]
    #endif

    #if os(macOS)
    /// The Mac window: a real sidebar, a detail column, and the full player over
    /// both.
    ///
    /// The sidebar is a `NavigationSplitView` rather than the adaptable
    /// `TabView` the iPad uses. That is not a style preference: a `TabView`'s
    /// sidebar is generated from its `Tab`s and cannot hold the listener's own
    /// playlists, which is exactly what Music puts there.
    private var macShell: some View {
        // The player lies over the whole split view, which stays mounted and
        // where it is: the player grows out of the pill and goes back into it.
        macSplit
            .overlay { MacPlayerHost() }
        .task(id: auth.sessionEpoch) { await loadMacPlaylists() }
        .onReceive(NotificationCenter.default.publisher(for: .libraryPlaylistsChanged)) { _ in
            Task { await loadMacPlaylists() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playlistDeleted)) { note in
            // A deleted playlist's detail page cannot dismiss itself here — the
            // split view's detail column is not a stack — so the shell moves the
            // sidebar to Playlists, where the deletion is visible.
            guard let deleted = note.userInfo?["browseId"] as? String else { return }
            if case .playlist(let shown, _) = macSide, shown == deleted {
                navigator.replaceSide(.playlists)
                selection = MacSide.playlists.tab.rawValue
            }
        }
        .onAppear {
            // Reopen the row the window was left on.
            navigator.replaceSide(MacSide(tab: resolvedTab(AppModel.Tab(rawValue: selection) ?? .home)))
        }
    }

    private var macSplit: some View {
        NavigationSplitView(columnVisibility: $macColumns) {
            macSidebar
                .accessibilityHidden(appModel.nowPlayingPresented)
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 320)
        } detail: {
            ZStack(alignment: .trailing) {
                // One stack for every row, bound to the window's history, so
                // back and forward cover a page opened on any of them.
                // Kept outside the inspector animation so opening Queue or
                // Lyrics never forces Home/Library shelves to reflow.
                NavigationStack(path: Binding(
                    get: { navigator.path },
                    set: { navigator.path = $0 }
                )) {
                    macDetail
                        .modifier(MacPillInset())
                        .navigationDestination(for: PushRoute.self) { route in
                            route.make()
                                .modifier(MacPillInset())
                                // The titlebar's own back button is the way back.
                                .navigationBarBackButtonHidden(true)
                        }
                }
                .environment(\.inBrowseStack, true)

                // Lyrics and the queue glide over the trailing edge as a
                // GPU-composited drawer (matching Music on macOS) without
                // resizing the browse stack or tripping AppKit's system
                // inspector toolbar loop.
                MacInspectorDrawer(selection: macInspector)
            }
            .clipped()
            .environment(\.macInspectorSelection, $macInspector)
            // Nothing to draw under a player that fills the window.
            .opacity(MacPlayerMorph.shared.open ? 0 : 1)
            .allowsHitTesting(!appModel.nowPlayingPresented)
            .accessibilityHidden(appModel.nowPlayingPresented)
        }
        .navigationSplitViewStyle(.balanced)
        .overlay(alignment: .topLeading) {
            MacWindowToolbar(
                away: onboardingPresented || (MacPlayerMorph.shared.mounted && !MacPlayerMorph.shared.leaving),
                covered: onboardingPresented || MacPlayerMorph.shared.open,
                player: MacPlayerMorph.shared.mounted && !MacPlayerMorph.shared.leaving
            )
                .frame(width: 0, height: 0)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                MacHistoryButtons(navigator: navigator)
                    .disabled(appModel.nowPlayingPresented)
            }
            // Pages with their own trailing primaryAction items append
            // MacWindowControls after them so Profile and Downloads stay
            // at the right-most end of the titlebar.
            if !macSide.hostsOwnToolbarControls || !navigator.path.isEmpty {
                MacWindowControls()
            }
        }
    }

    private var macSidebar: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                macSideRow(.home, "Home", "house")
                macSideRow(.explore, "Explore", "square.grid.2x2")
                macSideRow(.radio, "Radio", "dot.radiowaves.left.and.right")
                // Music keeps Search with the top-level destinations.
                macSideRow(.search, "Search", "magnifyingglass")

                macSectionHeader("Library")
                macSideRow(.recent, "Recently Played", "clock")
                macSideRow(.artists, "Artists", "music.mic")
                macSideRow(.albums, "Albums", "square.stack")
                macSideRow(.songs, "Songs", "music.note")
                macSideRow(.subscriptions, "Subscriptions", "bell")
                macSideRow(.madeForYou, "Made for You", "person.crop.square")
                macSideRow(.downloads, "Downloads", "arrow.down.circle")
                macSideRow(.onDevice, "On Device", "music.note.house")
                macSideRow(.playlists, "Playlists", "music.note.list")
                if WebDavStore.shared.isConfigured {
                    macSideRow(.webdav, "WebDAV", "cloud")
                }

                // Music's own section. It is the reason this sidebar is a split view:
                // the adaptable TabView could not draw it.
                if auth.signedIn || !macPlaylists.isEmpty {
                    macSectionHeader("Playlists")
                    // Liked Music heads the list, as it heads the Playlists
                    // page and the iPad sidebar: YouTube's own playlist of
                    // what was liked, which the account's list leaves out.
                    if auth.signedIn {
                        macPlaylistRow(id: "VLLM", title: String(localized: "Liked Music")) {
                            LikedMusicArtwork(side: 20, cornerRadius: 4, symbolScale: 0.5)
                        }
                    }
                    ForEach(macPlaylists) { playlist in
                        // Each playlist by its own artwork, as the iPad's
                        // sidebar shows them, rather than one shared glyph.
                        macPlaylistRow(id: playlist.browseId, title: playlist.title) {
                            ArtworkView(url: playlist.thumbnailUrl, data: nil, side: 20)
                                .frame(width: 20, height: 20)
                                .clipShape(.rect(cornerRadius: 4, style: .continuous))
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
        .navigationTitle("BitChord")
    }

    @ViewBuilder
    private func macSideRow(_ side: MacSide, _ title: LocalizedStringKey, _ icon: String) -> some View {
        let isSelected = macSide == side
        MacSidebarRow(
            isSelected: isSelected,
            title: Text(title),
            icon: Image(systemName: icon)
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.85))
        ) {
            macSideBinding.wrappedValue = side
        }
    }

    @ViewBuilder
    private func macPlaylistRow<Icon: View>(id: String, title: String, @ViewBuilder icon: () -> Icon) -> some View {
        let side = MacSide.playlist(id: id, title: title)
        MacSidebarRow(
            isSelected: macSide == side,
            title: Text(title),
            icon: icon()
        ) {
            macSideBinding.wrappedValue = side
        }
    }

    private func macSectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 12)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var macDetail: some View {
        switch macSide {
        case .home:
            HomeView(feed: homeFeed, scrollPosition: $homeScroll)
        case .explore:
            ExploreView()
        case .radio:
            RadioView()
        case .recent:
            LibraryView(lockedSection: .youtube)
        case .songs:
            LibraryView(lockedSection: .songs, hostsWindowControls: navigator.path.isEmpty)
        case .albums:
            LibraryView(lockedSection: .albums, hostsWindowControls: navigator.path.isEmpty)
        case .artists:
            LibraryView(lockedSection: .artists, hostsWindowControls: navigator.path.isEmpty)
        case .playlists:
            LibraryView(lockedSection: .playlists, hostsWindowControls: navigator.path.isEmpty)
        case .subscriptions:
            LibraryView(lockedSection: .subscriptions)
        case .madeForYou:
            LibraryView(lockedSection: .madeForYou)
        case .downloads:
            LibraryView(lockedSection: .downloads)
        case .onDevice:
            LibraryView(lockedSection: .ondevice)
        case .webdav:
            LibraryView(lockedSection: .webdav)
        case .search:
            SearchView(
                showsMacToolbar: navigator.path.isEmpty,
                hostsWindowControls: navigator.path.isEmpty
            )
        case .playlist(let id, let title):
            DetailView(browseId: id, initialTitle: title)
                .id(id)
        }
    }

    private var macSideBinding: Binding<MacSide> {
        Binding(
            get: { macSide },
            set: { side in
                // Same rule as the iPhone tabs: arriving at Search puts the
                // cursor in its field.
                if side == .search { appModel.focusSearch = true }
                macSide = side
                selection = side.tab.rawValue
            }
        )
    }

    private func loadMacPlaylists() async {
        guard auth.signedIn else {
            macPlaylists = []
            return
        }
        // One row per playlist id: the list can repeat one (ForEach then draws
        // it more than once), while two playlists may share a title. Liked
        // Music ("LM", also returned as "VLLM") is added manually at the top
        // of the sidebar section, as the iPad does, so it is filtered out here.
        var seen = Set<String>(["LM", "VLLM"])
        macPlaylists = await LibraryActions.userPlaylists().filter { seen.insert($0.playlistId).inserted }
    }
    #endif

    #if os(iOS)
    /// What the iPad's tabs and sidebar rows select: one of the tabs, or one of
    /// the listener's playlists, which each have a sidebar row of their own.
    enum RootPage: Hashable {
        case tab(AppModel.Tab)
        case playlist(String)
    }

    @Environment(\.colorScheme) private var sidebarScheme

    private func sidebarLabel(_ title: LocalizedStringKey, symbol: String, tab: AppModel.Tab) -> some View {
        let icons = SidebarSymbols.pair(symbol, dark: sidebarScheme == .dark)
        let active = resolvedTab(AppModel.Tab(rawValue: selection) ?? .home) == tab
        return Label { Text(title) } icon: {
            Image(uiImage: active ? icons.active : icons.idle).renderingMode(.original)
        }
    }

    private var tabShell: some View {
        TabView(selection: tabBinding) {
            if sizeClass == .regular {
                // The system's adaptable sidebar, as Music has it: the toggle at
                // the head of the top tab bar opens it, and the one in it closes
                // it. The bar shows Home, Explore, Radio, the Library section and
                // Search; the playlists are the sidebar's alone.
                Tab(value: RootPage.tab(.home)) {
                    HomeView(feed: homeFeed)
                        .historyStack(pageHistories.navigator(RootPage.tab(.home)))
                        .modifier(iPadPlaybackChrome())
                } label: {
                    sidebarLabel("Home", symbol: "house.fill", tab: .home)
                }
                Tab(value: RootPage.tab(.explore)) {
                    ExploreView()
                        .historyStack(pageHistories.navigator(RootPage.tab(.explore)))
                        .modifier(iPadPlaybackChrome())
                } label: {
                    sidebarLabel("Explore", symbol: "square.grid.2x2.fill", tab: .explore)
                }
                Tab(value: RootPage.tab(.radio)) {
                    RadioView()
                        .historyStack(pageHistories.navigator(RootPage.tab(.radio)))
                        .modifier(iPadPlaybackChrome())
                } label: {
                    sidebarLabel("Radio", symbol: "dot.radiowaves.left.and.right", tab: .radio)
                }
                TabSection("Library") {
                    // Programmatic destination for the group button. No visible
                    // category owns the landing page or shares its history.
                    Tab(value: RootPage.tab(.library)) {
                        LibraryView()
                            .environment(\.openLibraryShelf, { tab in
                                pageHistories.navigator(RootPage.tab(tab)).path = []
                                selection = tab.rawValue
                            })
                            .historyStack(pageHistories.navigator(RootPage.tab(.library)))
                            .modifier(iPadPlaybackChrome())
                    } label: { Text("Library") }
                    .customizationID("bitchord.library.overview")
                    .defaultVisibility(.hidden, for: .sidebar)
                    .customizationBehavior(.disabled, for: .sidebar)
                    .tabPlacement(.sidebarOnly)

                    ForEach(Self.librarySections, id: \.tab) { section in
                        Tab(value: RootPage.tab(section.tab)) {
                            librarySection(section.tab)
                        } label: {
                            sidebarLabel(section.title, symbol: section.symbol, tab: section.tab)
                        }
                    }
                    if WebDavStore.shared.isConfigured {
                        Tab(value: RootPage.tab(.libraryWebDav)) {
                            librarySection(.libraryWebDav)
                        } label: {
                            sidebarLabel("WebDAV", symbol: "cloud", tab: .libraryWebDav)
                        }
                    }
                }
                Tab(value: RootPage.tab(.search), role: .search) {
                    SearchView()
                        .historyStack(pageHistories.navigator(RootPage.tab(.search)))
                        .modifier(iPadPlaybackChrome())
                } label: {
                    sidebarLabel("Search", symbol: "magnifyingglass", tab: .search)
                }
                // The listener's own playlists, each by its own artwork, as the
                // Mac's sidebar has them. Sidebar rows only: each opens inside
                // Library > Playlists.
                TabSection("Playlists") {
                    ForEach(sidebarPlaylists) { playlist in
                        Tab(value: RootPage.playlist(playlist.playlistId)) {
                            // Passed through: choosing the row opens the
                            // playlist in Library > Playlists (`tabBinding`).
                            Color.clear
                        } label: {
                            Label {
                                Text(playlist.title)
                            } icon: {
                                if let art = sidebarArtwork[playlist.playlistId] {
                                    Image(uiImage: art).renderingMode(.original)
                                } else {
                                    Image(systemName: "music.note.list")
                                }
                            }
                        }
                        .customizationID("bitchord.sidebar.playlist.\(playlist.playlistId)")
                        .tabPlacement(.sidebarOnly)
                    }
                }
                .customizationID("bitchord.sidebar.playlists")
                .defaultVisibility(.hidden, for: .tabBar)
            } else {
                Tab("Home", systemImage: "house.fill", value: RootPage.tab(.home)) {
                    HomeView(feed: homeFeed)
                }
                Tab("Explore", systemImage: "square.grid.2x2.fill", value: RootPage.tab(.explore)) {
                    ExploreView()
                }
                Tab("Radio", systemImage: "dot.radiowaves.left.and.right", value: RootPage.tab(.radio)) {
                    RadioView()
                }
                Tab("Library", systemImage: "square.stack.fill", value: RootPage.tab(.library)) {
                    LibraryView()
                }
                Tab("Search", systemImage: "magnifyingglass", value: RootPage.tab(.search), role: .search) {
                    SearchView()
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabViewCustomization($tabCustomization)
        .environment(\.sidebarGuard, sidebarGuard)
        .onAppear {
            sidebarGuard.onLibrary = { [pageHistories, destination = $selection] in
                pageHistories.navigator(RootPage.tab(.library)).path = []
                destination.wrappedValue = AppModel.Tab.library.rawValue
            }
            sidebarGuard.onPlaylist = { index in
                if sidebarPlaylists.indices.contains(index) { openSidebarPlaylist(sidebarPlaylists[index].playlistId) }
            }
        }
        .onDisappear {
            sidebarGuard.onPlaylist = { _ in }
        }
        .tabViewSidebarBottomBar { IPadSidebarFooter() }
        .modifier(PlaybackPillMount())
    }
    #endif

    #if os(iOS)
    private var tabBinding: Binding<RootPage> {
        Binding(
            get: {
                if let passing = passingPlaylist { return .playlist(passing) }
                let tab = resolvedTab(AppModel.Tab(rawValue: selection) ?? .home)
                return .tab(tab)
            },
            set: { page in
                guard case .tab(let newTab) = page else {
                    // Normally refused before it gets here (SidebarSelectionGuard).
                    // If it does arrive, the selection rests on the row for one
                    // turn: handing the `TabView` back the value it already had
                    // would leave it on the row's empty page.
                    if case .playlist(let id) = page {
                        passingPlaylist = id
                        Task { @MainActor in
                            passingPlaylist = nil
                            openSidebarPlaylist(id)
                        }
                    }
                    return
                }
                // SwiftUI can write the group's child after a top-bar retap.
                // Only an explicit sidebar selection should open a category.
                if sizeClass == .regular, Self.isLibrarySection(newTab),
                   sidebarGuard.controller?.sidebar.isHidden == true {
                    sidebarGuard.onLibrary()
                    return
                }
                Self.noteSearchRetap(newTab, current: resolvedTab(AppModel.Tab(rawValue: selection) ?? .home), appModel: appModel)
                selection = newTab.rawValue
            }
        )
    }

    /// Opens a sidebar playlist inside Library > Playlists, pushed on that tab's
    /// history so back returns to the list.
    private func openSidebarPlaylist(_ id: String) {
        guard let playlist = sidebarPlaylists.first(where: { $0.playlistId == id }) else { return }
        pageHistories.navigator(RootPage.tab(.libraryPlaylists)).path = [PushRoute(id: UUID()) {
            AnyView(DetailView(browseId: playlist.browseId, initialTitle: playlist.title))
        }]
        selection = AppModel.Tab.libraryPlaylists.rawValue
    }
    #else
    private var tabBinding: Binding<AppModel.Tab> {
        Binding(
            get: { resolvedTab(AppModel.Tab(rawValue: selection) ?? .home) },
            set: { newTab in
                Self.noteSearchRetap(newTab, current: resolvedTab(AppModel.Tab(rawValue: selection) ?? .home), appModel: appModel)
                selection = newTab.rawValue
            }
        )
    }
    #endif

    /// Upstream's `searchFocusTrigger`: re-tapping the tab that is already
    /// selected focuses its search field rather than doing nothing. A `TabView`
    /// cannot tell a re-tap from a no-op tap on its own — the binding's setter
    /// only sees the value it is being set to — so the "same tab again" case is
    /// recognised here.
    ///
    /// Only Search, because a field is the only thing on any of the other tabs
    /// that a re-tap could reasonably mean. A re-tap that scrolled Home to the
    /// top or popped the Library back would be inventing behaviour nobody asked
    /// for.
    private static func noteSearchRetap(_ tab: AppModel.Tab, current: AppModel.Tab, appModel: AppModel) {
        if tab == .search, tab == current { appModel.searchFocusTrigger &+= 1 }
    }

    private func resolvedTab(_ tab: AppModel.Tab) -> AppModel.Tab {
        #if os(macOS)
        if tab == .library { return .libraryYouTube }
        return tab
        #else
        if sizeClass == .regular {
            // A playlist chosen in an earlier launch is not remembered; its list is.
            if tab == .sidebarPlaylist { return .libraryPlaylists }
            return tab
        }
        // Radio has its own phone tab. The previous Radio tab borrowed the Made
        // for You raw value, so that saved selection migrates to Radio as well;
        // other library sections chosen on iPad land on the unified Library tab.
        if tab == .radio || tab == .libraryMadeForYou { return .radio }
        return Self.isLibrarySection(tab) ? .library : tab
        #endif
    }
}

#if os(macOS)
/// What the Mac sidebar can select: a destination, or one of the listener's own
/// playlists.
enum MacSide: Hashable {
    case home, explore, radio, recent, songs, albums, artists, playlists
    case subscriptions, madeForYou, downloads, onDevice, webdav, search
    case playlist(id: String, title: String)

    /// A deep link or a menu item names one of the canonical tabs; the sidebar
    /// has one row for each of them.
    init(tab: AppModel.Tab) {
        switch tab {
        case .home: self = .home
        case .explore: self = .explore
        case .radio: self = .radio
        case .library, .libraryYouTube: self = .recent
        case .librarySongs: self = .songs
        case .libraryAlbums: self = .albums
        case .libraryArtists: self = .artists
        case .libraryPlaylists, .sidebarPlaylist: self = .playlists
        case .librarySubscriptions: self = .subscriptions
        case .libraryMadeForYou: self = .madeForYou
        case .libraryDownloads: self = .downloads
        case .libraryOnDevice: self = .onDevice
        case .libraryWebDav: self = .webdav
        case .search: self = .search
        }
    }

    /// The canonical tab to remember this row as, in the same scene storage the
    /// iOS tabs use, so the Mac reopens where it was left.
    var tab: AppModel.Tab {
        switch self {
        case .home: .home
        case .explore: .explore
        case .radio: .radio
        case .recent: .libraryYouTube
        case .songs: .librarySongs
        case .albums: .libraryAlbums
        case .artists: .libraryArtists
        case .playlists, .playlist: .libraryPlaylists
        case .subscriptions: .librarySubscriptions
        case .madeForYou: .libraryMadeForYou
        case .downloads: .libraryDownloads
        case .onDevice: .libraryOnDevice
        case .webdav: .libraryWebDav
        case .search: .search
        }
    }

    var hostsOwnToolbarControls: Bool {
        switch self {
        case .home, .search, .songs, .albums, .artists, .playlists:
            true
        default:
            false
        }
    }
}

/// A sidebar row drawn as a subtle translucent pill rather than AppKit's solid
/// selection rectangle. The pill fills with `Color.primary` at low opacity when
/// selected or hovered; the leading icon takes the accent tint when selected.
private struct MacSidebarRow<Icon: View>: View {
    let isSelected: Bool
    let title: Text
    let icon: Icon
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                icon
                    .frame(width: 20, height: 20)
                title
                    .fontWeight(isSelected ? .medium : .regular)
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(backgroundColor)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var backgroundColor: Color {
        if isSelected { return Color.primary.opacity(0.11) }
        if isHovered { return Color.primary.opacity(0.06) }
        return .clear
    }
}

/// Configure the system-generated toolbar items without creating another
/// sidebar button. TabView puts its toggle in the sidebar's toolbar section;
/// that section can have no room for it when the sidebar is collapsed.
private struct MacWindowToolbar: NSViewRepresentable {
    /// The player has the window, and with it the titlebar's row.
    let away: Bool
    /// It is at rest there.
    let covered: Bool
    /// The player's own controls are in the titlebar's row.
    let player: Bool

    func makeNSView(context: Context) -> MacWindowToolbarView { MacWindowToolbarView() }
    func updateNSView(_ nsView: MacWindowToolbarView, context: Context) {
        nsView.set(away: away, covered: covered, player: player)
    }
}

/// The titlebar lies over the window's content and keeps every click in its row,
/// even with nothing of its own there. Under the window's buttons, this gives
/// them to the content instead while the player has its controls there.
private final class MacTitlebarClicks: NSView {
    var passes = false
    private weak var main: NSWindow?

    func lie(in bar: NSView, of window: NSWindow) {
        main = window
        guard superview !== bar else { return }
        frame = bar.bounds
        autoresizingMask = [.width, .height]
        bar.addSubview(self, positioned: .below, relativeTo: nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // In full screen the titlebar is a window of its own.
        guard passes, let superview, let window, window === main,
              let content = window.contentView, let frame = content.superview else { return nil }
        return content.hitTest(frame.convert(superview.convert(point, to: nil), from: nil))
    }
}

private final class MacWindowToolbarView: NSView {
    private var away = false
    private var covered = false
    private let clicks = MacTitlebarClicks()
    private var observers: [NSObjectProtocol] = []
    private var updateScheduled = false
    private var isConfiguring = false

    func set(away: Bool, covered: Bool, player: Bool) {
        clicks.passes = player
        guard away != self.away || covered != self.covered else { return }
        let fades = away != self.away
        self.away = away
        self.covered = covered
        showToolbar(animated: fades)
    }

    /// The toolbar goes as one piece. Its items stay in it: taken out one by
    /// one, the system's own sidebar button kept coming back over the player.
    /// In full screen it is a strip with a background of its own, so there it
    /// is folded away.
    private func showToolbar(animated: Bool) {
        guard let window, let bar = window.standardWindowButton(.closeButton)?.superview else { return }
        let fullScreen = window.styleMask.contains(.fullScreen)
        if let toolbar = window.toolbar {
            let visible = !(fullScreen && covered)
            if toolbar.isVisible != visible { toolbar.isVisible = visible }
        }
        clicks.lie(in: bar, of: window)
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map { window.standardWindowButton($0) }
        for view in bar.subviews where view !== clicks && !buttons.contains(where: { $0 === view }) {
            let alpha: CGFloat = away ? 0 : 1
            guard view.alphaValue != alpha || view.isHidden != (away && !animated) else { continue }
            if animated {
                view.isHidden = false
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    view.animator().alphaValue = alpha
                } completionHandler: { [weak self, weak view] in
                    MainActor.assumeIsolated { view?.isHidden = self?.away ?? false }
                }
            } else {
                view.alphaValue = alpha
                view.isHidden = away
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        guard let window else { return }
        for name in [NSToolbar.willAddItemNotification, NSToolbar.didRemoveItemNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, !self.isConfiguring, (note.object as? NSToolbar) === self.window?.toolbar else { return }
                self.scheduleUpdate()
            })
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                self?.scheduleUpdate()
            })
        }
        scheduleUpdate()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func scheduleUpdate() {
        guard window != nil, !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateScheduled = false
            self.configureToolbar()
        }
    }

    private func configureToolbar() {
        guard let toolbar = window?.toolbar, !isConfiguring else { return }
        isConfiguring = true
        defer { isConfiguring = false }
        // The sidebar toggle belongs in the sidebar's own titlebar, beside
        // the traffic lights, as in Music and Finder — not floating at the
        // head of the content column. Keep SwiftUI's own control and
        // action: reinserting its identifier asks the window's existing
        // toolbar delegate for the same item.
        if let toggleIndex = toolbar.items.firstIndex(where: Self.isSidebarToggle),
           let dividerIndex = toolbar.items.firstIndex(where: {
               $0 is NSTrackingSeparatorToolbarItem
           }), toggleIndex > dividerIndex {
            let identifier = toolbar.items[toggleIndex].itemIdentifier
            toolbar.removeItem(at: toggleIndex)
            toolbar.insertItem(withItemIdentifier: identifier, at: dividerIndex)
        }
        if let toggle = toolbar.items.first(where: Self.isSidebarToggle) {
            toggle.visibilityPriority = .user
        }
        if away { showToolbar(animated: false) }
    }

    private static func isSidebarToggle(_ item: NSToolbarItem) -> Bool {
        item.itemIdentifier == .toggleSidebar
            || item.itemIdentifier.rawValue.hasSuffix(".toggleSidebar")
    }
}
#endif

/// The shared playback pill (UI spec §3.1/§3.2): `.tabViewBottomAccessory` on
/// iOS 26 — Music's own bottom accessory — with a material `safeAreaInset`
/// fallback below that floor. Same view, mounted per platform.
///
/// The accessory is tab-level, so it is unaffected by iPad sidebar
/// collapse/expand; inset mounting broke that and overlapped the tab bar.
struct PlaybackPillMount: ViewModifier {
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The keyboard covers the tab bar, and the accessory with it, so while it
    /// is up the iPhone's pill rides on top of it instead (the iPad's per-tab
    /// inset does that on its own).
    @State private var keyboardUp = false
    /// The area the keyboard-up pill floats in, as reported by the probe.
    @State private var searchProbeAreaSize: CGSize = .zero
    /// The focused native search field's frame in that area's coordinate space.
    @State private var focusedSearchFieldFrame: CGRect?
    /// The pill's measured height, seeded with its resting height so the first
    /// frame after the keyboard appears is already placed correctly.
    @State private var keyboardPillHeight: CGFloat = 56
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        if sizeClass == .regular {
            // An iPad mounts per tab (iPadPlaybackChrome), on every version.
            // Since the sidebar became IPadSidebar's push column, the TabView
            // is `.tabBarOnly`, and the system bottom accessory draws its own
            // glass bar across the whole content width — framing the pill
            // inside it only centred the controls in a full-width bar. The
            // per-tab inset sits in the content column, so it reflows with
            // the sidebar and keeps Music's 620 pt width.
            content
        } else if #available(iOS 26.0, *) {
            // iPhone from 26: Music's own bottom accessory, full width. A scroll
            // down minimizes the tab bar and the pill drops into it, between
            // the selected tab and Search.
            accessory(content.tabBarMinimizeBehavior(.onScrollDown))
                .overlay(alignment: .bottom) { keyboardPill }
                .overlay {
                    // Fills the same area as the pill overlay, so the field
                    // frame it reports shares the pill's coordinate space.
                    NativeSearchFieldProbe { areaSize, fieldFrame in
                        if searchProbeAreaSize != areaSize {
                            searchProbeAreaSize = areaSize
                        }
                        if focusedSearchFieldFrame != fieldFrame {
                            withAnimation(.smooth(duration: 0.25)) {
                                focusedSearchFieldFrame = fieldFrame
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                    withAnimation(.smooth(duration: 0.25)) { keyboardUp = true }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                    withAnimation(.smooth(duration: 0.25)) {
                        keyboardUp = false
                        focusedSearchFieldFrame = nil
                    }
                }
        } else {
            fallbackMount(content)
        }
        #else
        // macOS mounts the pill on the detail column (`macSplit`), so it
        // floats over the content rather than across the sidebar.
        content
        #endif
    }

    #if os(iOS)
    /// Where the keyboard-up pill goes relative to the focused native search
    /// field. Both frames are measured in the probe's coordinate space — the
    /// same space the pill overlay lays out in — so a field anchored at the
    /// top never moves the pill, a field anchored at the bottom gets the pill
    /// stacked above it when there is room, and only a collision with no room
    /// above stands the pill down.
    private var keyboardPillPlacement: KeyboardPillPlacement {
        KeyboardPillPlacement.resolve(
            pillFrame: CGRect(
                x: 10,
                y: searchProbeAreaSize.height - 8 - keyboardPillHeight,
                width: max(searchProbeAreaSize.width - 20, 0),
                height: keyboardPillHeight
            ),
            searchFieldFrame: keyboardUp ? focusedSearchFieldFrame : nil,
            areaFrame: CGRect(origin: .zero, size: searchProbeAreaSize)
        )
    }

    private var keyboardPillLift: CGFloat {
        guard case .stacked(let lift) = keyboardPillPlacement else { return 0 }
        return lift
    }

    private var keyboardPillSuppressed: Bool {
        guard case .suppressed = keyboardPillPlacement else { return false }
        return true
    }

    /// The pill floating above the keyboard, stacked above a bottom-anchored
    /// search field when one collides with its resting spot.
    @ViewBuilder
    private var keyboardPill: some View {
        if keyboardUp, !keyboardPillSuppressed {
            PlaybackPill()
                // The accessory's glass is the tab bar's; out here the pill
                // would otherwise have none.
                .chromeGlass(in: Capsule())
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    guard height > 0, height != keyboardPillHeight else { return }
                    keyboardPillHeight = height
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8 + keyboardPillLift)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.smooth(duration: 0.25), value: keyboardPillLift)

        }
    }

    /// The bottom accessory, stood down from 26.1 while the pill rides the
    /// keyboard, so there is only ever one pill (and one zoom source for Now
    /// Playing). On 26.0 the covered one stays mounted.
    @available(iOS 26.0, *)
    @ViewBuilder
    private func accessory(_ content: some View) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: !keyboardUp) {
                PlaybackAccessory()
            }
        } else {
            content.tabViewBottomAccessory {
                PlaybackAccessory()
            }
        }
    }

    private func fallbackMount(_ content: Content) -> some View {
        content.safeAreaInset(edge: .bottom) {
            PlaybackPill()
                // Clamped to 720pt so it centers elegantly on iPad while taking
                // natural width on iPhone.
                .frame(maxWidth: 720)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity)
        }
    }
    #endif
}

#if os(iOS)
/// Reports the frame of the native `.searchable` field that holds the
/// keyboard, measured in the probe's own coordinate space.
///
/// The keyboard-up pill floats at the bottom of its area; whether that
/// collides with the search field depends on where the system actually
/// anchored the field — top on some devices and configurations, bottom on
/// others — so the mount measures it instead of assuming. The probe fills the
/// same area as the pill overlay, which puts both in one coordinate space. It
/// draws nothing and takes no touches, and it reports nil whenever the
/// keyboard belongs to some other field, so nothing changes for anyone not
/// typing in a search field.
private struct NativeSearchFieldProbe: UIViewRepresentable {
    /// `areaSize` is the probe's bounds size; `fieldFrame` is the focused
    /// search field's frame in the probe's coordinate space, nil when no
    /// search field holds the keyboard.
    var onUpdate: (CGSize, CGRect?) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        view.onUpdate = onUpdate
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onUpdate = onUpdate
        // SwiftUI re-invokes this on every state change (playback ticks
        // included); re-measuring each time would walk the window hierarchy
        // and re-report identical values for nothing. Only recompute when
        // the keyboard is up or the probe's size actually moved.
        guard uiView.needsRecompute else { return }
        DispatchQueue.main.async { [weak uiView] in uiView?.recompute() }
    }

    final class ProbeView: UIView {
        var onUpdate: ((CGSize, CGRect?) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var keyboardShown = false
        private var lastReportedSize: CGSize?
        private var lastReportedField: CGRect?
        private var hasReported = false
        private var lastWalk = Date.distantPast

        /// Whether a SwiftUI view update should re-measure: only while the
        /// keyboard is up (the field rides with it, independently of the
        /// probe) or when the probe's size moved since the last report.
        var needsRecompute: Bool {
            keyboardShown || bounds.size != lastReportedSize
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isOpaque = false
            backgroundColor = .clear
            for name in [
                UIResponder.keyboardWillShowNotification,
                UIResponder.keyboardDidShowNotification,
                UIResponder.keyboardWillHideNotification,
                UIResponder.keyboardDidHideNotification,
            ] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    self.keyboardShown = name == UIResponder.keyboardWillShowNotification
                        || name == UIResponder.keyboardDidShowNotification
                    self.recompute()
                    // The field rides up with the keyboard; re-measure as it
                    // settles so the pill tracks the real placement.
                    for delay in [0.05, 0.15, 0.3, 0.5] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                            self?.recompute()
                        }
                    }
                })
            }
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            recompute()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // Walking the window's hierarchy on every layout pass while the
            // keyboard is down would tax every scroll frame for nothing.
            guard keyboardShown else {
                reportSizeIfChanged()
                return
            }
            // Throttle the walk during the keyboard's own layout churn.
            guard Date().timeIntervalSince(lastWalk) > 0.05 else { return }
            recompute()
        }

        func recompute() {
            lastWalk = Date()
            guard let onUpdate else { return }
            let size = bounds.size
            let field = keyboardShown ? Self.focusedSearchFieldFrame(relativeTo: self) : nil
            // Keyboard-settle timers and view updates re-enter here constantly;
            // skip the report when the measurement is unchanged so listeners
            // are not re-invalidated with identical values.
            if hasReported, size == lastReportedSize, field == lastReportedField { return }
            hasReported = true
            lastReportedSize = size
            lastReportedField = field
            DispatchQueue.main.async { onUpdate(size, field) }
        }

        private func reportSizeIfChanged() {
            guard let onUpdate, bounds.size != lastReportedSize else { return }
            let size = bounds.size
            hasReported = true
            lastReportedSize = size
            lastReportedField = nil
            DispatchQueue.main.async { onUpdate(size, nil) }
        }

        /// The `.searchable` field currently holding the keyboard, as a frame
        /// in `probe`'s coordinate space — nil when the keyboard belongs to
        /// some other field or window, or to nothing.
        private static func focusedSearchFieldFrame(relativeTo probe: UIView) -> CGRect? {
            guard let window = probe.window,
                  let field = findFocusedSearchField(in: window),
                  field.window === window,
                  !field.isHidden,
                  field.alpha > 0.01
            else {
                return nil
            }
            return field.convert(field.bounds, to: probe)
        }

        private static func findFocusedSearchField(in view: UIView) -> UISearchTextField? {
            if let field = view as? UISearchTextField, field.isFirstResponder {
                return field
            }
            for subview in view.subviews {
                if let found = findFocusedSearchField(in: subview) {
                    return found
                }
            }
            return nil
        }
    }
}
#endif

#if os(iOS)
/// The pill in the iPhone's bottom accessory, told whether the minimized tab
/// bar has it inline.
@available(iOS 26.0, *)
private struct PlaybackAccessory: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        PlaybackPill(inline: placement == .inline)
    }
}

/// iPad per-tab pill mount. Lives inside the detail column so sidebar
/// collapse/expand reflows it and it stays centered on the main view. Content-sized at 620pt like Music's
/// compact pill instead of the full-width stretch of the tab-level
/// accessory container. No-op on iPhone, which mounts once at the TabView.
struct iPadPlaybackChrome: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(AppModel.self) private var appModel

    func body(content: Content) -> some View {
        pill(content)
            .background { if sizeClass == .regular { SidebarSelectionGuardInstaller() } }
            // The search pill takes the tab bar's place while it is open.
            .toolbar(appModel.iPadSearchExpanded ? .hidden : .automatic, for: .tabBar)
    }

    @ViewBuilder
    private func pill(_ content: Content) -> some View {
        // Every iOS version: the system bottom accessory spans the whole
        // content width on iPad (see PlaybackPillMount).
        if sizeClass == .regular {
            content.safeAreaInset(edge: .bottom) {
                PlaybackPill()
                    .frame(maxWidth: 620)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity)
            }
        } else {
            content
        }
    }
}
#endif

#if os(iOS)
struct NowPlayingTakeover: ViewModifier {
    @Binding var isPresented: Bool
    var zoomNamespace: Namespace.ID

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $isPresented) {
            PlayerNavigationStack()
                .background(ArtworkDockObserver {
                    var atOnce = Transaction()
                    atOnce.disablesAnimations = true
                    withTransaction(atOnce) { isPresented = false }
                })
                .navigationTransition(.zoom(sourceID: NowPlayingZoom.sourceID, in: zoomNamespace))
        }
    }
}

/// The player as the root of its own stack, so an artist or album opened from
/// it is pushed over it and the system back button returns to it.
private struct PlayerNavigationStack: View {
    @Environment(AppModel.self) private var appModel

    var body: some View {
        @Bindable var appModel = appModel
        NavigationStack(path: $appModel.playerPath) {
            NowPlayingView()
                .songInfoSheetHost(active: !appModel.playerQueueSheet)
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: PushRoute.self) { route in
                    // Links on these pages push onto the same path, so a page
                    // opened from a page keeps its place under the next one.
                    route.make().environment(\.inBrowseStack, true)
                }
        }
        // On the stack, so pages pushed over the player can raise it too.
        .playlistPickerHost(active: !appModel.playerQueueSheet)
        .toastHost(edge: .top)
    }
}

enum NowPlayingZoom {
    static let sourceID = "now-playing"
}

private struct NowPlayingZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var nowPlayingZoomNamespace: Namespace.ID? {
        get { self[NowPlayingZoomNamespaceKey.self] }
        set { self[NowPlayingZoomNamespaceKey.self] = newValue }
    }
}
#endif

/// What the root does when playback changes. A view of its own, so that a new
/// song does not rebuild the whole shell and its sidebar.
private struct PlaybackWatcher: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(ToastCenter.self) private var toast
    private let modelStore = AutomixModelStore.shared

    var body: some View {
        Color.clear
            .onChange(of: controller.current?.videoId) { _, id in
                // A shelf video can end while the full player is dismissed.
                if VideoPlayback.shared.hasShelfRequest { VideoPlayback.shared.setTrack(id) }
            }
            .onChange(of: controller.lastError) { _, message in
                guard let message, !message.isEmpty else { return }
                toast.show(message, kind: .failure)
            }
            .onChange(of: modelStore.autoUpdateNotice) { _, notice in
                guard let notice else { return }
                switch notice {
                case .updating(let count):
                    let message = count == 1
                        ? String(localized: "Updating Automix model for lower memory…")
                        : String(localized: "Updating Automix models for lower memory…")
                    toast.show(message, kind: .info)
                case .completed(let freed):
                    let message = freed > 0
                        ? String(localized: "Automix models updated · Cleared \(AutomixModelStore.bytes(freed)) of old files")
                        : String(localized: "Automix models updated")
                    toast.show(message, kind: .success)
                    modelStore.clearAutoUpdateNotice()
                }
            }
    }
}
