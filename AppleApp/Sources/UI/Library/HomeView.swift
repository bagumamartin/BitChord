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
                    if !appModel.nowPlayingPresented && Calendar.current.component(.month, from: Date()) >= 11 {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                appModel.replayPresented = true
                            } label: {
                                Text("Replay \(String(Calendar.current.component(.year, from: Date())))")
                                    .font(.caption.bold())
                            }
                        }
                    }
                    #if os(iOS)
                    // Upstream FrostedTopBar's root-page leading BitChord logo.
                    TopBarLeadingItems()
                    ToolbarItem(placement: .topBarTrailing) {
                        CustomizeHomeButton(isPresented: $homeEditorPresented)
                    }
                    ToolbarItem(placement: .topBarTrailing) { TopBarAccountButton() }
                    #elseif os(macOS)
                    // The window's own controls are appended after the page's
                    // items, so this sits ahead of them in the titlebar. Hidden
                    // while the player covers the page, as Search's items are.
                    if !appModel.nowPlayingPresented {
                        ToolbarItem(id: "bitchord.home.customize", placement: .primaryAction) {
                            CustomizeHomeButton(isPresented: $homeEditorPresented)
                        }
                    }
                    #endif
                }
                .sheet(isPresented: $homeEditorPresented) {
                    HomeLayoutEditorSheet(
                        naturalSections: editorNaturalSections,
                        isPresented: $homeEditorPresented
                    )
                }
                .refreshable {
                    if chipState.selected != nil { await chipState.refresh() }
                    else { await loadFeed(force: true) }
                }
                .onChange(of: auth.sessionEpoch) { chipState.clear() }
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
            showsFindYourMood: true
        )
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
                    LazyVStack(alignment: .leading, spacing: 28) {
                        if !auth.signedIn {
                            SignInBanner { auth.loginPresented = true }
                        }
                        HomeFeedContent(
                            feedID: feed.requestID,
                            shelves: shelves,
                            topPicks: TopPicksStore.shared.picks,
                            topPicksLoading: TopPicksStore.shared.isLoading,
                            listenerName: listenerName,
                            recap: feed.recap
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

private enum RecentShelfLayout {
    static let columnSpacing: CGFloat = 12

    static func columnWidth(viewportWidth: CGFloat) -> CGFloat {
        min(viewportWidth * 0.88, 400)
    }

    static func placeholderCount(availableWidth: CGFloat, itemWidth: CGFloat, spacing: CGFloat) -> Int {
        max(1, Int(ceil((availableWidth + spacing) / (itemWidth + spacing))))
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
    @State private var viewType = PlatformSettings.shared.getString(
        key: "home_recents_view_type", default: "LIST"
    )
    @State private var width: CGFloat = 0

    private var isList: Bool { viewType.uppercased() != "GRID" }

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

            VStack(alignment: .leading, spacing: 28) {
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
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                SkeletonBlock(height: 22, cornerRadius: 6).frame(width: 130)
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

    /// Recents: matches the saved list/grid layout so the shelf lands where
    /// the real one will, in the listener's chosen view type.
    private var recentsPlaceholder: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                RecentsSkeletonBlock(height: 22, cornerRadius: 6).frame(width: 112)
                Spacer(minLength: 8)
                RecentsSkeletonBlock(height: 32, cornerRadius: 16).frame(width: 32)
            }
            if isList {
                GeometryReader { geometry in
                    let columnWidth = RecentShelfLayout.columnWidth(viewportWidth: geometry.size.width + 48)
                    let count = RecentShelfLayout.placeholderCount(
                        availableWidth: geometry.size.width, itemWidth: columnWidth,
                        spacing: RecentShelfLayout.columnSpacing
                    )
                    HStack(alignment: .top, spacing: RecentShelfLayout.columnSpacing) {
                        ForEach(0..<count, id: \.self) { _ in
                            VStack(spacing: 0) {
                                ForEach(0..<4, id: \.self) { index in
                                    HStack(spacing: 12) {
                                        RecentsSkeletonBlock(height: 48, cornerRadius: 7).frame(width: 48)
                                        VStack(alignment: .leading, spacing: 7) {
                                            RecentsSkeletonBlock(height: 14, cornerRadius: 4)
                                                .frame(width: [150.0, 112.0, 134.0, 96.0][index])
                                            RecentsSkeletonBlock(height: 12, cornerRadius: 4)
                                                .frame(width: [92.0, 122.0, 78.0, 106.0][index])
                                        }
                                        Spacer(minLength: 4)
                                        RecentsSkeletonBlock(height: 20, cornerRadius: 10).frame(width: 20)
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
            } else {
                GeometryReader { geometry in
                    let count = RecentShelfLayout.placeholderCount(
                        availableWidth: geometry.size.width, itemWidth: 160, spacing: 14
                    )
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(0..<count, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 8) {
                                RecentsSkeletonBlock(height: 160, cornerRadius: 10).frame(width: 160)
                                RecentsSkeletonBlock(height: 14, cornerRadius: 4).frame(width: 118)
                                RecentsSkeletonBlock(height: 12, cornerRadius: 4).frame(width: 82)
                            }
                        }
                    }
                    .frame(width: geometry.size.width, alignment: .leading)
                    .clipped()
                }
                .frame(height: 202)
            }
        }
        .accessibilityHidden(true)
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
    private func listShelfPlaceholder(titleWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SkeletonBlock(height: 22, cornerRadius: 6).frame(width: titleWidth)
            GeometryReader { geometry in
                let columnWidth = ShelfCarousel.trackColumnWidth(viewportWidth: geometry.size.width + 48)
                let count = RecentShelfLayout.placeholderCount(
                    availableWidth: geometry.size.width,
                    itemWidth: columnWidth,
                    spacing: 12
                )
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
        return VStack(alignment: .leading, spacing: 10) {
            SkeletonBlock(height: 22, cornerRadius: 6).frame(width: titleWidth)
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

/// The Recents placeholder uses the same moving highlight sweep as upstream's
/// shimmer blocks, while respecting the listener's Reduce Motion setting.
private struct RecentsSkeletonBlock: View {
    let height: CGFloat
    var cornerRadius: CGFloat = 6
    @State private var sweep = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.quaternary)
                if !reduceMotion {
                    LinearGradient(
                        colors: [.clear, .white.opacity(0.22), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: geometry.size.width * 0.55)
                    // Scoped to the sweep's own offset, so a block resized by
                    // its layout snaps rather than bouncing with the shimmer.
                    .animation(.linear(duration: 1.4).repeatForever(autoreverses: false)) {
                        $0.offset(x: sweep ? geometry.size.width : -geometry.size.width * 0.55)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .frame(height: height)
        .onAppear { sweep = true }
        .accessibilityHidden(true)
    }
}

/// Upstream's `RecentShelf`: the first Home shelf when titled "Recents".
/// LIST mode is a horizontal rail of two columns × four track rows;
/// GRID mode is the ordinary card carousel. The choice persists in
/// `home_recents_view_type` like upstream's `homeRecentsViewType`.
struct RecentShelf: View {
    let shelf: FeedShelf
    @Environment(PlaybackController.self) private var controller

    /// LIST or GRID, persisted. Read off `PlatformSettings` rather than
    /// `@AppStorage` so the value is the same store the Android side reads.
    @State private var viewType: String = PlatformSettings.shared.getString(
        key: "home_recents_view_type", default: "LIST"
    )
    /// The grid row's own width, measured — the hero tile's height hangs off
    /// it, and a GeometryReader cannot supply that: its ideal height is ten
    /// points, and the heroes drew straight through the shelf below.
    @State private var gridWidth: CGFloat = 0

    private var isList: Bool { viewType.uppercased() != "GRID" }

    /// Upstream's hero width: 70% of the row, capped at 320.
    private var heroSide: CGFloat {
        guard gridWidth > 0 else { return 240 }
        return min(gridWidth * 0.70, 320)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recents").font(.title2.weight(.bold)).lineLimit(1)
                    if let subtitle = shelf.subtitle, !subtitle.isEmpty {
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    viewType = isList ? "GRID" : "LIST"
                    PlatformSettings.shared.putString(key: "home_recents_view_type", value: viewType)
                } label: {
                    Image(isList ? .bchGridView : .bchListView)
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(.secondary)
                        .frame(width: 19, height: 19)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .help(isList ? "Switch to grid view" : "Switch to list view")
                .accessibilityLabel(isList ? "Switch to grid view" : "Switch to list view")
            }
            if isList {
                GeometryReader { geometry in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(Array(shelf.items.chunked(4).enumerated()), id: \.offset) { _, column in
                                VStack(spacing: 0) {
                                    ForEach(column) { card in
                                        RecentTrackRow(card: card)
                                    }
                                }
                                // Upstream's trackColumnWidth is 88% of the
                                // viewport, capped at 400 points.
                                .frame(width: RecentShelfLayout.columnWidth(viewportWidth: geometry.size.width), alignment: .leading)
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 2)
                    }
                }
                .frame(height: 4 * 56 + 4)
                .padding(.horizontal, -24)
            } else {
                // Upstream's Recents GRID mode is the hero treatment: the
                // same 0.92-ratio scrim-caption tiles as Home's first shelf.
                // The row's height is the tile's height, nothing extra — the
                // caption is inside the tile.
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(shelf.items) { card in
                            HeroCard(card: card, preferTrack: true, side: heroSide)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: heroSide * 0.92 + 4)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
            }
        }
    }
}

/// One recent track: 48pt sleeve, title/artist, overflow menu. Matches
/// upstream's `RecentTrackRow` (artwork + two lines + more button), with the
/// now-playing accent the other shelf cards carry.
private struct RecentTrackRow: View {
    let card: ShelfCard
    @Environment(PlaybackController.self) private var controller

    /// Whether this row is the track loaded in the player right now.
    private var isCurrentTrack: Bool {
        guard let videoId = card.videoId, !videoId.isEmpty else { return false }
        return controller.current?.id == videoId
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                if let videoId = card.videoId, !videoId.isEmpty {
                    controller.playRadio(QueueEntry.youtube(
                        videoId: videoId, title: card.title, artist: card.subtitle ?? "",
                        thumbnailUrl: card.thumbnailUrl, isExplicit: card.isExplicit
                    ), context: "Recents")
                }
            } label: {
                HStack(spacing: 12) {
                    ArtworkView(url: card.thumbnailUrl, data: nil, side: 48)
                        .clipShape(.rect(cornerRadius: 7, style: .continuous))
                        .modifier(NowPlayingCardAccent(
                            isCurrent: isCurrentTrack,
                            isPlaying: controller.isPlaying
                        ))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(card.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(isCurrentTrack ? Theme.accent : .primary)
                                .lineLimit(1)
                            if card.isExplicit == true {
                                ExplicitMark(color: .secondary, size: 12)
                            }
                        }
                        if let subtitle = card.subtitle, !subtitle.isEmpty {
                            Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .shelfCardContextMenu(card)

            Menu { ShelfCardActionButtons(card: card) } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            }
            #if os(macOS)
            // Without this the Mac draws a boxed pop-up button with a chevron.
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            #endif
            .tint(.gray)
            .accessibilityLabel("More actions for \(card.title)")
        }
        .padding(.vertical, 4)
    }
}

private extension Array {
    /// Splits into consecutive runs of `size`, like Kotlin's `chunked`.
    func chunked(_ size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        var out: [[Element]] = []
        var index = startIndex
        while index < endIndex {
            let end = self.index(index, offsetBy: size, limitedBy: endIndex) ?? endIndex
            out.append(Array(self[index..<end]))
            index = end
        }
        return out
    }
}
