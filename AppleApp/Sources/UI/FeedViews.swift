import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Consistent pointer feedback for cards across the Mac library and feeds.
struct MacCardHoverLift: ViewModifier {
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .onHover { hovering = $0 }
            .scaleEffect(hovering && !reduceMotion ? 1.03 : 1)
            .shadow(color: .black.opacity(hovering ? 0.20 : 0), radius: hovering ? 12 : 0, y: hovering ? 5 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
        #else
        content
        #endif
    }
}

/// Loads one Home/Explore feed off the shared bridge, including signed-in
/// continuation paging (upstream `moreHome`).
@MainActor @Observable
final class FeedLoader {
    enum Source { case home, explore }
    enum Phase { case loading, loaded([FeedShelf]), failed(String) }
    static let home = FeedLoader(.home)
    static let explore = FeedLoader(.explore)
    private(set) var phase: Phase = .loading
    private(set) var chips: [HomeChip] = []
    /// YouTube Music's real "Your Recap" for Home, when the account has one.
    private(set) var recap: RecapPage?
    private(set) var loadingMore = false
    private(set) var refreshError: String?
    private(set) var paginationError: String?
    var hasMore: Bool { continuation?.isEmpty == false }
    /// The track that was playing when this feed last finished loading, kept
    /// by the view that owns the controller. Upstream's `homeStale`: a play
    /// registered since the fetch means the page may be out of date — and
    /// nothing else does, because re-fetching otherwise would rearrange the
    /// page under whoever is reading it.
    private(set) var loadedDuringTrackId: String?
    private(set) var continuation: String?
    private var seenPages = Set<String>()
    private var loadedEpoch: Int?
    private var context: PageContext?
    var loadingShelves: Bool { loadTask != nil }
    private var loadTask: Task<Void, Never>?
    private(set) var requestID = UUID()
    private let source: Source
    private var pageName: String { source == .home ? "home" : "explore" }

    init(_ source: Source) { self.source = source }
    func load() async { await load(force: true, epoch: loadedEpoch) }

    /// Records what was playing when a load finished; see [loadedDuringTrackId].
    func noteLoaded(duringTrackId: String?) {
        loadedDuringTrackId = duringTrackId
    }

    func load(force: Bool, epoch: Int?) async {
        let current = PageSession.capture()
        if let loadTask, context == current { await loadTask.value; return }
        if !force, context == current, loadedEpoch == epoch, case .loaded = phase { return }
        if context != current {
            loadTask?.cancel(); loadTask = nil
            phase = .loading; continuation = nil; chips = []; recap = nil
        }
        context = current
        let id = UUID(); requestID = id
        let task = Task { await self.fetch(epoch: epoch, context: current, id: id) }
        loadTask = task
        await task.value
        if requestID == id { loadTask = nil }
    }

    private func fetch(epoch: Int?, context: PageContext, id: UUID) async {
        seenPages.removeAll()
        loadingMore = false
        refreshError = nil
        paginationError = nil
        continuation = nil
        // Each full fetch builds its own ordered snapshot. Progressive batches
        // update it in place rather than replacing the whole page, so rows
        // already on screen keep their identity and position as supplements
        // arrive; the history shelf is the one intentional prepend.
        var snapshot: [FeedShelf] = []
        var sawRecap = false
        do {
            let started = ContinuousClock.now
            var first = true
            var nextPage: String?
            for try await result in InnertubeFeed.shared.progressive(home: source == .home) {
                guard requestID == id, PageSession.generation() == context.generation, !Task.isCancelled else { return }
                if source == .home { chips = result.chips ?? [] }
                if let recap = result.recap, !recap.isEmpty {
                    self.recap = recap
                    RecapStore.noteSeen(recap)
                    sawRecap = true
                }
                if !result.shelves.isEmpty {
                    mergeProgressive(result.shelves, into: &snapshot)
                    phase = .loaded(snapshot)
                    MemoryRelief.soon(after: 8)
                    Task { await LaunchReadiness.shared.contentAppeared() }
                    if first {
                        PlaybackDebugLog.shared.record("\(pageName) first content: \(started.duration(to: .now))")
                        first = false
                    }
                }
                nextPage = result.continuation
                loadedEpoch = epoch
            }
            guard requestID == id, PageSession.generation() == context.generation else { return }
            continuation = nextPage
            if source == .home && !sawRecap { recap = nil }
            if source == .home {
                // Fetch the fallback mixes independently of Top Picks and of
                // continuation paging; the end-of-feed sentinel drives paging.
                Task { await supplementMixesIfNeeded() }
                // Preload the first continuation page so Home is already long
                // when the listener reaches the bottom, rather than waiting
                // for the sentinel to appear and then fetching. The sentinel
                // still drives subsequent pages; this only warms the first.
                if let token = nextPage, !token.isEmpty {
                    Task { await preloadFirstContinuation(token: token, id: id, context: context) }
                }
            }
        } catch {
            guard requestID == id, PageSession.generation() == context.generation, !Task.isCancelled else { return }
            continuation = nil
            // A refused session is not a load failure the reader can retry: say
            // so once, and let the auth state (and every screen) follow.
            AuthController.reportIfSessionExpired(error)
            if case .loaded = phase { refreshError = error.localizedDescription }
            else { phase = .failed(error.localizedDescription) }
        }
    }

    /// Folds one progressive snapshot into the page under construction.
    ///
    /// Existing rows are kept in place and updated when the snapshot carries
    /// the same row; new rows are appended (except Recents, which leads). Home
    /// also suppresses an overlapping album/playlist shelf the way upstream's
    /// `withoutRepeatsOf` does, while leaving track-only shelves untouched.
    private func mergeProgressive(_ incoming: [FeedShelf], into current: inout [FeedShelf]) {
        let byKey = Dictionary(incoming.map { (key(for: $0), $0) }, uniquingKeysWith: { _, latest in latest })
        var merged: [FeedShelf] = []
        var consumed = Set<String>()
        for shelf in current {
            let shelfKey = key(for: shelf)
            if consumed.contains(shelfKey) { continue }
            if let updated = byKey[shelfKey] {
                consumed.insert(shelfKey)
                merged.append(updated)
            } else {
                merged.append(shelf)
            }
        }
        for shelf in incoming {
            let shelfKey = key(for: shelf)
            guard !consumed.contains(shelfKey) else { continue }
            consumed.insert(shelfKey)
            if source == .home {
                guard ![shelf].withoutRepeats(of: merged).isEmpty else { continue }
                if shelfKey == HomeLayout.recents {
                    merged.insert(shelf, at: 0)
                } else {
                    merged.append(shelf)
                }
            } else {
                merged.append(shelf)
            }
        }
        current = merged
    }

    private func key(for shelf: FeedShelf) -> String {
        guard source == .home else { return shelf.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return HomeLayout.keyForShelf(title: shelf.title) == HomeLayout.recents ? HomeLayout.recents : shelf.id
    }

    private func supplementMixesIfNeeded() async {
        let id = requestID
        // The feed's own mixes shelf is recognised by its RDTMAK browse ids,
        // not by its title — the title is localised and an English match
        // would never fire for a non-English listener, adding a duplicate.
        func hasMixes(_ shelves: [FeedShelf]) -> Bool {
            shelves.contains { shelf in
                shelf.items.contains { item in
                    guard let browseId = item.browseId else { return false }
                    let id = browseId.hasPrefix("VL") ? String(browseId.dropFirst(2)) : browseId
                    return id.hasPrefix("RDTMAK")
                }
            }
        }
        guard source == .home, let context,
              PageSession.generation() == context.generation,
              case .loaded(let current) = phase,
              !hasMixes(current),
              let mixes = try? await InnertubeFeed.shared.madeForYou(),
              requestID == id, PageSession.generation() == context.generation,
              case .loaded(let latest) = phase,
              !hasMixes(latest) else { return }
        let cards = mixes.flatMap(\.items)
        guard !cards.isEmpty else { return }
        let shelf = FeedShelf(title: "Mixed for you", items: cards)
        let added = [shelf].withoutRepeats(of: latest)
        if !added.isEmpty { phase = .loaded(latest + added) }
    }

    /// Preloads the first continuation page in the background, so the feed is
    /// already long when the listener scrolls to the bottom. The sentinel
    /// still drives subsequent pages; this only warms the first one. If the
    /// preload fails or the feed has moved on, it is simply dropped.
    private func preloadFirstContinuation(token: String, id: UUID, context: PageContext) async {
        // Only preload when this is still the current request and nothing has
        // been paged in yet — the sentinel may have beaten us to it.
        guard requestID == id, PageSession.generation() == context.generation,
              continuation == token, !loadingMore else { return }
        await loadMore()
    }

    /// Replaces only the Recents shelf after a play was registered since the
    /// feed loaded, leaving every other row untouched (upstream's
    /// `refreshHomeRecents`). Returns whether a fresh Recents shelf was applied.
    @discardableResult
    func refreshRecents() async -> Bool {
        if let loadTask { await loadTask.value }
        guard source == .home, let context, PageSession.generation() == context.generation,
              case .loaded = phase else { return false }
        let id = requestID
        guard let result = try? await InnertubeFeed.shared.recents(),
              requestID == id, PageSession.generation() == context.generation, !Task.isCancelled,
              let recents = result.shelves.first else { return false }
        guard case .loaded(let latest) = phase else { return false }
        var updated = latest
        if let index = updated.firstIndex(where: { key(for: $0) == HomeLayout.recents }) {
            updated[index] = recents
        } else {
            updated.removeAll { key(for: $0) == HomeLayout.recents }
            updated.insert(recents, at: 0)
        }
        phase = .loaded(updated)
        return true
    }

    func loadMore() async {
        guard let context, PageSession.generation() == context.generation,
              let token = continuation, !token.isEmpty, !loadingMore else { return }
        let id = requestID
        loadingMore = true
        defer { if requestID == id { loadingMore = false } }
        do {
            let result = source == .home ? try await InnertubeFeed.shared.moreHome(token: token)
                : try await InnertubeFeed.shared.moreExplore(token: token)
            guard requestID == id, PageSession.generation() == context.generation, !Task.isCancelled else { return }
            seenPages.insert(token)
            let nextToken = result.continuation.flatMap { next -> String? in
                guard !next.isEmpty, next != token, !seenPages.contains(next) else { return nil }
                return next
            }
            refreshError = nil
            paginationError = nil
            if case .loaded(let existing) = phase {
                var seen = Set(existing.map { key(for: $0) })
                let candidates = source == .home ? result.shelves.withoutRepeats(of: existing) : result.shelves
                let added = candidates.filter { seen.insert(key(for: $0)).inserted }
                // A page that adds nothing new means the feed has looped back
                // on itself: drop the token so the sentinel cannot spin.
                continuation = added.isEmpty ? nil : nextToken
                if !added.isEmpty { phase = .loaded(existing + added) }
            } else {
                continuation = nextToken
            }
        } catch {
            guard requestID == id, PageSession.generation() == context.generation, !Task.isCancelled else { return }
            AuthController.reportIfSessionExpired(error)
            paginationError = error.localizedDescription
        }
    }
}

// Upstream's `withoutRepeatsOf`: an album/playlist shelf is a repeat when at
// least 60% of the smaller shelf's items share a browse id with a shelf already
// shown. Track-only shelves have no browse ids and are intentionally kept.
private extension Array where Element == FeedShelf {
    func withoutRepeats(of existing: [FeedShelf]) -> [FeedShelf] {
        var shown = existing
        return filter { shelf in
            let keys = Set(shelf.items.compactMap(\.browseId))
            let repeated = !keys.isEmpty && shown.contains { other in
                let otherKeys = Set(other.items.compactMap(\.browseId))
                let shared = otherKeys.filter(keys.contains).count
                return shared > 0 && shared * 5 >= 3 * Swift.min(shelf.items.count, other.items.count)
            }
            if !repeated { shown.append(shelf) }
            return !repeated
        }
    }
}

/// The link at the end of a section's heading, drawn the same everywhere.
struct ShowAllLabel: View {
    var body: some View {
        HStack(spacing: 3) {
            Text("Show all")
            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
        }
        .font(.subheadline)
        .foregroundStyle(.tint)
        .lineLimit(1)
        .fixedSize()
        // A finger-sized target without making the heading any taller.
        .padding(.vertical, 12)
        .padding(.leading, 12)
        .contentShape(.rect)
        .padding(.vertical, -12)
    }
}

/// The heading of every section on Home, Explore, Radio and the detail pages:
/// a title, an optional line under it, and an optional "Show all" link.
struct FeedSectionHeader<Destination: View>: View {
    let title: String
    var subtitle: String? = nil
    /// Opens the rest where the page shows it itself; wins over `showAll`.
    var onShowAll: (() -> Void)? = nil
    /// The page "Show all" pushes, when there is more to see than the row.
    var showAll: (() -> Destination)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title.localizedLabel)
                    .font(Theme.Fonts.sectionTitle)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle.localizedLabel)
                        .font(Theme.Fonts.sectionSubtitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let onShowAll {
                Button(action: onShowAll) { ShowAllLabel() }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show all \(title.localizedLabel)")
            } else if let showAll {
                PushLink(destination: showAll) { ShowAllLabel() }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show all \(title.localizedLabel)")
            }
        }
    }
}

extension FeedSectionHeader where Destination == ShelfCollectionView {
    /// A feed shelf's heading. "Show all" opens the shelf's own collection, or
    /// every card it carries when the feed names no collection for it.
    init(title: String, subtitle: String? = nil, shelf: FeedShelf, onShowAll: (() -> Void)? = nil) {
        self.init(
            title: title,
            subtitle: subtitle,
            onShowAll: onShowAll,
            showAll: shelf.offersShowAll ? { ShelfCollectionView(shelf: shelf, title: title) } : nil
        )
    }
}

/// Track rows down a page, in as many columns as it has room for.
struct ShelfTrackGrid: View {
    let cards: [ShelfCard]
    var context: String? = nil

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 24)], spacing: 0) {
            ForEach(cards) { ShelfTrackRow(card: $0, context: context) }
        }
    }
}

/// The loading state of a section's heading: a bar on a line as tall as the
/// real one, so the content below does not move when it lands.
struct SectionTitleSkeleton: View {
    let width: CGFloat

    var body: some View {
        Text(verbatim: " ")
            .font(Theme.Fonts.sectionTitle)
            .hidden()
            .frame(width: width)
            .overlay(alignment: .leading) { SkeletonBlock(height: 20, cornerRadius: 6) }
    }
}

/// Upstream's shelf row, in the layout the feed declares for the shelf —
/// upstream's `ShelfLayout` (HomeScreen.kt's `Shelf` and `RecentShelf`):
///
/// - **LIST** — Listen again, Quick picks, Top songs, Trending: track rows
///   four to a column, paging sideways a column at a time.
/// - **VIDEO** — music video shelves: every card widescreen at 16:9.
/// - **CARDS** (the default, and any layout the feed does not name): square
///   cards in one scrolling row, with a card the feed marks as a music video
///   drawn widescreen among them — the mixed treatment the Android detail
///   page gives an artist's shelf (DetailScreen.kt's `SectionCard`).
///
/// Cards are tappable in every layout — a track card plays immediately, an
/// album/playlist/artist card navigates to its detail page — and every
/// renderer keeps the shared context menu, so playback and navigation behave
/// the same wherever a card is drawn.
struct ShelfCarousel: View {
    let shelf: FeedShelf
    /// The cards to draw, when the caller has already taken some of them for
    /// itself — a promoted "latest release" leaves the rest of its shelf here.
    var items: [ShelfCard]? = nil
    /// Flips which end of a card that has *both* ids wins. See
    /// [ShelfCardView] for why the two orders are not interchangeable.
    var preferTrack: Bool = false
    var onShowAll: (() -> Void)? = nil
    /// False where the caller draws a heading of its own above the row.
    var showsHeader = true
    /// The side padding of the page the shelf sits in; see [ShelfScroller].
    var inset: CGFloat = 24
    @Environment(PlaybackController.self) private var controller
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The shelf's own width, measured: an inspector or a split view narrows it
    /// without changing the window.
    @State private var width: CGFloat = 0

    /// The cards to draw, whichever the caller passed.
    private var cards: [ShelfCard] { items ?? shelf.items }

    /// Upstream's `ShelfLayout`, read off the feed's `layout` string; a shelf
    /// that names none — or names one this port does not know — is CARDS.
    private enum Layout { case cards, list, video }
    private var layout: Layout {
        switch shelf.layout?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "LIST": .list
        case "VIDEO": .video
        default: .cards
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            if showsHeader {
                FeedSectionHeader(
                    title: shelf.title,
                    subtitle: shelf.subtitle,
                    shelf: shelf,
                    onShowAll: onShowAll
                )
            }
            switch layout {
            case .cards: cardRow
            case .list: listPager
            case .video: videoRow
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// CARDS: square sleeves in one run, upstream's `Shelf` row. A card the
    /// feed marks as a music video keeps its neighbours' width but draws its
    /// picture at 16:9, so a mixed shelf stays even.
    private var cardRow: some View {
        ShelfScroller(inset: inset) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(cards) { card in
                    if card.isVideo == true {
                        ShelfVideoCard(card: card, preferTrack: preferTrack, width: cardSide)
                    } else {
                        ShelfCardView(card: card, artworkSide: cardSide, preferTrack: preferTrack)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    /// VIDEO: every card widescreen, upstream's `VideoShelfCard` row — a shelf
    /// the feed declares as videos draws them all at 16:9, even a card the
    /// feed did not mark as one.
    private var videoRow: some View {
        ShelfScroller(inset: inset) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(cards) { card in
                    ShelfVideoCard(card: card, preferTrack: true, width: cardSide * Self.videoCardWidthRatio, videoShelf: shelf.title)
                }
            }
            .padding(.vertical, 2)
        }
    }

    /// LIST: track rows four to a column, the columns paging sideways —
    /// upstream's `RecentShelf`, which draws Listen again, Quick picks,
    /// Trending and an artist's Top songs the same way. The pager bleeds to
    /// the window's edges and back in by `inset`, as `ShelfScroller` does, and
    /// each column takes 88% of the row so the next page peeks in past it.
    private var listPager: some View {
        let columns = cards.chunked(Self.tracksPerColumn)
        let rows = max(1, columns.map(\.count).max() ?? 0)
        return GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Self.columnSpacing) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                        VStack(spacing: 0) {
                            ForEach(column) { card in
                                ShelfTrackRow(card: card, preferTrack: preferTrack, context: shelf.title)
                            }
                        }
                        .frame(width: Self.trackColumnWidth(viewportWidth: geometry.size.width), alignment: .leading)
                    }
                }
                .padding(.horizontal, inset)
                .padding(.vertical, 2)
            }
        }
        // One row is 48pt of sleeve plus 4pt above and below; the frame keeps
        // the GeometryReader from claiming the page's whole height.
        .frame(height: CGFloat(rows * Self.trackRowHeight) + 4)
        .padding(.horizontal, -inset)
    }

    /// A wide shelf shows four sleeves across, sized to the room it has rather
    /// than staying phone-sized. The sleeve *is* the card's width, so it is
    /// computed here instead of framing a fixed sleeve into a narrower slot,
    /// which is what let artwork spill over its neighbour.
    private var cardSide: CGFloat { Self.cardSide(width: width, sizeClass: sizeClass) }

    /// Shared with the loading skeletons, so a placeholder card is the size
    /// the real one will be.
    static func cardSide(width: CGFloat, sizeClass: UserInterfaceSizeClass?) -> CGFloat {
        guard sizeClass == .regular, width > 0 else { return Theme.Metrics.shelfCard }
        let quarter = (width - 3 * 14) / 4
        return min(240, max(Theme.Metrics.shelfCard, quarter.rounded(.down)))
    }

    /// Upstream's `RECENT_TRACKS_PER_COLUMN`: the rows in one LIST page.
    private static let tracksPerColumn = 4
    /// Upstream's `CompactTrackRow` height: 48pt of sleeve, 4pt above and below.
    private static let trackRowHeight = 56
    /// The air between LIST pages — upstream's `Arrangement.spacedBy(12.dp)`.
    private static let columnSpacing: CGFloat = 12
    /// Upstream's `VIDEO_CARD_WIDTH` over `SHELF_CARD_WIDTH` (248/150): how
    /// much wider a VIDEO shelf's widescreen card is than a square one. Scaled
    /// to whatever side the square cards got, its picture stands about as tall
    /// as theirs, as upstream's does.
    private static let videoCardWidthRatio: CGFloat = 248.0 / 150.0

    /// Upstream's `trackColumnWidth`: 88% of the row so the next page peeks in
    /// past it, capped at 400 so a tablet's columns stay near a phone's width.
    static func trackColumnWidth(viewportWidth: CGFloat) -> CGFloat {
        min(viewportWidth * 0.88, 400)
    }
}

/// A loading library grid, built with the same adaptive columns and
/// `ShelfCardView` cell size the loaded grids use, under an optional section
/// title, so the cards land where their placeholders were.
struct SkeletonGrid: View {
    var showsTitle = false
    var count = 18

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            if showsTitle {
                SectionTitleSkeleton(width: 140)
                    .padding(.horizontal, 24)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 180), spacing: 16)], spacing: 20) {
                ForEach(0..<count, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBlock(height: Theme.Metrics.shelfCard, cornerRadius: 12)
                        SkeletonBlock(height: 14, cornerRadius: 4)
                            .frame(width: Theme.Metrics.shelfCard * [0.74, 0.62, 0.8, 0.56][index % 4])
                        SkeletonBlock(height: 12, cornerRadius: 4)
                            .frame(width: Theme.Metrics.shelfCard * [0.5, 0.42, 0.55, 0.38][index % 4])
                    }
                    .frame(width: Theme.Metrics.shelfCard, alignment: .leading)
                }
            }
            .padding(.horizontal, 24)
        }
        .padding(.vertical, 20)
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}

private extension View {
    func wrappedInStillScroller(inset: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) { self }
            .scrollDisabled(true)
            .contentMargins(.horizontal, inset, for: .scrollContent)
            .padding(.horizontal, -inset)
    }
}

/// A loading shelf the shape of a `ShelfCarousel`: the same card side for the
/// width it has, and as many cards as it takes to run off the edge, so the
/// page does not change shape when the feed lands.
struct SkeletonShelf: View {
    var titleWidth: CGFloat = 140
    var inset: CGFloat = 24
    /// Home's `ShelfCarousel` widens its cards on a regular-width window; the
    /// library shelves keep `ShelfCardView`'s fixed 160.
    var adaptive = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var width: CGFloat = 0

    var body: some View {
        let side = adaptive
            ? ShelfCarousel.cardSide(width: width, sizeClass: sizeClass)
            : Theme.Metrics.shelfCard
        let count = width > 0 ? Int((width / (side + 14)).rounded(.up)) + 1 : 2
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            SectionTitleSkeleton(width: titleWidth)
            HStack(alignment: .top, spacing: 14) {
                ForEach(0..<count, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBlock(height: side, cornerRadius: 12)
                        SkeletonBlock(height: 14, cornerRadius: 4)
                            .frame(width: side * [0.74, 0.62, 0.8, 0.56][index % 4])
                        SkeletonBlock(height: 12, cornerRadius: 4)
                            .frame(width: side * [0.5, 0.42, 0.55, 0.38][index % 4])
                    }
                    .frame(width: side, alignment: .leading)
                }
            }
            .padding(.vertical, 2)
            // Inside a still scroll view, as `ShelfScroller` is, so the run
            // can overflow to the window edge without widening the shelf.
            .wrappedInStillScroller(inset: inset)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityHidden(true)
    }
}

/// The horizontal run every shelf sits in.
///
/// - **Edge to edge.** The run escapes its parent's side padding and puts it
///   back as a content margin, so cards scroll out to the window edge instead
///   of being sliced off at an invisible line 24 points in.
/// - **Snaps** to a card's leading edge, so a shelf never rests on half a card.
/// - **Pages on hover** (macOS, iPad with a pointer): chevrons at each end
///   move one screenful, the way Music's shelves do. A trackpad swipe still works.
struct ShelfScroller<Content: View>: View {
    var inset: CGFloat = 24
    @ViewBuilder var content: Content

    @State private var position = ScrollPosition(edge: .leading)
    @State private var offset: CGFloat = 0
    @State private var viewport: CGFloat = 0
    @State private var extent: CGFloat = 0
    @State private var hovering = false
    /// Whether the listener has scrolled this row. Until then it stays at its
    /// start while its cards settle to the size the page has room for.
    @State private var scrolled = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content.scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, inset, for: .scrollContent)
        .scrollPosition($position)
        .onScrollGeometryChange(for: [CGFloat].self) { geometry in
            [geometry.contentOffset.x, geometry.containerSize.width, geometry.contentSize.width]
        } action: { _, value in
            let resized = viewport != value[1] || extent != value[2]
            offset = value[0]; viewport = value[1]; extent = value[2]
            if resized, !scrolled { position.scrollTo(edge: .leading) }
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { scrolled = true }
        }
        .padding(.horizontal, -inset)
        .overlay(alignment: .leading) { pager(forward: false) }
        .overlay(alignment: .trailing) { pager(forward: true) }
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private func pager(forward: Bool) -> some View {
        let canPage = forward ? offset + viewport < extent - 1 : offset > -inset + 1
        if hovering, canPage {
            Button {
                scrolled = true
                let page = max(viewport - inset * 3, 120)
                let target = forward
                    ? min(offset + page, extent - viewport)
                    : max(offset - page, -inset)
                withAnimation(.smooth(duration: 0.35)) { position.scrollTo(x: target) }
            } label: {
                Image(systemName: forward ? "chevron.forward" : "chevron.backward")
                    .font(.body.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .background(.regularMaterial, in: .circle)
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .help(forward ? "Next" : "Previous")
            .accessibilityLabel(forward ? "Scroll shelf forward" : "Scroll shelf back")
            .transition(.opacity)
        }
    }
}

/// The tap behaviour every shelf card shares: a track card starts its radio,
/// a collection card opens its detail page — `preferTrack` decides which end
/// of a card carrying both ids wins. The buffering spinner rides on the card
/// that is loading in, wherever that card is drawn.
struct ShelfCardTap<Content: View>: View {
    let card: ShelfCard
    var preferTrack: Bool = false
    /// The shelf's title, handed to the play as its context — upstream passes
    /// the shelf title to `onItemClick` alongside the item. Nil where the
    /// caller has no shelf to name.
    var playContext: String? = nil
    var videoShelf: String? = nil
    @Environment(AppModel.self) private var appModel
    @ViewBuilder var content: Content
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        Group {
            if preferTrack, let videoId = card.videoId, !videoId.isEmpty {
                trackButton(videoId)
            } else if let browseId = card.browseId, !browseId.isEmpty {
                PushLink(destination: DetailView(browseId: browseId, initialTitle: card.title)) {
                    content
                }
                .buttonStyle(.plain)
            } else if let videoId = card.videoId, !videoId.isEmpty {
                trackButton(videoId)
            } else {
                content
            }
        }
    }

    private func trackButton(_ videoId: String) -> some View {
        Button {
            let entry = QueueEntry.youtube(
                videoId: videoId, title: card.title, artist: card.subtitle ?? "",
                thumbnailUrl: card.thumbnailUrl, isExplicit: card.isExplicit
            )
            if let videoShelf {
                controller.playVideoShelfEntry(entry, context: videoShelf, appModel: appModel)
            } else {
                controller.playRadio(entry, context: playContext)
            }
        } label: {
            content
                .overlay(alignment: .topLeading) {
                    if controller.marks.role(videoId) == .buffering {
                        ProgressView()
                            .controlSize(.small)
                            .padding(8)
                    }
                }
        }
        .buttonStyle(.plain)
    }
}

/// The now-playing accent a shelf card shows when this card is the track
/// playing: the bars sit on a black pill at the artwork's foot, upstream's
/// search-badge style, and the caller tints the title. They stand still for a
/// paused track.
struct NowPlayingCardAccent: ViewModifier {
    let isCurrent: Bool
    let isPlaying: Bool

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomLeading) {
                if isCurrent {
                    PlayingBars(color: .white, moving: isPlaying)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.52), in: Capsule())
                        .padding(6)
                }
            }
    }
}

struct ShelfCardView: View {
    let card: ShelfCard
    /// The sleeve's side, and with it the card's width. A carousel on a wide
    /// window passes a larger one; everywhere else this is the phone size.
    var artworkSide: CGFloat = Theme.Metrics.shelfCard
    @Environment(PlaybackController.self) private var controller
    /// Whether the pointer is over the card. A card is a target, not just a
    /// picture, and on the Mac that has to show before the click.
    @State private var hovering = false

    var body: some View {
        ShelfCardTap(card: card, preferTrack: preferTrack) {
            cardContent
        }
    }

    /// Which end of a card carrying *both* a video id and a browse id wins.
    ///
    /// The two orders are not interchangeable, and upstream uses both. The
    /// default is browse-id-first — the card is a shelf of albums and
    /// playlists, and a browse id is what the shelf meant. Where a shelf is a
    /// list of things to *start* rather than to read about — Home's shelves
    /// (MainActivity.kt:3092) and a mood or genre category's playlists — the
    /// caller passes `preferTrack` and the videoId wins.
    var preferTrack: Bool = false

    /// Whether this card's collection is in `pinned_playlists`. Read live so a
    /// pin toggled from a detail page or menu shows without a feed reload.
    private var isPinned: Bool {
        guard let browseId = card.browseId, !browseId.isEmpty else { return false }
        return PlaylistPinning.pinnedIds().contains(browseId)
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                ArtworkView(url: card.thumbnailUrl, data: nil, side: artworkSide)
                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                    .modifier(NowPlayingCardAccent(
                        isCurrent: isCurrentTrack,
                        isPlaying: controller.marks.role(card.videoId) == .playing
                    ))
                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(6)
                        .background(.thinMaterial, in: Circle())
                        .padding(6)
                        .accessibilityLabel("Pinned")
                }
            }
            HStack(spacing: 4) {
                Text(card.title)
                    .font(Theme.Fonts.itemTitle)
                    .foregroundStyle(isCurrentTrack ? Theme.accent : .primary)
                    .lineLimit(1)
                if card.isExplicit == true {
                    ExplicitMark(color: .secondary, size: 11)
                }
            }
            if let subtitle = card.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(Theme.Fonts.itemSubtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: artworkSide, alignment: .leading)
        // The highlight reaches past the card's own bounds so the sleeve and the
        // two lines under it read as one target.
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.06) : .clear)
                .padding(-6)
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .modifier(MacCardHoverLift())
        .shelfCardContextMenu(card)
    }

    /// Whether this card is the track loaded in the player right now.
    private var isCurrentTrack: Bool {
        controller.marks.role(card.videoId) != .idle
    }
}

/// One row of a LIST shelf's four-to-a-column pager: 48pt sleeve, title and
/// subtitle, and the overflow menu — upstream's `CompactTrackRow`. A music
/// video's sleeve is 16:9 at the same height rather than cropped square
/// (upstream's `trackArtSize`), which is how a mixed Listen again or Quick
/// picks page draws its videos among the songs. Tap plays the track or opens
/// a collection card's page, and the row keeps the shared shelf-card menu.
struct ShelfTrackRow: View {
    let card: ShelfCard
    var preferTrack: Bool = true
    /// The shelf's title, handed to the play as its context — upstream passes
    /// the shelf title to `onItemClick` alongside the item.
    var context: String? = nil
    @Environment(PlaybackController.self) private var controller

    /// A music video: its sleeve at 16:9 rather than squared off.
    private var isVideo: Bool { card.isVideo == true }

    /// The sleeve's width: square for a song, 16:9 at the same 48pt height
    /// for a video.
    private var artWidth: CGFloat { isVideo ? 48 * 16 / 9 : 48 }

    /// Whether this row is the track loaded in the player right now.
    private var isCurrentTrack: Bool {
        controller.marks.role(card.videoId) != .idle
    }

    var body: some View {
        HStack(spacing: 8) {
            ShelfCardTap(card: card, preferTrack: preferTrack, playContext: context) {
                HStack(spacing: 12) {
                    ArtworkView(url: card.thumbnailUrl, data: nil, side: 48, fill: isVideo)
                        .frame(width: artWidth, height: 48)
                        .clipShape(.rect(cornerRadius: 7, style: .continuous))
                        .modifier(NowPlayingCardAccent(
                            isCurrent: isCurrentTrack,
                            isPlaying: controller.marks.role(card.videoId) == .playing
                        ))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(card.title)
                                .font(Theme.Fonts.itemTitle)
                                .foregroundStyle(isCurrentTrack ? Theme.accent : .primary)
                                .lineLimit(1)
                            if card.isExplicit == true {
                                ExplicitMark(color: .secondary, size: 12)
                            }
                        }
                        if let subtitle = card.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(Theme.Fonts.itemSubtitle)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }

            LazyMenu { ShelfCardActionButtons(card: card) } label: {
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
        .shelfCardContextMenu(card)
    }
}

/// Upstream's `VideoShelfCard`: a music video drawn at its own 16:9 rather
/// than cropped into a square, the title and credit under it. [width] is the
/// card's width and the picture fills it at 16:9 — a VIDEO shelf passes the
/// wide card upstream uses, a mixed CARDS row passes its square neighbours'
/// width so the row stays even. Tap, now-playing accent and context menu are
/// the shared shelf-card ones.
struct ShelfVideoCard: View {
    let card: ShelfCard
    var preferTrack: Bool = false
    let width: CGFloat
    /// A widescreen card in a mixed shelf keeps normal playback.
    var videoShelf: String? = nil
    @Environment(PlaybackController.self) private var controller
    /// Whether the pointer is over the card; see [ShelfCardView].
    @State private var hovering = false

    /// The picture's height at 16:9.
    private var artHeight: CGFloat { width * 9 / 16 }

    /// Whether this card is the track loaded in the player right now.
    private var isCurrentTrack: Bool {
        controller.marks.role(card.videoId) != .idle
    }

    var body: some View {
        ShelfCardTap(card: card, preferTrack: preferTrack, videoShelf: videoShelf) {
            VStack(alignment: .leading, spacing: 8) {
                ArtworkView(url: card.thumbnailUrl, data: nil, side: width, fill: true)
                    .frame(width: width, height: artHeight)
                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                    .modifier(NowPlayingCardAccent(
                        isCurrent: isCurrentTrack,
                        isPlaying: controller.marks.role(card.videoId) == .playing
                    ))
                HStack(spacing: 4) {
                    Text(card.title)
                        .font(Theme.Fonts.itemTitle)
                        .foregroundStyle(isCurrentTrack ? Theme.accent : .primary)
                        .lineLimit(1)
                    if card.isExplicit == true {
                        ExplicitMark(color: .secondary, size: 11)
                    }
                }
                if let subtitle = card.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Theme.Fonts.itemSubtitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: width, alignment: .leading)
            // The highlight reaches past the card's own bounds so the sleeve
            // and the two lines under it read as one target, as on ShelfCardView.
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.06) : .clear)
                    .padding(-6)
            }
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .modifier(MacCardHoverLift())
        }
        .shelfCardContextMenu(card)
    }
}

/// Attaches an externally owned scroll position when the caller supplies one,
/// so a view that gets recreated — the Mac sidebar rebuilds its detail on
/// every row switch — reopens where the reader left it. Without one the
/// scroll is the view's own business, as on iOS where the TabView keeps every
/// tab alive.
struct ExternalScrollPosition: ViewModifier {
    let position: Binding<ScrollPosition>?

    func body(content: Content) -> some View {
        if let position {
            content.scrollPosition(position)
        } else {
            content
        }
    }
}

/// Navigation destination for detail drill-down from any shelf.
enum BrowseDestination: Hashable, Identifiable {
    case detail(browseId: String, title: String)
    /// Every card of one shelf.
    case shelf(FeedShelf, title: String)

    var id: String {
        switch self {
        case .detail(let browseId, _): browseId
        case .shelf(let shelf, _): shelf.id
        }
    }

    @MainActor @ViewBuilder
    var page: some View {
        switch self {
        case .detail(let browseId, let title): DetailView(browseId: browseId, initialTitle: title)
        case .shelf(let shelf, let title): ShelfCollectionView(shelf: shelf, title: title)
        }
    }
}

/// Upstream's `SignInBanner`. Opens the in-app Google login WebView — never
/// the system browser, which would put the session in Safari instead of here.
struct SignInBanner: View {
    var onSignIn: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "person.crop.circle")
                .font(.title2)
                .foregroundStyle(.secondary)
                .decorative()
            VStack(alignment: .leading, spacing: 2) {
                Text("Sign in to YouTube Music")
                    .font(.headline)
                Text("Personalized recommendations and your library, on every device.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("Sign In", action: onSignIn)
                .buttonStyle(.bordered)
        }
        .padding(16)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 14, style: .continuous))
    }
}

/// Upstream `feedSkeleton()` — shimmer shelves while the feed loads.
struct FeedSkeleton: View {
    /// False where the page already pads its content (the library landing).
    var padded = true

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.sectionSpacing) {
            ForEach(0..<3, id: \.self) { index in
                SkeletonShelf(titleWidth: [140, 110, 160][index])
            }
        }
        .padding(.horizontal, padded ? 24 : 0)
        .padding(.vertical, padded ? 20 : 0)
    }
}

/// Upstream's hero card: the artwork runs the whole tile and the caption is
/// drawn over a black scrim at its foot, rather than sitting under the
/// artwork as a caption row. Nearly square (0.92) with 18pt corners, at
/// min(70% of the shelf's width, 320) — the shape of upstream's
/// `HERO_CARD_RATIO`/`HERO_CARD_WIDTH` and the caption-over-scrim of
/// HomeScreen.kt's hero.
struct HeroCard: View {
    let card: ShelfCard
    var preferTrack: Bool = false
    /// The tile's width; the height follows at the 0.92 ratio.
    let side: CGFloat
    @Environment(PlaybackController.self) private var controller
    @State private var hovering = false

    /// Whether this card is the track loaded in the player right now.
    private var isCurrentTrack: Bool {
        controller.marks.role(card.videoId) != .idle
    }

    var body: some View {
        ShelfCardTap(card: card, preferTrack: preferTrack) {
            ZStack(alignment: .bottom) {
                ArtworkView(url: card.thumbnailUrl, data: nil, side: side)
                    .frame(width: side, height: side * 0.92)
                LinearGradient(
                    colors: [.clear, .black.opacity(0.45), .black.opacity(0.82)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(card.title)
                            .font(Theme.Fonts.tileTitle)
                            .foregroundStyle(isCurrentTrack ? Theme.accent : .white)
                            .lineLimit(1)
                        if card.isExplicit == true {
                            ExplicitMark(color: .white.opacity(0.78), size: 11)
                        }
                    }
                    if let subtitle = card.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(Theme.Fonts.tileSubtitle)
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(1)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: side, height: side * 0.92)
            // Over the scrim, not under it: the pill sits on the darkest part
            // of the tile, and the gradient would grey it out from beneath.
            .modifier(NowPlayingCardAccent(
                isCurrent: isCurrentTrack,
                isPlaying: controller.marks.role(card.videoId) == .playing
            ))
            .clipShape(.rect(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
            // The highlight reaches past the tile so the whole card reads as
            // one target, matching ShelfCardView's hover.
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.06) : .clear)
                    .padding(-6)
            }
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .modifier(MacCardHoverLift())
            .shelfCardContextMenu(card)
        }
    }
}

/// First Home shelf as a larger pager, matching upstream's hero row: shelf 0
/// whenever the service does not title it "Recents", whatever its length.
struct HeroShelf: View {
    let shelf: FeedShelf
    var preferTrack: Bool = false
    /// The side padding of the page the shelf sits in; see [ShelfScroller].
    var inset: CGFloat = 24
    /// The shelf's own width, measured: an inspector or a split view narrows
    /// it without changing the window.
    @State private var width: CGFloat = 0

    /// Upstream's hero width: 70% of the row, capped at 320.
    private var heroSide: CGFloat {
        guard width > 0 else { return 240 }
        return min(width * 0.70, 320)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            FeedSectionHeader(title: shelf.title, subtitle: shelf.subtitle, shelf: shelf)
            ShelfScroller(inset: inset) {
                LazyHStack(spacing: 16) {
                    ForEach(shelf.items) { card in
                        HeroCard(card: card, preferTrack: preferTrack, side: heroSide)
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

// MARK: - Home feed with layout, Speed Dial and Top Picks

/// Home's rows in the listener's order, with Speed Dial and Top Picks.
///
/// Port of upstream `homeRows` (HomeScreen.kt). Builds the feed's own order
/// first — Top Picks, then each shelf, with the Speed Dial source shelf
/// recognized by its title — and lets `HomeLayout.arrange` reorder and hide
/// it. A row the layout has never seen stays at the end, in feed order, which
/// is how a shelf YouTube has just added appears without the listener having
/// to opt in.
///
/// The Speed Dial source shelf is drawn as the Speed Dial grid when the
/// setting is on; off, it is drawn as the feed's other rows are. Top Picks
/// leads when there are picks to show, and Speed Dial leads them both unless
/// the listener has placed its shelf in the Home editor.
struct HomeFeedContent: View {
    let feedID: UUID
    let shelves: [FeedShelf]
    let topPicks: [TopPick]
    let topPicksLoading: Bool
    let listenerName: String?
    var inset: CGFloat = 24

    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth

    /// The Recents title, matched case-insensitively like upstream.
    private let recentsTitle = "Recents"

    /// Locally built rows from the shared store, so the page and the
    /// Customize Home editor always see the same rows.
    @State private var localRows: [(key: String, shelf: FeedShelf)] = []

    var body: some View {
        let prefs = HomePrefs.shared
        let natural = naturalSections()
        let speedDialKey = prefs.speedDialEnabled ? speedDialShelfKey() : nil
        let arranged = prefs.layout.withSpeedDialLeading(
            prefs.layout.arrange(natural: natural),
            key: speedDialKey
        )

        VStack(alignment: .leading, spacing: Theme.Metrics.sectionSpacing) {
            ForEach(arranged) { section in
                sectionView(for: section, speedDialKey: speedDialKey)
            }
        }
        .task(id: "\(feedID) \(prefs.speedDialEnabled)") {
            if prefs.speedDialEnabled { await SpeedDialTitle.shared.learn(from: shelves) }
        }
        .task(id: feedID) {
            // Built after first paint through the shared store: the feed is
            // already on screen when these arrive, and the store keeps the
            // previous rows up while a rebuild runs.
            localRows = await HomeLocalRowsStore.shared.rowsFor(
                shelves: shelves,
                epoch: auth.sessionEpoch
            )
        }
    }

    /// The feed's own order, with every row visible, as Home would have drawn
    /// it without any layout at all: Top Picks first, then the local rows,
    /// then each shelf in the order the feed handed them over, with Find Your
    /// Mood following the lead shelf.
    private func naturalSections() -> [HomeSectionPref] {
        HomeLayout.naturalSections(
            shelves: shelves,
            showsTopPicks: !topPicks.isEmpty || topPicksLoading,
            showsFindYourMood: true,
            recentsTitle: recentsTitle,
            localRows: localRows
        )
    }

    /// The key of the shelf Speed Dial is drawn from, when the setting is on
    /// and the feed carries one.
    private func speedDialShelfKey() -> String? {
        guard HomePrefs.shared.speedDialEnabled else { return nil }
        guard let shelf = shelves.first(where: { isSpeedDialSource(title: $0.title) && !$0.items.isEmpty }) else {
            return nil
        }
        return layoutKeys.first { $0.shelf.id == shelf.id }?.key
    }

    @ViewBuilder
    private func sectionView(for section: HomeSectionPref, speedDialKey: String?) -> some View {
        switch section.key {
        case HomeLayout.topPicks:
            if !topPicks.isEmpty {
                TopPicksShelf(picks: topPicks, listenerName: listenerName, inset: inset)
            } else if topPicksLoading {
                TopPicksSkeleton(inset: inset)
            }

        case HomeLayout.findYourMood:
            FindYourMoodShelf(inset: inset).id(feedID)

        default:
            if let shelf = shelf(for: section.key) {
                if section.key == speedDialKey {
                    SpeedDialShelf(shelf: shelf, inset: inset)
                } else if section.key == HomeLayout.recents {
                    RecentShelf(shelf: shelf, inset: inset)
                } else if HomeLayout.isLocalRow(section.key) {
                    // Local rows draw as ordinary shelves in their own layout.
                    ShelfCarousel(shelf: shelf, preferTrack: true, inset: inset)
                } else if section.key == leadHeroKey && shelf.layout?.uppercased() != "LIST" {
                    HeroShelf(shelf: shelf, preferTrack: true, inset: inset)
                } else {
                    ShelfCarousel(shelf: shelf, preferTrack: true, inset: inset)
                }
            }
        }
    }

    /// The lead shelf gets the larger hero pager, unless it is Recents —
    /// which has its own dedicated list/grid treatment.
    private var leadHeroKey: String? {
        layoutKeys.first { $0.key != HomeLayout.recents && !HomeLayout.isLocalRow($0.key) }?.key
    }

    private var layoutKeys: [(key: String, shelf: FeedShelf)] {
        HomeLayout.keyedShelves(shelves, recentsTitle: recentsTitle)
    }

    /// The shelf a section key names, when the feed or the local rows still
    /// carry it.
    private func shelf(for key: String) -> FeedShelf? {
        if let local = localRows.first(where: { $0.key == key }) {
            return local.shelf
        }
        return layoutKeys.first { $0.key == key }?.shelf
    }
}

private extension Array {
    /// Splits into consecutive runs of `size`, like Kotlin's `chunked` — the
    /// LIST pager's columns of four rows.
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
