import SwiftUI

/// Where the player's page has been scrolled to.
///
/// Read only by the few layers that move with it: a view that read it in the
/// player's own body would redraw the whole player on every frame of a scroll.
@MainActor
@Observable
final class PlayerScroll {
    /// Points from the top, no further than anything here still follows it.
    private(set) var offset: CGFloat = 0
    /// Under way, so the cards below are wanted.
    private(set) var started = false
    /// The first card is in view, which is where what comes up now belongs.
    private(set) var reading = false
    /// The play controls have wholly left the top, and the bar stands in for
    /// them. Never the two at once.
    private(set) var folded = false

    /// The card that has come up in the player, and leads the page meanwhile.
    private(set) var lead: PlayerCard?
    /// It is still there, and has not been sent away.
    private(set) var showsLead = false
    /// Where the first card is, clear of the folded player.
    @ObservationIgnored var firstCard: CGFloat = 0
    /// The main pane is up and has a page under it.
    @ObservationIgnored var open = false

    static let reach: CGFloat = 240

    var atTop: Bool { offset <= 1 }

    func moved(to y: CGFloat) {
        let near = min(y, Self.reach)
        if near != offset { offset = near }
        if (y > 4) != started { started = y > 4 }
        // Two places to cross, so that resting on one does not flicker.
        let reads = y > (reading ? 16 : 40)
        if reads != reading { reading = reads }
    }

    func controls(gone: Bool) {
        if gone != folded { folded = gone }
    }

    /// The next song goes to the head of the page wherever that is. The others
    /// come up only over a player at rest, not under somebody reading.
    func bringUp(_ card: PlayerCard?) {
        guard card != lead, card == nil || card == .next || (open && atTop) else { return }
        lead = card
        showsLead = card != nil
    }

    func sendAway() {
        showsLead = false
        if lead != .next { lead = nil }
    }
}

/// Moves with the page although it is drawn behind it. It is gone by the time
/// it stops following: its edges would stay across the cards otherwise.
struct FollowsPlayerScroll: ViewModifier {
    let scroll: PlayerScroll
    func body(content: Content) -> some View {
        content
            .offset(y: -scroll.offset)
            .opacity(min(1, max(0, (PlayerScroll.reach - 10 - scroll.offset) / 120)))
    }
}

/// Comes up as the cover it hides leaves its place.
struct ShowsWithPlayerScroll: ViewModifier {
    let scroll: PlayerScroll
    let shown: Bool
    func body(content: Content) -> some View {
        content.opacity(shown ? 1 : min(scroll.offset / 160, 1))
    }
}

extension NowPlayingView {
    /// Songs with nothing to say about them, and an empty player, do not scroll.
    var hasFeed: Bool {
        guard let current = controller.current else { return false }
        return SongInfoLoader.supports(current) || controller.upNextEntry != nil
    }

    /// The player with its cards beneath. The lyrics and the queue have the
    /// page to themselves, laid out as if it did not scroll; it is one view all
    /// the same, so the cover can still travel between them.
    ///
    /// `foot` is the safe area below `size`, which the page runs through.
    func playerPage<Player: View>(
        size: CGSize, foot: CGFloat, compact: Bool = false, @ViewBuilder player: (CGSize) -> Player
    ) -> some View {
        let scrolls = pane == .main && hasFeed
        let cards = size.width >= PlayerLayout.tabletMinWidth
        let whole = size.height + foot
        // The folded player takes no room of its own in a Mac's title row.
        #if os(macOS)
        let clear: CGFloat = size.width >= 944 ? 20 : 72
        #else
        let clear: CGFloat = 72
        #endif
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                player(CGSize(width: size.width, height: size.height))
                    .safeAreaPadding(.bottom, foot)
                    .frame(width: size.width, height: max(whole, 1))
                    .contentShape(Rectangle())
                    .overlay(alignment: .bottom) {
                        if scrolls {
                            PageCue(scroll: pageScroll, still: motionReduced) {
                                showPage()
                            }
                            .padding(.bottom, foot > 0 ? 13 : 3)
                            .playerChrome()
                            .transition(.opacity)
                        }
                    }
                if scrolls, let current = controller.current {
                    PlayerFeed(
                        entry: current, model: feed, wide: cards,
                        lead: pageScroll.lead, openQueue: openQueueBeside
                    )
                    .padding(.top, cards ? 12 : 0)
                    .padding(.bottom, foot + 32)
                    .playerChrome()
                }
            }
        }
        #if os(macOS)
        .background { NoTitleStrip() }
        #endif
        .background { PeekWatch(scroll: pageScroll, model: feed, signedIn: auth.signedIn) }
        .onChange(of: scrolls, initial: true) { _, scrolls in pageScroll.open = scrolls }
        .onChange(of: whole - clear, initial: true) { _, y in pageScroll.firstCard = y }
        .scrollClipDisabled()
        .modifier(SoftTopEdge())
        .scrollBounceBehavior(.basedOnSize)
        // A finger on the scrubber or the volume is not scrolling.
        .scrollDisabled(!scrolls || lyricsScrubbing || volumeDragging)
        .scrollPosition($pagePosition)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            max(0, geometry.contentOffset.y + geometry.contentInsets.top)
        } action: { _, y in
            pageScroll.moved(to: y)
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .onChange(of: scrolls) { _, scrolls in
            if !scrolls { pagePosition.scrollTo(edge: .top) }
        }
        .onChange(of: pane) { _, pane in
            if pane != .main { side = nil }
        }
        .onChange(of: FeedRequest(song: controller.current?.id, wanted: pageScroll.started || wantsArtist), initial: true) { _, request in
            guard request.wanted, let current = controller.current else { return }
            feed.want(current, signedIn: auth.signedIn)
        }
    }

    /// The photo in the cover's place is the one the cards beneath use.
    private var wantsArtist: Bool {
        #if os(macOS)
        showsArtistPhoto
        #else
        false
        #endif
    }

    /// The queue without leaving the page: a sheet on a phone, and beside the
    /// page where there is room.
    func openQueueBeside() { openBeside(.queue) }

    func openBeside(_ wanted: PlayerPane) {
        Haptics.play(.expand)
        #if os(iOS)
        guard isIPad else {
            if wanted == .queue { appModel.playerQueueSheet = true } else { leavePage(for: wanted) }
            return
        }
        #endif
        withAnimation(motionReduced ? nil : .spring(response: 0.3, dampingFraction: 0.9)) {
            side = side == wanted ? nil : wanted
        }
    }

    /// The card that has come up, if this pane has one to show. Once the page
    /// is under way the same card leads it, and twice is once too many.
    var peeking: PlayerCard? {
        pane == .main && hasFeed && pageScroll.showsLead && !pageScroll.reading ? pageScroll.lead : nil
    }

    /// Over the player's pill, so that nothing has to move for it.
    func peekPill(_ card: PlayerCard) -> some View {
        #if os(macOS)
        let roomy = true
        #else
        let roomy = isIPad
        #endif
        return PeekPill(card: card, model: feed, roomy: roomy) {
            if card == .next { openQueueBeside() } else { showPage() }
        } close: {
            Haptics.play(.tap)
            pageScroll.sendAway()
        }
    }

    /// The bar the player folds into, over the page.
    /// `inTitleRow`, it needs a view of its own to be clicked in.
    func compactBar(wide: Bool, inTitleRow: Bool = false) -> some View {
        let bar = PlayerCompactBar(
            wide: wide,
            toTop: { returnToTop() },
            side: side,
            openLyrics: { openBeside(.lyrics) },
            openQueue: { openBeside(.queue) }
        )
        return Group {
            #if os(macOS)
            if inTitleRow { TitleRowHost { bar }.frame(height: 44) } else { bar }
            #else
            bar
            #endif
        }
        .playerChrome()
        .modifier(FoldedBar(shown: pageScroll.folded && pane == .main, still: motionReduced))
    }

    /// Down to the first card.
    private func showPage() {
        Haptics.play(.tap)
        withAnimation(motionReduced ? nil : .smooth(duration: 0.5)) { pagePosition.scrollTo(y: pageScroll.firstCard) }
    }

    func returnToTop() {
        if motionReduced { pagePosition.scrollTo(edge: .top) }
        else { withAnimation(.smooth(duration: 0.45)) { pagePosition.scrollTo(edge: .top) } }
    }

    private func leavePage(for next: PlayerPane) {
        Haptics.play(.expand)
        pagePosition.scrollTo(edge: .top)
        pane = next
    }
}

/// The system's own edge is a titlebar's hard line on the Mac, which has
/// [TitleRowFade] in its place.
private struct SoftTopEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            #if os(macOS)
            content.scrollEdgeEffectHidden(true, for: .top)
            #else
            content.scrollEdgeEffectStyle(.soft, for: .top)
            #endif
        } else {
            content
        }
    }
}

#if os(macOS)
/// The strip AppKit lays over the top of a scroll view under the titlebar. It is
/// hidden for the page, but comes back whenever the window loses the focus or
/// the pointer is over the titlebar, and it blurs what is beneath the player:
/// the library's rows, in a dark bar. The system replaces it as it likes, so it
/// is looked for each time, just before the window is drawn.
private struct NoTitleStrip: NSViewRepresentable {
    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {}
    static func dismantleNSView(_ view: Finder, coordinator: ()) { view.stop() }

    final class Finder: NSView {
        private static let strip: AnyClass? = NSClassFromString("NSScrollPocket")
        private var observer: CFRunLoopObserver?
        private weak var page: NSScrollView?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil, Self.strip != nil else { return }
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.hide() }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            self.observer = observer
        }

        func stop() {
            if let observer { CFRunLoopObserverInvalidate(observer) }
            observer = nil
        }

        private func hide() {
            if page?.window == nil { page = findPage() }
            guard let page, let strip = Self.strip else { return }
            for view in page.subviews where !view.isHidden && view.isKind(of: strip) { view.isHidden = true }
        }

        /// The scroll view this lies behind: the nearest one, going outwards,
        /// that covers the same place.
        private func findPage() -> NSScrollView? {
            let place = convert(bounds, to: nil)
            var around = superview
            while let view = around {
                for beside in view.subviews {
                    let found = beside as? NSScrollView ?? beside.subviews.lazy.compactMap { $0 as? NSScrollView }.first
                    if let found, found.convert(found.bounds, to: nil).insetBy(dx: -1, dy: -1).contains(place) { return found }
                }
                around = view.superview
            }
            return nil
        }
    }
}

/// Where the window has its titlebar, a press on SwiftUI's own view starts to
/// move the window and never reaches the control. A view that says it does not
/// move the window gets its clicks.
private struct TitleRowHost<Content: View>: NSViewRepresentable {
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> Host {
        let host = Host(rootView: root(context))
        host.sizingOptions = []
        host.safeAreaRegions = []
        return host
    }

    func updateNSView(_ host: Host, context: Context) { host.rootView = root(context) }

    private func root(_ context: Context) -> AnyView {
        AnyView(content().environment(\.self, context.environment))
    }

    final class Host: NSHostingView<AnyView> {
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}

/// Blurs the page away under the title row once it has been scrolled.
struct TitleRowFade: View {
    let scroll: PlayerScroll
    let shown: Bool

    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .mask {
                LinearGradient(
                    stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.45), .init(color: .clear, location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .frame(height: 76)
            .opacity(shown ? min(scroll.offset / 60, 1) : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
#endif

private struct FeedRequest: Equatable {
    let song: String?
    let wanted: Bool
}

/// Decides what comes up at the foot of the player, and when.
///
/// The next song does for the last half minute. Before that, in most songs but
/// not all, one of the showpieces looks in once for a little while, at a moment
/// nobody could name. On its own, apart from the player: a view that read the
/// clock in the player's own body would redraw all of it every second.
private struct PeekWatch: View {
    let scroll: PlayerScroll
    let model: PlayerFeedModel
    let signedIn: Bool
    @Environment(PlaybackController.self) private var controller

    /// The last one shown, so that the next is another; and its song, which has
    /// had its turn.
    @MainActor private static var last: PlayerCard?
    @MainActor private static var had: String?

    var body: some View {
        Color.clear
            .onChange(of: ending, initial: true) { _, _ in follow() }
            .task(id: controller.current?.id) { await lookIn() }
    }

    private func follow() {
        if ending { scroll.bringUp(.next) } else if scroll.lead == .next { scroll.bringUp(nil) }
    }

    /// Until the next song takes over, which a mix does before the end.
    private var left: Double {
        controller.duration * (controller.smartTransitionWindow?.start ?? 1) - controller.positionSecond
    }

    private var ending: Bool {
        guard controller.duration >= 60, !controller.sleepAfterTrack,
              let next = controller.upNextEntry, next.id != controller.current?.id else { return false }
        return left <= 28 && controller.positionSecond > 5
    }

    private func lookIn() async {
        if let lead = scroll.lead, lead != .next { scroll.bringUp(nil) }
        guard let song = controller.current, SongInfoLoader.supports(song), Self.had != song.id,
              Double.random(in: 0..<1) < 0.68 else { return }
        do {
            try await Task.sleep(for: .seconds(.random(in: 14...75)))
            // Not to an empty room, nor over somebody already reading.
            while !(controller.isPlaying && scroll.open && scroll.atTop) { try await Task.sleep(for: .seconds(3)) }
            guard left > 60 else { return }
            model.want(song, signedIn: signedIn)
            // The slower cards get a chance too, or it would always be a quick one.
            try await Task.sleep(for: .seconds(.random(in: 4...12)))
            let choice = model.showpieces.filter { $0 != Self.last }.randomElement()
            guard let choice, left > 45, scroll.atTop, scroll.open, model.songId == song.id else { return }
            Self.last = choice
            Self.had = song.id
            scroll.bringUp(choice)
            try await Task.sleep(for: .seconds(15))
            while !scroll.atTop { try await Task.sleep(for: .seconds(2)) }
            if scroll.lead == choice { scroll.bringUp(nil) }
        } catch {}
    }
}

/// All that says there is more below: a chevron as quiet as the grabber above.
/// It nods the first few times a player is opened, until it has been followed.
private struct PageCue: View {
    let scroll: PlayerScroll
    let still: Bool
    let go: () -> Void
    @AppStorage("player_page_nods") private var nods = 0
    @State private var low = false
    @State private var over = false

    var body: some View {
        Button(action: go) {
            Image(systemName: "chevron.compact.down")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(over ? 0.8 : 0.36))
                .offset(y: low ? 4 : 0)
                .frame(width: 72, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over = $0 }
        .modifier(LeavesWithPlayerScroll(scroll: scroll))
        .accessibilityLabel("More")
        .onChange(of: scroll.started) { _, started in if started { nods = 4 } }
        .task {
            guard !still, nods < 4 else { return }
            nods += 1
            try? await Task.sleep(for: .seconds(1.6))
            for _ in 0..<2 {
                withAnimation(.easeInOut(duration: 0.4)) { low = true }
                try? await Task.sleep(for: .seconds(0.4))
                withAnimation(.easeInOut(duration: 0.5)) { low = false }
                try? await Task.sleep(for: .seconds(0.7))
            }
        }
    }
}

/// Gone as soon as the page has been moved.
struct LeavesWithPlayerScroll: ViewModifier {
    let scroll: PlayerScroll
    func body(content: Content) -> some View {
        content
            .opacity(1 - min(scroll.offset / 36, 1))
            .allowsHitTesting(scroll.offset < 36)
    }
}

/// What has come up in the player: a card in a few words.
private struct PeekPill: View {
    let card: PlayerCard
    let model: PlayerFeedModel
    /// Off a phone, where it has more than the gap between two buttons.
    let roomy: Bool
    let open: () -> Void
    let close: () -> Void
    @Environment(PlaybackController.self) private var controller

    private struct Look {
        let picture: String?
        var entry: QueueEntry?
        var round = false
        var wide = false
        let caption: String
        let title: String
    }

    private var look: Look? {
        let artist = model.artist?.title ?? ""
        switch card {
        case .next:
            guard let next = controller.upNextEntry else { return nil }
            return Look(
                picture: nil, entry: next, caption: String(localized: "Up Next"),
                title: next.artist.isEmpty ? next.title : "\(next.title) · \(next.artist)"
            )
        case .artist:
            return Look(picture: model.portrait ?? model.artist?.thumbnailUrl, round: true, caption: String(localized: "About the artist"), title: artist)
        case .together:
            guard let together = model.together else { return nil }
            return Look(picture: model.portrait ?? model.artist?.thumbnailUrl, round: true, caption: String(localized: "You and \(artist)"), title: together.length)
        case .videos:
            guard let video = model.videos?.items.first else { return nil }
            return Look(picture: video.thumbnailUrl, wide: true, caption: String(localized: "Music Videos"), title: video.title)
        case .samples:
            guard let sample = model.samples.first(where: { $0.entry != nil }) else { return nil }
            return Look(
                picture: nil, entry: sample.entry, caption: String(localized: "Where it comes from"),
                title: "\(sample.song.title) · \(sample.song.artist)"
            )
        case .hands:
            guard let hands = model.hands else { return nil }
            return Look(
                picture: hands.person.photo, round: true, caption: String(localized: "More from \(hands.person.name)"),
                title: hands.songs.prefix(2).map(\.title).joined(separator: ", ")
            )
        case .explore:
            guard let shelf = model.similarArtists ?? model.playlists else { return nil }
            return Look(
                picture: shelf.items.first?.thumbnailUrl, round: model.similarArtists != nil,
                caption: String(localized: "Explore more"),
                title: model.similarArtists != nil
                    ? String(localized: "Artists like \(artist)") : String(localized: "Playlists with \(artist)")
            )
        case .makers, .podcasts:
            return nil
        }
    }

    var body: some View {
        if let look {
            HStack(spacing: 0) {
                Button(action: open) { label(look) }
                    .buttonStyle(.plain)
                    .padding(.trailing, 6)
                if card == .next {
                    Button {
                        Haptics.play(.skipNext)
                        controller.next()
                    } label: {
                        Image(.bchNext)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 22, height: 22)
                            .frame(width: roomy ? 38 : 32, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!controller.canPlayNext)
                    .accessibilityLabel("Next track")
                    .help("Next")
                }
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .help("Close")
            }
            .foregroundStyle(.white)
            .padding(.leading, 7)
            .padding(.trailing, 5)
            .frame(height: 52)
            // Wide enough to cover the pill it lies on, and dark enough that
            // the pill's glyphs do not show between the words.
            .frame(minWidth: roomy ? 216 : 196)
            .fixedSize(horizontal: true, vertical: false)
            .background(.black.opacity(0.34), in: Capsule())
            .chromeGlass(in: Capsule())
            .shadow(color: .black.opacity(0.3), radius: 14, y: 5)
            .environment(\.colorScheme, .dark)
        }
    }

    private func label(_ look: Look) -> some View {
        HStack(spacing: 10) {
            Group {
                if let entry = look.entry {
                    ArtworkView(entry: entry, side: 38)
                } else {
                    ArtworkView(url: look.picture, data: nil, side: look.wide && roomy ? 64 : 38, fill: true)
                        .frame(width: look.wide && roomy ? 64 : 38, height: 38)
                }
            }
            .clipShape(.rect(cornerRadius: look.round ? 19 : 9, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(look.caption)
                    .scaledFont(size: 11, weight: .medium)
                    .foregroundStyle(.white.opacity(0.6))
                Text(look.title)
                    .scaledFont(size: 13, weight: .semibold)
            }
            .lineLimit(1)
            .frame(maxWidth: roomy ? 280 : (card == .next ? 92 : 124), alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Lyrics or the queue beside the page, as they open beside the library.
struct PlayerSidePanel<Content: View>: View {
    static var width: CGFloat { 340 }
    /// Room at the top for what the window keeps there: on the Mac that has
    /// the button that closes this.
    let head: CGFloat
    let close: () -> Void
    @ViewBuilder let content: Content
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        // One container for whatever is in it: without it the panel's own
        // slide went to each, and changing them sent the panel out and in.
        ZStack { content }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, head)
            #if os(iOS)
            .overlay(alignment: .topTrailing) {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .chromeGlass(in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .padding(.trailing, 16)
                .frame(height: head)
            }
            #endif
            .frame(width: Self.width)
            .background {
                ZStack {
                    Color.black
                    MeshBackdrop(
                        seed: controller.current?.id.hashValue ?? 0,
                        artwork: controller.current?.artworkData,
                        artworkURL: controller.current?.thumbnailUrl
                    )
                }
                .overlay(alignment: .leading) { Rectangle().fill(.white.opacity(0.12)).frame(width: 0.5) }
                .shadow(color: .black.opacity(0.3), radius: 18, x: -4)
                .ignoresSafeArea()
            }
            .environment(\.colorScheme, .dark)
    }
}

extension NowPlayingView {
    @ViewBuilder
    func sidePanel(head: CGFloat) -> some View {
        if let side {
            PlayerSidePanel(head: head, close: { openBeside(side) }) {
                if side == .lyrics {
                    desktopLyricsPane.transition(.opacity)
                } else {
                    UpNextPane().transition(.opacity)
                }
            }
            .playerChrome()
            .transition(.move(edge: .trailing))
        }
    }
}

#if os(iOS)
/// The queue raised over a phone's player, which stays where it was.
struct PlayerQueueSheet: View {
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        UpNextPane()
            .padding(.top, 22)
            .environment(\.colorScheme, .dark)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground {
                ZStack {
                    Color.black
                    MeshBackdrop(
                        seed: controller.current?.id.hashValue ?? 0,
                        artwork: controller.current?.artworkData,
                        artworkURL: controller.current?.thumbnailUrl
                    )
                }
            }
    }
}
#endif

/// The bar drops in from the top edge, and goes back the way it came.
private struct FoldedBar: ViewModifier {
    let shown: Bool
    let still: Bool

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .scaleEffect(shown || still ? 1 : 0.94, anchor: .top)
            .offset(y: shown || still ? 0 : -18)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
            .animation(still ? .easeInOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0.15), value: shown)
    }
}
