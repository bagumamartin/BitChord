import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BitChordShared
import UniformTypeIdentifiers

/// Home tab — upstream's "Play" tab: signed out it leads with the sign-in
/// banner over the anonymous home feed (FEmusic_home + new releases),
/// skeleton while loading, retry on error. Local music lives in Library.
struct HomeView: View {
    @Bindable var feed: FeedLoader
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(ToastCenter.self) private var toast
    @Environment(AppModel.self) private var appModel
    @Environment(\.scenePhase) private var scenePhase
    /// An externally owned scroll position, when the caller survives the view:
    /// the Mac sidebar recreates this view on every row switch, and the feed
    /// is a singleton while the reader's place in it was not (upstream hoists
    /// `homeListState` outside its tab switch for the same reason).
    var scrollPosition: Binding<ScrollPosition>? = nil

    @State private var chipState = HomeChipState()
    @State private var homeEditorPresented = false

    var body: some View {
        PageStack {
            content
                .navigationTitle(greetingTitle)
                .toolbar {
                    #if os(iOS)
                    // Upstream FrostedTopBar's root-page leading BitChord logo.
                    TopBarLeadingItems()
                    if let recap = feed.recap, let entry = RecapStore.fresh(in: recap) {
                        RecapBadgeToolbarItem(entry: entry, page: recap)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        CustomizeHomeButton(isPresented: $homeEditorPresented)
                    }
                    ToolbarItem(placement: .topBarTrailing) { TopBarAccountButton() }
                    #elseif os(macOS)
                    // The window's own controls are appended after the page's
                    // items, so this sits ahead of them in the titlebar. Hidden
                    // while the player covers the page, as Search's items are.
                    if !appModel.nowPlayingPresented {
                        if let recap = feed.recap, let entry = RecapStore.fresh(in: recap) {
                            RecapBadgeToolbarItem(entry: entry, page: recap)
                        }
                        ToolbarItem(id: "bitchord.home.customize", placement: .primaryAction) {
                            CustomizeHomeButton(isPresented: $homeEditorPresented)
                        }
                        MacWindowControls()
                    }
                    #endif
                }
                .sheet(isPresented: $homeEditorPresented) {
                    HomeLayoutEditorSheet(
                        naturalSections: editorNaturalSections,
                        artwork: editorArtwork,
                        isPresented: $homeEditorPresented
                    )
                }
                .refreshable {
                    if chipState.selected != nil { await chipState.refresh() }
                    else {
                        HomeLocalRowsStore.shared.invalidate()
                        await loadFeed(force: true)
                    }
                }
                .onChange(of: auth.sessionEpoch) {
                    chipState.clear()
                    HomeLocalRowsStore.shared.clear()
                }
                .onChange(of: feed.chips) { _, chips in
                    if let selected = chipState.selected, !chips.contains(selected) { chipState.clear() }
                }
                .task(id: auth.sessionEpoch) { await loadFeed(force: false) }
                .onAppear {
                    // Upstream's onHomeShown refreshes only when a play has
                    // been registered since the feed was fetched, and then
                    // swaps just the Recents shelf in place so nothing else
                    // moves under whoever is reading Home.
                    guard case .loaded = feed.phase,
                          feed.loadedDuringTrackId != controller.current?.id else { return }
                    let trackId = controller.current?.id
                    if auth.signedIn {
                        Task {
                            if await feed.refreshRecents() {
                                feed.noteLoaded(duringTrackId: trackId)
                            }
                        }
                    } else {
                        feed.noteLoaded(duringTrackId: trackId)
                    }
                }
                .onChange(of: feed.refreshError) { _, message in
                    // A refresh that failed over content leaves the content
                    // up, as upstream does — but silently. The toast is the
                    // difference between "nothing happened" and "this feed is
                    // from this morning".
                    if let message { toast.show(message) }
                }
                .onChange(of: appModel.appLanguage) {
                    chipState.clear()
                    Task { await loadFeed(force: true) }
                }
                .onChange(of: scenePhase) { _, phase in
                    // Back from the background: Recents catches up with plays
                    // that happened since, and Top Picks rebuilds when the
                    // hour has turned since the row on screen was built.
                    guard phase == .active, case .loaded(let shelves) = feed.phase else { return }
                    Task {
                        if auth.signedIn, feed.loadedDuringTrackId != controller.current?.id {
                            let trackId = controller.current?.id
                            if await feed.refreshRecents() {
                                feed.noteLoaded(duringTrackId: trackId)
                            }
                        }
                        await loadTopPicks(shelves: shelves, force: false)
                    }
                }
        }
    }

    /// Every Home load goes through here so the loader knows what was playing
    /// when it finished — the staleness mark the onAppear check reads.
    private func loadFeed(force: Bool) async {
        await feed.load(force: force, epoch: auth.sessionEpoch)
        feed.noteLoaded(duringTrackId: controller.current?.id)
        if case .loaded(let shelves) = feed.phase {
            await loadTopPicks(shelves: shelves, force: force)
        }
    }

    /// Top Picks is built from the feed's own shelves and the account's
    /// history; the store paints what it has stored while a rebuild runs, and
    /// only fetches the history when the row is actually stale.
    private func loadTopPicks(shelves: [FeedShelf], force: Bool) async {
        await TopPicksStore.shared.load(
            shelves: shelves,
            history: { (try? await InnertubeFeed.shared.history()) ?? [] },
            force: force,
            epoch: auth.sessionEpoch
        )
    }

    /// The rows the Customize Home sheet lists: the same natural order
    /// HomeFeedContent arranges, so the editor offers exactly what Home draws.
    private var editorNaturalSections: [HomeSectionPref] {
        let shelves: [FeedShelf]
        if case .loaded(let loaded) = feed.phase { shelves = loaded } else { shelves = [] }
        let store = TopPicksStore.shared
        return HomeLayout.naturalSections(
            shelves: shelves,
            showsTopPicks: !store.picks.isEmpty || store.isLoading,
            showsFindYourMood: true,
            localRows: HomeLocalRowsStore.shared.rows
        )
    }

    /// The first cover of each row, for the editor.
    private var editorArtwork: [String: String] {
        let shelves: [FeedShelf]
        if case .loaded(let loaded) = feed.phase { shelves = loaded } else { shelves = [] }
        let rows = HomeLayout.keyedShelves(shelves, recentsTitle: "Recents") + HomeLocalRowsStore.shared.rows
        var covers = Dictionary(
            rows.compactMap { row in row.shelf.items.lazy.compactMap(\.thumbnailUrl).first.map { (row.key, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        covers[HomeLayout.topPicks] = TopPicksStore.shared.picks.lazy.compactMap(\.imageUrl).first
        return covers
    }

    /// The name the listener chose in onboarding, kept on this device only;
    /// nil when they skipped it. Read at appear time, so it follows the clock
    /// across launches rather than ticking mid-session.
    private var listenerName: String? {
        let name = PlatformSettings.shared
            .getString(key: OnboardingView.preferredNameKey, default: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// The page title greets the listener by the preferred name they chose in
    /// onboarding; with no name it stays "Listen Now", upstream's Home title.
    private var greetingTitle: String {
        guard let name = listenerName else { return String(localized: "Listen Now") }
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: return String(localized: "Good morning, \(name)")
        case 12..<17: return String(localized: "Good afternoon, \(name)")
        default: return String(localized: "Good evening, \(name)")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch feed.phase {
        case .loading:
            ScrollView { HomeFeedSkeleton() }
        case .failed(let message):
            EmptyStateView(
                icon: Image(.bchMusicNote),
                title: "Your feed couldn't load",
                subtitle: message,
                buttonTitle: "Retry"
            ) { Task { await feed.load() } }
        case .loaded(let shelves):
            ScrollView {
                if !feed.chips.isEmpty {
                    HomeChipBar(chips: feed.chips, state: chipState).padding(.top, 12)
                }
                if chipState.selected != nil {
                    HomeChipContent(state: chipState)
                } else {
                    LazyVStack(alignment: .leading, spacing: Theme.Metrics.sectionSpacing) {
                        if !auth.signedIn {
                            SignInBanner { auth.loginPresented = true }
                        }
                        HomeFeedContent(
                            feedID: feed.requestID,
                            shelves: shelves,
                            topPicks: TopPicksStore.shared.picks,
                            topPicksLoading: TopPicksStore.shared.isLoading,
                            listenerName: listenerName
                        )
                        // Re-arm at each new page boundary, including after a refresh.
                        if let token = feed.continuation, !token.isEmpty, feed.paginationError == nil {
                            Color.clear
                                .frame(height: 1)
                                .accessibilityHidden(true)
                                .id(token)
                                .onAppear { Task { await feed.loadMore() } }
                        }
                        if feed.loadingMore || feed.loadingShelves {
                            SkeletonShelf(titleWidth: 140, adaptive: true)
                                .accessibilityLabel("Loading more shelves")
                        } else if let message = feed.paginationError {
                            HStack(spacing: 12) {
                                Label("More items couldn't load", systemImage: "exclamationmark.circle")
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 8)
                                Button("Retry") { Task { await feed.loadMore() } }
                            }
                            .font(.subheadline)
                            .padding(14)
                            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                            .accessibilityElement(children: .contain)
                            .accessibilityHint(message)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                }
            }
            .modifier(ExternalScrollPosition(position: scrollPosition))
        }
    }
}

/// The Home loading state mirrors the loaded feed's structure — chip capsules,
/// the sign-in banner, then every section in the editor's arranged order — so
/// content does not jump when the feed arrives. Predicts the rows Home can
/// show before the feed lands: Top Picks, Recents, Find Your Mood, a shelf of
/// each layout (cards, list, video).
private struct HomeFeedSkeleton: View {
    @Environment(AuthController.self) private var auth
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var width: CGFloat = 0

    /// The shelf layouts this skeleton predicts, by section key, so each
    /// placeholder matches the shelf that will land in its place.
    private static let predictedLayouts: [String: String] = [
        HomeLayout.shelfKey(title: "Quick picks"): "LIST",
        HomeLayout.shelfKey(title: "Trending videos"): "VIDEO",
    ]

    /// The key of the shelf Speed Dial is drawn from, when the setting is on.
    /// "Listen again" is the web feed's speed-dial source title.
    private var speedDialKey: String? {
        guard HomePrefs.shared.speedDialEnabled else { return nil }
        return HomeLayout.keyForShelf(title: "Listen again")
    }

    /// The sections to placeholder, in the editor's arranged order. Built from
    /// the rows Home can predict before the feed arrives, then run through the
    /// same arrange pipeline `HomeFeedContent` uses, so placeholders land
    /// where the real rows will and respect the listener's visibility switches.
    private var arrangedSections: [HomeSectionPref] {
        let prefs = HomePrefs.shared
        let predicted: [FeedShelf] = [
            FeedShelf(title: "Recents", items: []),
            FeedShelf(title: "Listen again", items: []),
            FeedShelf(title: "Quick picks", items: [], layout: "LIST"),
            FeedShelf(title: "New releases", items: []),
            FeedShelf(title: "Trending videos", items: [], layout: "VIDEO"),
        ]
        let natural = HomeLayout.naturalSections(
            shelves: predicted,
            showsTopPicks: true,
            showsFindYourMood: true
        )
        return prefs.layout.withSpeedDialLeading(
            prefs.layout.arrange(natural: natural),
            key: speedDialKey
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            chipBarPlaceholder
                .padding(.top, 12)

            VStack(alignment: .leading, spacing: Theme.Metrics.sectionSpacing) {
                if !auth.signedIn {
                    signInBannerPlaceholder
                }
                ForEach(arrangedSections) { section in
                    sectionPlaceholder(for: section)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    // MARK: - Chips

    /// The chip bar's capsules, at the same height, spacing and corner radius
    /// as `HomeChipItem`, so the bar reserves the room the real chips take.
    private var chipBarPlaceholder: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach([64.0, 88.0, 72.0, 96.0, 80.0, 70.0], id: \.self) { w in
                    SkeletonBlock(height: 36, cornerRadius: 18)
                        .frame(width: w)
                }
            }
            .padding(.horizontal, 24)
        }
        .scrollDisabled(true)
        .padding(.bottom, 14)
        .accessibilityHidden(true)
    }

    // MARK: - Sign-in banner

    /// The `SignInBanner`'s shape: a full-width rounded card with an icon, two
    /// text lines, and a trailing button.
    private var signInBannerPlaceholder: some View {
        HStack(spacing: 14) {
            SkeletonBlock(height: 28, cornerRadius: 14).frame(width: 28)
            VStack(alignment: .leading, spacing: 6) {
                SkeletonBlock(height: 16, cornerRadius: 4).frame(width: 180)
                SkeletonBlock(height: 13, cornerRadius: 4).frame(width: 240)
            }
            Spacer(minLength: 12)
            SkeletonBlock(height: 32, cornerRadius: 8).frame(width: 72)
        }
        .padding(16)
        .background(.quaternary.opacity(0.3), in: .rect(cornerRadius: 14, style: .continuous))
        .accessibilityHidden(true)
    }

    // MARK: - Sections

    @ViewBuilder
    private func sectionPlaceholder(for section: HomeSectionPref) -> some View {
        if let speedDialKey, section.key == speedDialKey {
            SpeedDialSkeleton()
        } else {
            switch section.key {
            case HomeLayout.topPicks:
                TopPicksSkeleton()
            case HomeLayout.findYourMood:
                findYourMoodPlaceholder
            case HomeLayout.recents:
                recentsPlaceholder
            default:
                shelfPlaceholder(for: section)
            }
        }
    }

    /// Find Your Mood: a title with a Show-all link, then a row of square
    /// tiles with a caption line under each, at the shelf-card side.
    private var findYourMoodPlaceholder: some View {
        let side = ShelfCarousel.cardSide(width: width, sizeClass: sizeClass)
        return VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            HStack {
                SectionTitleSkeleton(width: 130)
                Spacer(minLength: 8)
                SkeletonBlock(height: 16, cornerRadius: 4).frame(width: 60)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(0..<FindYourMood.coreMoods.count, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 10) {
                            SkeletonBlock(height: side, cornerRadius: 12)
                                .frame(width: side, height: side)
                            SkeletonBlock(height: 14, cornerRadius: 4)
                                .frame(width: side * [0.74, 0.62, 0.8, 0.56, 0.68][index % 5])
                        }
                        .frame(width: side, alignment: .leading)
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollDisabled(true)
            .contentMargins(.horizontal, 24, for: .scrollContent)
            .padding(.horizontal, -24)
        }
        .accessibilityHidden(true)
    }

    /// Recents: its heading and link over columns of four track rows.
    private var recentsPlaceholder: some View {
        listShelfPlaceholder(titleWidth: 112, showsLink: true)
    }

    /// A feed shelf placeholder, in the layout the predicted shelf declares:
    /// LIST draws track-row columns, VIDEO draws widescreen cards, and
    /// anything else draws the square-card carousel.
    @ViewBuilder
    private func shelfPlaceholder(for section: HomeSectionPref) -> some View {
        switch Self.predictedLayouts[section.key] {
        case "LIST":
            listShelfPlaceholder(titleWidth: 110)
        case "VIDEO":
            videoShelfPlaceholder(titleWidth: 140)
        default:
            SkeletonShelf(titleWidth: 140, adaptive: true)
        }
    }

    /// A LIST-layout shelf: columns of four track rows paging sideways, at
    /// the same column width and row height as `ShelfCarousel`'s list pager.
    private func listShelfPlaceholder(titleWidth: CGFloat, showsLink: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            HStack {
                SectionTitleSkeleton(width: titleWidth)
                if showsLink {
                    Spacer(minLength: 8)
                    SkeletonBlock(height: 16, cornerRadius: 4).frame(width: 60)
                }
            }
            GeometryReader { geometry in
                let columnWidth = ShelfCarousel.trackColumnWidth(viewportWidth: geometry.size.width + 48)
                let count = max(1, Int(ceil((geometry.size.width + 12) / (columnWidth + 12))))
                HStack(alignment: .top, spacing: 12) {
                    ForEach(0..<count, id: \.self) { _ in
                        VStack(spacing: 0) {
                            ForEach(0..<4, id: \.self) { index in
                                HStack(spacing: 12) {
                                    SkeletonBlock(height: 48, cornerRadius: 7).frame(width: 48)
                                    VStack(alignment: .leading, spacing: 7) {
                                        SkeletonBlock(height: 14, cornerRadius: 4)
                                            .frame(width: [150.0, 112.0, 134.0, 96.0][index])
                                        SkeletonBlock(height: 12, cornerRadius: 4)
                                            .frame(width: [92.0, 122.0, 78.0, 106.0][index])
                                    }
                                    Spacer(minLength: 4)
                                }
                                .frame(height: 56)
                            }
                        }
                        .frame(width: columnWidth, alignment: .leading)
                    }
                }
                .frame(width: geometry.size.width, alignment: .leading)
                .clipped()
            }
            .frame(height: 4 * 56)
        }
        .accessibilityHidden(true)
    }

    /// A VIDEO-layout shelf: widescreen 16:9 cards with two caption lines,
    /// at the same width ratio `ShelfCarousel` uses for video cards.
    private func videoShelfPlaceholder(titleWidth: CGFloat) -> some View {
        let side = ShelfCarousel.cardSide(width: width, sizeClass: sizeClass)
        let cardWidth = side * (248.0 / 150.0)
        return VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            SectionTitleSkeleton(width: titleWidth)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(0..<4, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 8) {
                            SkeletonBlock(height: cardWidth * 9 / 16, cornerRadius: 10)
                                .frame(width: cardWidth)
                            SkeletonBlock(height: 14, cornerRadius: 4)
                                .frame(width: cardWidth * [0.74, 0.62, 0.8, 0.56][index % 4])
                            SkeletonBlock(height: 12, cornerRadius: 4)
                                .frame(width: cardWidth * [0.5, 0.42, 0.55, 0.38][index % 4])
                        }
                        .frame(width: cardWidth, alignment: .leading)
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollDisabled(true)
            .contentMargins(.horizontal, 24, for: .scrollContent)
            .padding(.horizontal, -24)
        }
        .accessibilityHidden(true)
    }
}

/// Home's history row: the latest plays, four to a column. "Show all" opens
/// the rest of the listening history.
struct RecentShelf: View {
    let shelf: FeedShelf
    var inset: CGFloat = 24

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            FeedSectionHeader(
                title: String(localized: "Recents"),
                subtitle: shelf.subtitle,
                showAll: { RecentsPage(latest: shelf.items) }
            )
            ShelfCarousel(shelf: shelf, preferTrack: true, showsHeader: false, inset: inset)
        }
    }
}

/// The listening history YouTube Music keeps for the account, newest first.
/// Opens on the plays Home already has while the rest loads.
private struct RecentsPage: View {
    let latest: [ShelfCard]
    @State private var history: [ShelfCard] = []
    @State private var loading = false
    @State private var failed = false
    @State private var generation = PageSession.generation()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if failed && !loading {
                    Text("Showing your latest plays. The full history couldn’t load.")
                        .foregroundStyle(.secondary)
                    Button("Retry") { Task { await load(force: true) } }
                }
                ShelfTrackGrid(cards: history.isEmpty ? latest : history, context: String(localized: "Recents"))
                if loading && history.isEmpty { ProgressView() }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 90)
        }
        .navigationTitle("Recents")
        .refreshable { await load(force: true) }
        .task { if history.isEmpty { await load(force: true) } }
    }

    private func load(force: Bool) async {
        guard !loading, generation == PageSession.generation() else { return }
        loading = true
        defer { loading = false }
        do {
            let songs = try await InnertubeFeed.shared.history(force: force)
            guard !Task.isCancelled, generation == PageSession.generation() else { return }
            history = songs.map {
                ShelfCard(
                    title: $0.title, subtitle: $0.artist, thumbnailUrl: $0.thumbnailUrl,
                    videoId: $0.videoId, isExplicit: $0.isExplicit, isVideo: $0.isVideo
                )
            }
            failed = false
        } catch {
            guard !Task.isCancelled, generation == PageSession.generation() else { return }
            AuthController.reportIfSessionExpired(error)
            failed = history.isEmpty
        }
    }
}

