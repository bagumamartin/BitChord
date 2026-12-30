import SwiftUI
import BitChordShared

/// Detail page for an album / artist / playlist browseId.
///
/// Port of upstream `DetailScreen.kt`:
/// Three-layer architecture:
/// 1. Page background: Artwork wash tint + edge-to-edge hero sleeve/photo cropped across top.
/// 2. An artist's photo fades out at its foot, so the wash carries on from it.
/// 3. Scrollable content: Centered title, accent credit, metadata, and a clean action row
///    of circular controls (Save/Subscribe, Shuffle, Play pill, Search, More), followed
///    by the search filter, track list, and playtime summary.
struct DetailView: View {
    let browseId: String
    let initialTitle: String
    /// The second half of YouTube's browse target, when the shelf that opened
    /// this page carried one (e.g. a category or "More" link).
    let params: String?
    /// An artist's songs from files on this device. When there are any, the page
    /// is built from them and asks YouTube for nothing.
    private let deviceTracks: [LocalTrack]
    private var isDevice: Bool { !deviceTracks.isEmpty }
    @Environment(PlaybackController.self) private var controller
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @State private var page: DetailPageModel?
    @State private var error: String?
    @State private var loading: Bool
    @State private var headerArt: Data?
    /// The header picture's colours, sampled once when it arrives.
    @State private var headerColors: [Color]?
    /// The artist photo, decoded once at the size the page draws it.
    @State private var heroPhoto: PlatformImage?
    /// Apple Music's portrait, title logo and looping video for this artist,
    /// when it has them (upstream's `AppleArtistArt`).
    @State private var appleArt: AppleArtistArt?
    @State private var titleLogo: PlatformImage?
    @AppStorage("disable_artist_video") private var artistVideoOff = false
    @State private var aboutExpanded = false
    @State private var filter = ""
    @State private var sort = TrackSort.playlist
    /// The whole playlist in the chosen order; nil while it is in its own.
    @State private var sortedSongs: [DetailPageModel.SongPayload]?
    /// The rest of a long playlist is being read, to be put in order with it.
    @State private var sorting = false
    /// Owned-playlist reordering. A real mode with a control, not a forced
    /// `.active` — see `NowPlayingView.UpNextPane`.
    ///
    /// iOS-only, like `EditMode` itself. On macOS the list is reordered by
    /// click-to-move instead, which is the platform's own idiom.
    #if os(iOS)
    @State private var editMode: EditMode = .inactive
    #endif
    @State private var saved = false
    @State private var saving = false
    @State private var continuation: String?
    /// Whether a continuation fetch is in flight; the token stays put until it
    /// succeeds, so this is what keeps duplicate requests out.
    @State private var loadingMore = false
    @State private var loadMoreTask: Task<Void, Never>?
    @State private var pageRequestID = UUID()
    @State private var suggested: [DetailPageModel.SongPayload] = []
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast
    @State private var subscriptionOverride: Bool?
    @State private var subscribing = false
    @State private var renameTitle = ""
    @State private var renamePresented = false
    @State private var privacy = "PRIVATE"
    @State private var privacyPresented = false
    @State private var canvasURL: URL?
    @State private var canvasFallbackURL: URL?
    @State private var pinned = false
    @State private var scrolledPastHeader = false
    /// Narrows the track list in place, like upstream's search circle in the
    /// release header. Off until tapped, so a long list reads as a list first.
    @State private var searching = false
    /// Library state of the promoted latest release, read lazily (upstream's
    /// `releaseLibrary`) so its save circle reflects the truth without loading
    /// the whole release page up front.
    @State private var latestReleaseLibraryId: String?
    @State private var latestReleaseSaved = false
    @State private var savingLatestRelease = false
    /// The artist shelf whose "Show all" grid is pushed, if any. A stored value
    /// rather than a NavigationLink in the header, because the header's button
    /// is shared with Library rows that don't push (upstream's
    /// `onActiveShelfChange`). The pushed grid keeps its own scroll state, and
    /// popping back restores this page's shelf run underneath it.
    @State private var showAllGrid: ShowAllGrid?
    @State private var artistSignature: ArtistSignature?

    init(browseId: String, initialTitle: String, params: String? = nil) {
        self.browseId = artistChannel(browseId)
        self.initialTitle = initialTitle
        self.params = params
        deviceTracks = []
        _loading = State(initialValue: true)
    }

    /// The page of an artist whose music is on this device.
    init(deviceArtist name: String, tracks: [LocalTrack]) {
        browseId = "local-artist:\(name)"
        initialTitle = name.isEmpty ? String(localized: "Unknown Artist") : name
        params = nil
        deviceTracks = tracks
        _page = State(initialValue: DetailPageModel.deviceArtist(name: initialTitle, browseId: browseId, tracks: tracks))
        _loading = State(initialValue: false)
    }

    /// Whether the window is wide enough for the roomier header controls.
    ///
    /// A size class, not an idiom: an iPad in a narrow split view is a compact
    /// window, and a Mac window can be narrowed to the same width.
    private var isWide: Bool {
        #if os(macOS)
        true
        #else
        sizeClass == .regular
        #endif
    }

    var body: some View {
        Group {
            if loading {
                // The page as it is about to be, from the id alone — the same
                // kind fallback `kind(of:)` uses when the payload is absent —
                // so opening a detail moves nothing but the artwork and words
                // arriving (upstream `detailSkeleton(isArtist:)`).
                DetailSkeleton(
                    isArtist: preLoadKind == .artist,
                    wide: isWide
                )
            } else if let error {
                EmptyStateView(icon: Image(.bchMusicNote), title: "Couldn't load", subtitle: error, buttonTitle: "Retry") {
                    Task { await load() }
                }
            } else if let page {
                loadedPage(page)
            }
        }
        .refreshable { await load(force: true) }
        // Song menus are ephemeral, so the song-info sheet their rows raise is
        // hosted here rather than off a menu item.
        .navigationTitle(scrolledPastHeader ? (page?.title.isEmpty == false ? page!.title : initialTitle) : "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                detailActionsMenu(page: page)
                TopBarAccountButton()
            }
        }
        #endif
        .alert("Rename Playlist", isPresented: $renamePresented) {
            TextField("Title", text: $renameTitle)
            Button("Save") {
                Task {
                    let failure = await LibraryActions.renamePlaylist(playlistId: browseId, title: renameTitle)
                    toast.libraryEdit(failure, done: String(localized: "Playlist renamed"))
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Playlist privacy", isPresented: $privacyPresented, titleVisibility: .visible) {
            Button("Private") { Task { await setPrivacy("PRIVATE") } }
            Button("Unlisted") { Task { await setPrivacy("UNLISTED") } }
            Button("Public") { Task { await setPrivacy("PUBLIC") } }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: auth.sessionEpoch) {
            guard !isDevice else { return }
            page = nil; continuation = nil; headerArt = nil; headerColors = nil; heroPhoto = nil
            appleArt = nil; titleLogo = nil
            saving = false; subscribing = false; subscriptionOverride = nil
            sort = .playlist; sortedSongs = nil
            pinned = PlaylistPinning.pinnedIds().contains(browseId)
            await load()
        }
        .task(id: SortRequest(sort: sort, page: pageRequestID, songs: page?.songs.count ?? 0)) { await arrange() }
        .onAppear { mirrorPlaybackContext() }
        .onChange(of: controller.playbackContextRevision) { _, _ in mirrorPlaybackContext() }
        .task(id: signatureLookupKey) {
            await loadArtistSignature()
        }
        // The shelf's "Show all" grid is a normal push, so the grid keeps its
        // own scroll state and popping back restores this page's carousels
        // underneath it (upstream's `parentShelf` restore).
        .navigationDestination(item: $showAllGrid) { grid in
            LibraryGridView(title: grid.title, items: grid.items)
        }
    }

    /// The kind before the page loads, from the id alone.
    private var preLoadKind: Kind {
        if browseId.hasPrefix("UC") { return .artist }
        if browseId.hasPrefix("MPREb") || browseId.hasPrefix("OLAK") { return .album }
        if browseId.hasPrefix("VL") || browseId.hasPrefix("PL") { return .playlist }
        return .other
    }

    private var signatureLookupKey: String {
        let enabled = PlatformSettings.shared.getBoolean(key: "artist_signatures_enabled", default: true)
        let endpoint = PlatformSettings.shared.getString(key: "artist_signatures_wikimedia_url", default: "")
        return "\(browseId)|\(page?.title ?? initialTitle)|\(enabled)|\(endpoint)"
    }

    private func loadArtistSignature() async {
        artistSignature = nil
        guard PlatformSettings.shared.getBoolean(key: "artist_signatures_enabled", default: true),
              let page, kind(of: page) == .artist else { return }
        let endpoint = PlatformSettings.shared.getString(key: "artist_signatures_wikimedia_url", default: "")
        let title = page.title.isEmpty ? initialTitle : page.title
        for delaySeconds in [0, 5, 15, 30] {
            if delaySeconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
            }
            guard !Task.isCancelled else { return }
            switch await ArtistSignatureRepository.shared.signature(for: title, endpointOverride: endpoint) {
            case .found(let found):
                artistSignature = found
                return
            case .notFound:
                return
            case .failed:
                continue
            }
        }
    }

    private func loadedPage(_ page: DetailPageModel) -> some View {
        let tint = ArtworkPalette.pageTint(
            colors: headerColors ?? ArtworkPalette.hashPalette(seed: page.title.hashValue),
            dark: colorScheme == .dark
        )
        let isArtist = kind(of: page) == .artist
        let latest = isArtist ? latestRelease(page) : nil

        return GeometryReader { geo in
            let width = geo.size.width
            let height = geo.size.height
            // Upstream's ARTIST_PHOTO_RATIO = 0.95, capped against the window
            // height so the tracks aren't buried under a portrait hero.
            let artHeight = min(width / 0.95, height * 0.55)
            // Where the title takes over the navigation bar. The release header
            // is a stack rather than a fixed box, so its height is estimated from
            // the sleeve it just laid out.
            let headerHeight = isArtist ? artHeight + artistHeaderDrop(page) : releaseSleeve(width) + 170

            ScrollView {
                VStack(spacing: 0) {
                    if isArtist {
                        artistHeader(page, tint: tint, width: width, artHeight: artHeight)
                    } else {
                        releaseHeader(page, tint: tint, width: width)
                    }

                    if let card = latest?.card {
                        latestReleaseCard(card)
                            .padding(.horizontal, 16)
                            .frame(maxWidth: Self.artistColumn)
                            .padding(.bottom, 10)
                            .task(id: card.browseId) {
                                await loadLatestReleaseLibrary(card)
                            }
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        if !page.songs.isEmpty {
                            if searching {
                                searchField(tint: tint)
                            }
                            if isDevice {
                                deviceAlbumShelf
                            }
                            trackList(page, width: width)
                                .padding(.horizontal, 16)

                            if !isArtist {
                                Text(playtimeSummary(page.songs))
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.top, 16)
                                    .padding(.bottom, 8)
                            }
                        } else if page.sections.isEmpty {
                            if kind(of: page) == .playlist, page.playlistOwned == true, auth.signedIn {
                                // An empty playlist of one's own: deleting it is
                                // the likeliest thing to want, so it is a button
                                // here rather than only a row in the menu.
                                EmptyStateView(
                                    icon: Image(.bchMusicNote),
                                    title: "No tracks",
                                    subtitle: "This playlist is empty.",
                                    buttonTitle: "Delete Playlist",
                                    action: { confirmDelete(page) }
                                )
                            } else {
                                EmptyStateView(icon: Image(.bchMusicNote), title: "No tracks", subtitle: "This page has no playable tracks.", buttonTitle: nil, action: nil)
                            }
                        }

                        let visibleSuggested = visibleSuggestions(page)
                        if !visibleSuggested.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Suggested")
                                    .font(.headline)
                                    .padding(.horizontal, 28)
                                    .padding(.top, 20)
                                ForEach(visibleSuggested, id: \.videoId) { song in
                                    suggestedRow(song, page: page)
                                }
                            }
                        }

                        if !isArtist {
                            aboutSection(page, tint: tint, isArtist: false)
                        }

                        ForEach(page.sections) { shelf in
                            let cards = carouselItems(shelf, announced: latest?.shelf)
                            if !cards.isEmpty {
                                // An artist shelf stops at five cards and offers
                                // the rest as a grid (upstream ARTIST_ROW_MAX_ITEMS);
                                // a release page has no such shelf to cap.
                                let canShowAll = isArtist && cards.count > 5
                                ShelfCarousel(
                                    shelf: shelf,
                                    items: canShowAll ? Array(cards.prefix(5)) : cards,
                                    onShowAll: canShowAll
                                        ? { showAllGrid = ShowAllGrid(title: shelf.title.localizedLabel, items: cards) }
                                        : nil,
                                    inset: 28
                                )
                                .padding(.horizontal, 28)
                                .padding(.top, 28)
                            }
                        }

                        // On an artist page About closes the page, after the
                        // shelves, with the counts under the text (upstream).
                        if isArtist {
                            aboutSection(page, tint: tint, isArtist: true)
                        }
                    }
                    .frame(maxWidth: isArtist ? Self.artistColumn : 860)
                    .frame(maxWidth: .infinity)
                }
                .padding(.bottom, 36)
            }
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y > (headerHeight - 50)
            } action: { _, isScrolled in
                if scrolledPastHeader != isScrolled {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        scrolledPastHeader = isScrolled
                    }
                }
            }
            #if os(macOS)
            // The photo reaches the window's top edge until it scrolls away.
            .toolbarBackgroundVisibility(isArtist && !scrolledPastHeader ? .hidden : .automatic, for: .windowToolbar)
            #endif
            // Only the artist's hero runs under the bar at the top; a release
            // header is a centred stack, and it starts below it.
            .ignoresSafeArea(edges: isArtist ? .top : [])
            .background {
                pageWash(tint: tint, isArtist: isArtist)
            }
        }
        .task(id: page.thumbnailUrl) {
            if isArtist {
                await loadArtistArt(page)
                return
            }
            let art = await loadHeaderArt(page.thumbnailUrl)
            guard !Task.isCancelled else { return }
            headerArt = art
            headerColors = await sampledColors(art, seed: page.title.hashValue)
            await loadCanvas(page)
        }
    }

    @ViewBuilder
    private func detailActionsMenu(page: DetailPageModel?) -> some View {
        // Sharing and pinning are for pages YouTube has.
        if let page, !isDevice {
            Menu {
                if let urlString = page.url, let url = URL(string: urlString) {
                    ShareLink(item: url) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    if kind(of: page) == .artist {
                        Link(destination: url) {
                            Label("Open in YouTube Music", systemImage: "arrow.up.right.square")
                        }
                    }
                }
                if !pinned {
                    Button {
                        if PlaylistPinning.toggle(browseId: browseId) {
                            pinned = true
                        } else {
                            appModel.pinLimitAlert = true
                        }
                    } label: {
                        Label("Pin to Library", systemImage: "pin")
                    }
                } else {
                    Button {
                        if PlaylistPinning.toggle(browseId: browseId) {
                            pinned = false
                        }
                    } label: {
                        Label("Unpin from Library", systemImage: "pin.slash")
                    }
                }
                if kind(of: page) == .playlist, page.playlistOwned == true {
                    Button {
                        renameTitle = page.title
                        renamePresented = true
                    } label: {
                        Label("Rename Playlist", systemImage: "pencil")
                    }
                    Button {
                        privacyPresented = true
                    } label: {
                        Label("Playlist Privacy…", systemImage: "lock")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .chromeGlass(in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6))
            }
            .buttonStyle(ProfileCircleButtonStyle())
            .accessibilityLabel("More Options")
        }
    }

    /// How far the artist's name and controls reach below the photo's foot:
    /// less when there is no row of controls under the name.
    private func artistHeaderDrop(_ page: DetailPageModel) -> CGFloat {
        page.songs.isEmpty && isWide ? 36 : 96
    }

    /// The width an artist's page keeps its content to. The name, the buttons,
    /// the release card and every shelf start on this column's edge.
    static let artistColumn: CGFloat = 1100

    /// The artist page's hero: the photo edge to edge, fading away at its foot
    /// into the page's own colour, with the name and controls on the join.
    ///
    /// The photo itself fades rather than being painted over, so there is no
    /// seam in either appearance, and the name stands on the page's colour
    /// where the ordinary text colour is always readable.
    private func artistHeader(
        _ page: DetailPageModel,
        tint: ArtworkPalette.PageTint,
        width: CGFloat,
        artHeight: CGFloat
    ) -> some View {
        let title = page.title.isEmpty ? initialTitle : page.title

        return ZStack(alignment: .bottom) {
            heroImage(url: page.thumbnailUrl, width: width, height: artHeight)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.48),
                            .init(color: .black.opacity(0.84), location: 0.6),
                            .init(color: .black.opacity(0.5), location: 0.72),
                            .init(color: .black.opacity(0.16), location: 0.84),
                            .init(color: .clear, location: 0.96),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                // Pulling the page down stretches the photo to the top edge
                // instead of opening a gap above it.
                .visualEffect { content, proxy in
                    let pull = max(0, proxy.frame(in: .scrollView).minY)
                    return content.scaleEffect(1 + pull / max(proxy.size.height, 1), anchor: .bottom)
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .accessibilityHidden(true)

            if isWide {
                // A wide window reads from its leading edge, as the sections
                // below do: the name, then what to do with it. Subscribing is
                // the lesser action, so it stands apart at the far end.
                HStack(alignment: .bottom, spacing: 24) {
                    VStack(alignment: .leading, spacing: 18) {
                        artistName(title, tint: tint, width: width, artHeight: artHeight)
                        if !page.songs.isEmpty {
                            artistPills(page, tint: tint)
                        }
                    }
                    Spacer(minLength: 0)
                    if auth.signedIn, page.subscription != nil {
                        subscribeCircle(page, tint: tint, size: 46)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 20)
                .frame(maxWidth: Self.artistColumn)
            } else {
                VStack(spacing: 20) {
                    artistName(title, tint: tint, width: width, artHeight: artHeight)
                        .padding(.horizontal, 24)
                    compactArtistActions(page, tint: tint)
                }
                .padding(.bottom, 12)
            }
        }
        .frame(height: artHeight + artistHeaderDrop(page))
    }

    /// The artist's name: Apple's title logo, a signature, or plain text.
    @ViewBuilder
    private func artistName(
        _ title: String, tint: ArtworkPalette.PageTint, width: CGFloat, artHeight: CGFloat
    ) -> some View {
        let size: CGFloat = isWide ? 52 : 36
        if let titleLogo, let logo = appleArt?.logo {
            artistLogo(titleLogo, logo: logo, title: title, width: width, artHeight: artHeight)
        } else if let signature = artistSignature, signature.artistName == title {
            VStack(alignment: isWide ? .leading : .center, spacing: 3) {
                signatureImage(signature) {
                    Text(title).scaledFont(size: size, weight: .bold, relativeTo: .largeTitle)
                }
                .frame(maxWidth: 320, maxHeight: 84, alignment: isWide ? .leading : .center)
                .accessibilityLabel("Artist signature for \(title)")
                Text("Signed by \(title)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            Text(title)
                .scaledFont(size: size, weight: .bold, relativeTo: .largeTitle)
                .multilineTextAlignment(isWide ? .leading : .center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
                // A two-line name reaches up into the photo.
                .shadow(color: tint.wash.opacity(0.9), radius: 14)
        }
    }

    private func artistPills(_ page: DetailPageModel, tint: ArtworkPalette.PageTint) -> some View {
        HStack(spacing: 12) {
            PlayPill(
                iconOnly: false, isPlaying: controller.isPlaybackContextPlaying(browseId),
                fill: playColor(tint), label: colorScheme == .dark ? .black : .white
            ) { playContext(page) }
            ShufflePill { playContext(page, shuffled: true) }
        }
    }

    /// The phone's controls: a large Play in the middle with Shuffle and
    /// Subscribe either side, as upstream and Apple Music have them. With
    /// nothing to play, Subscribe is the one action, so it is spelled out
    /// rather than left as a lone star.
    @ViewBuilder
    private func compactArtistActions(_ page: DetailPageModel, tint: ArtworkPalette.PageTint) -> some View {
        if isDevice {
            // Files have no channel to subscribe to.
            artistPills(page, tint: tint)
        } else if !page.songs.isEmpty {
            HStack(spacing: 24) {
                CircleIconButton(icon: Image(.bchShuffle), label: String(localized: "Shuffle"), size: 52, glass: true) {
                    playContext(page, shuffled: true)
                }
                PlayCircle(
                    isPlaying: controller.isPlaybackContextPlaying(browseId), size: 70, color: playColor(tint)
                ) { playContext(page) }
                // A guest sees Subscribe dimmed rather than missing, so Play
                // keeps the middle.
                subscribeCircle(page, tint: tint, size: 52)
            }
        } else if auth.signedIn, let subscription = page.subscription {
            let subscribed = subscriptionOverride ?? subscription.subscribed
            Button {
                Task { await toggleSubscription(subscription, artistName: page.title) }
            } label: {
                Label(subscribed ? "Unsubscribe" : "Subscribe", systemImage: subscribed ? "star.fill" : "star")
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 22)
                    .frame(height: 46)
                    .chromeGlass(in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(subscribing)
        }
    }

    private func subscribeCircle(_ page: DetailPageModel, tint: ArtworkPalette.PageTint, size: CGFloat) -> some View {
        let subscription = auth.signedIn ? page.subscription : nil
        let subscribed = subscription.map { subscriptionOverride ?? $0.subscribed } ?? false
        return CircleIconButton(
            icon: Image(systemName: subscribed ? "star.fill" : "star"),
            label: subscribed ? String(localized: "Unsubscribe") : String(localized: "Subscribe"),
            size: size,
            glass: true,
            active: subscribed,
            activeColor: tint.accent,
            disabled: subscription == nil || subscribing
        ) {
            if let subscription {
                Task { await toggleSubscription(subscription, artistName: page.title) }
            }
        }
    }

    /// A release header: the sleeve centred on its own shadow, the title, a
    /// tappable credit, the "year · songs · length" line, then Play and Shuffle.
    ///
    /// This is the layout for both an album and a playlist, at every width —
    /// Apple Music centres the sleeve on a phone and on a Mac alike; only the
    /// sleeve and the controls' shape change with the room available.
    private func releaseHeader(
        _ page: DetailPageModel,
        tint: ArtworkPalette.PageTint,
        width: CGFloat
    ) -> some View {
        let lines = headerLines(page)
        // Only an album borrows its first track's artist when the header names
        // nobody: a playlist's first song is not its author.
        let borrowsCredit = lines.credit.isEmpty && kind(of: page) == .album
        let credit = borrowsCredit ? (page.songs.first?.artist ?? "") : lines.credit
        let artistId = kind(of: page) == .album ? page.songs.first?.artistId : nil
        let sleeve = releaseSleeve(width)
        let info = releaseInfoLine(page)

        return VStack(spacing: 14) {
            ZStack {
                ArtworkView(url: page.thumbnailUrl, data: headerArt, side: sleeve)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.24), radius: 18, y: 9)
                if let canvasURL {
                    CanvasPlayer(url: canvasURL, fallbackURL: canvasFallbackURL, isPlaying: true)
                        .frame(width: sleeve, height: sleeve)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }

            VStack(spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(page.title.isEmpty ? initialTitle : page.title)
                        .font(.largeTitle.bold())
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                    if page.isExplicit == true {
                        ExplicitMark(color: .secondary, size: 18)
                    }
                }

                if !credit.isEmpty {
                    if let artistId {
                        PushLink(destination: DetailView(browseId: artistId, initialTitle: credit)) {
                            Text(credit)
                                .font(.title3)
                                .foregroundStyle(tint.accent)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(credit)
                            .font(.title3)
                            .foregroundStyle(tint.accent)
                            .lineLimit(1)
                    }
                }

                if !info.isEmpty {
                    Text(info)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 8)

            if !page.songs.isEmpty {
                actionRow(page, tint: tint)
                    .padding(.top, 6)
            } else if kind(of: page) == .playlist {
                // Nothing to play, but an empty playlist is still one to
                // rename or delete — and empty is when that is usually wanted.
                releaseMoreMenu(page)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, isWide ? 24 : 10)
        .padding(.bottom, 22)
    }

    /// The header's controls.
    ///
    /// A release on a wide window gets the two capsules Apple Music uses; a
    /// phone gets the circular pair, which keeps the row inside a 375pt screen
    /// at any text size. An artist's page has its own (`artistHeader`).
    private func actionRow(
        _ page: DetailPageModel,
        tint: ArtworkPalette.PageTint
    ) -> some View {
        HStack(spacing: 12) {
            if isWide {
                ShufflePill {
                    playContext(page, shuffled: true)
                }
                PlayPill(iconOnly: false, isPlaying: controller.isPlaybackContextPlaying(listID)) {
                    playContext(page)
                }
            } else {
                CircleIconButton(icon: Image(.bchShuffle), label: String(localized: "Shuffle")) {
                    playContext(page, shuffled: true)
                }
                PlayPill(iconOnly: true, isPlaying: controller.isPlaybackContextPlaying(listID)) {
                    playContext(page)
                }
            }

            if auth.signedIn, page.libraryPlaylistId != nil {
                CircleIconButton(
                    icon: Image(systemName: saved ? "checkmark" : "plus"),
                    label: saved ? String(localized: "Remove from Library") : String(localized: "Add to Library"),
                    active: saved,
                    activeColor: tint.accent,
                    disabled: saving
                ) {
                    Task { await toggleSave(page) }
                }
            }

            CircleIconButton(
                icon: Image(systemName: searching ? "xmark" : "magnifyingglass"),
                label: searching ? String(localized: "Close search") : String(localized: "Search this list"),
                active: searching,
                activeColor: tint.accent
            ) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if searching { filter = "" }
                    searching.toggle()
                }
            }

            // A phone's row is full; there it is in the menu beside this.
            if isWide, canSort(page) {
                CircleMenuButton(
                    label: String(localized: "Sort"), icon: "arrow.up.arrow.down",
                    busy: sorting, activeColor: sort == .playlist ? nil : tint.accent
                ) { sortPicker }
            }

            releaseMoreMenu(page)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    /// Only a playlist: an album's running order is part of it.
    private func canSort(_ page: DetailPageModel) -> Bool {
        kind(of: page) == .playlist && !isDevice && (page.songs.count > 1 || hasMoreSongs)
    }

    private var sortPicker: some View {
        Picker("Sort by", selection: $sort) {
            ForEach(TrackSort.allCases) { Text($0.rawValue.localizedLabel).tag($0) }
        }
        // The menu it is in already says what it is for.
        .pickerStyle(.inline)
        .labelsHidden()
    }

    /// The songs as they are shown and played.
    private func arranged(_ page: DetailPageModel) -> [DetailPageModel.SongPayload] {
        sortedSongs ?? page.songs
    }

    /// What this list plays as. In another order it is a list of its own: the
    /// player keeps the one it is playing, and this page follows that.
    private var listID: String { sortedSongs == nil ? browseId : "\(browseId)#\(sort.rawValue)" }

    private struct SortRequest: Hashable {
        let sort: TrackSort
        let page: UUID
        let songs: Int
    }

    /// Puts the playlist in the chosen order, reading the rest of a long one
    /// first: the first page sorted would be neither its start nor its end.
    private func arrange() async {
        guard sort != .playlist, let page, canSort(page) else {
            sortedSongs = nil
            return
        }
        let request = pageRequestID
        let generation = PageSession.generation()
        var songs = page.songs
        var known = Set(songs.map(\.videoId))
        var token = continuation
        sorting = token?.isEmpty == false
        defer { if !Task.isCancelled { sorting = false } }
        while let next = token, !next.isEmpty {
            do {
                let extra = try await InnertubeDetail.shared.more(token: next)
                guard !Task.isCancelled, request == pageRequestID, generation == PageSession.generation() else { return }
                let additions = extra.songs.filter { known.insert($0.videoId).inserted }
                songs += additions
                token = extra.continuation == next || additions.isEmpty ? nil : extra.continuation
            } catch {
                guard !Task.isCancelled, request == pageRequestID else { return }
                toast.show(String(localized: "Couldn't load \(page.title)"), kind: .failure)
                sort = .playlist
                return
            }
        }
        withAnimation(.easeInOut(duration: 0.2)) { sortedSongs = sort.applied(to: songs) }
        // The page has them all now, unless the player is the one filling it.
        if songs.count > page.songs.count, !controller.ownsPlaybackContextWindow(browseId), var whole = self.page {
            whole.songs = songs
            whole.continuation = nil
            continuation = nil
            self.page = whole
        }
    }

    /// Plays or pauses this page as a context, with the current shuffle state.
    private func playContext(_ page: DetailPageModel, shuffled: Bool = false) {
        let entries = isDevice
            ? deviceTracks.map(QueueEntry.from)
            : arranged(page).map { toEntry($0, fallbackArt: fallbackArt(page)) }
        if shuffled {
            controller.play(
                entries, context: page.title, contextID: listID,
                shuffleRequested: true, shuffleStart: true,
                boundedContext: true, continuationToken: handoffContinuation(page)
            )
        } else {
            controller.togglePlaybackContext(
                entries, title: page.title, contextID: listID,
                shuffleRequested: controller.shuffleEnabled,
                continuationToken: handoffContinuation(page)
            )
        }
    }

    /// An artist's overflow: the page's own actions, none of which belong in the
    /// top bar because the bar is about the page and this is about the artist.
    /// A release's overflow: the queue rows upstream's page-level sheet keeps
    /// (MainActivity.kt:3855, `fromCard = false` — play next and add to queue
    /// without taking over playback), the collection's download state, and
    /// for a playlist of one's own the management rows.
    private func releaseMoreMenu(_ page: DetailPageModel) -> some View {
        CircleMenuButton(label: String(localized: "More actions")) {
            Button("Play Next") {
                controller.playNext(arranged(page).map { toEntry($0, fallbackArt: fallbackArt(page)) })
                toast.queueNotice(String(localized: "Playing next: \(page.title)"))
            }
            .disabled(page.songs.isEmpty)
            Button("Add to Queue") {
                let songs = arranged(page)
                for entry in songs.map({ toEntry($0, fallbackArt: fallbackArt(page)) }) {
                    controller.addToQueue(entry)
                }
                toast.queueNotice(String(localized: "Added \(songs.count) tracks to the queue"))
            }
            .disabled(page.songs.isEmpty)
            if !isWide, canSort(page) {
                Menu("Sort by", systemImage: "arrow.up.arrow.down") { sortPicker }
            }
            if auth.signedIn, !page.songs.isEmpty,
               kind(of: page) == .album || kind(of: page) == .playlist {
                Button("Add to Playlist…", systemImage: "music.note.list") {
                    if hasMoreSongs {
                        Task { await addWholeListToPlaylist(title: page.title) }
                    } else {
                        appModel.playlistPicker = PlaylistPickerRequest(
                            videoIds: page.songs.map(\.videoId), title: page.title,
                            covers: [page.thumbnailUrl]
                        )
                    }
                }
            }
            Button(pinned ? "Unpin" : "Pin") {
                if PlaylistPinning.toggle(browseId: browseId) {
                    pinned.toggle()
                } else {
                    appModel.pinLimitAlert = true
                }
            }
            CollectionDownloadActions(browseId: browseId, title: page.title)
            if kind(of: page) == .playlist, page.playlistOwned == true {
                // Reordering is EditMode's drag, which is iOS-only; the Mac
                // list reorders by click-to-move and needs no door to it.
                #if os(iOS)
                Button("Reorder Songs") {
                    sort = .playlist
                    editMode = .active
                }
                .disabled(page.songs.isEmpty)
                #endif
                Button("Rename Playlist…") {
                    renameTitle = page.title
                    renamePresented = true
                }
                Button("Privacy: \(privacy.capitalized)") {
                    privacyPresented = true
                }
                Button("Remove Duplicates") {
                    Task { await removeDuplicates(page) }
                }
                Button("Delete Playlist", role: .destructive) {
                    confirmDelete(page)
                }
            }
        }
    }

    private func confirmDelete(_ page: DetailPageModel) {
        toast.requestConfirmation(ConfirmationRequest(
            title: String(localized: "Delete this playlist?"),
            message: String(localized: "“\(page.title)” will be removed from your YouTube Music account. This cannot be undone."),
            confirm: String(localized: "Delete Playlist")
        ) {
            Task { await deletePlaylist(page) }
        })
    }

    /// Deletes an owned playlist and leaves the dead page behind it.
    private func deletePlaylist(_ page: DetailPageModel) async {
        if let failure = await LibraryActions.deletePlaylist(playlistId: browseId) {
            toast.show(String(localized: "Couldn't delete it — \(failure)"), kind: .failure)
            return
        }
        NotificationCenter.default.post(name: .libraryPlaylistsChanged, object: nil)
        // The Mac's split view has no stack to pop: its detail column keeps the
        // deleted page unless the shell moves the sidebar selection. Carry the
        // id so only the page that was deleted is replaced.
        NotificationCenter.default.post(
            name: .playlistDeleted, object: nil, userInfo: ["browseId": browseId]
        )
        toast.show(String(localized: "Deleted \(page.title)"))
        dismiss()
    }

    /// Sleek inline filter bar displayed when searching is toggled on.
    private func searchField(tint: ArtworkPalette.PageTint) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
            TextField("Search this list", text: $filter)
                .textFieldStyle(.plain)
            if !filter.isEmpty {
                Button {
                    filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        }
        .chromeGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
    }

    /// "About the artist" / "About the album". An artist's section also holds
    /// the subscriber and listener counts, so a page with no blurb still gets
    /// it; the signature goes here only when the header could not show it.
    @ViewBuilder
    private func aboutSection(_ page: DetailPageModel, tint: ArtworkPalette.PageTint, isArtist: Bool) -> some View {
        let desc = page.description.flatMap { $0.isEmpty ? nil : $0 }
        let hasStats = isArtist && (page.subscriberCountText != nil || page.monthlyListenerCount != nil)
        let title = page.title.isEmpty ? initialTitle : page.title
        let footerSignature = isArtist && titleLogo != nil ? artistSignature : nil
        if kind(of: page) != .playlist, desc != nil || hasStats || footerSignature != nil {
            VStack(alignment: .leading, spacing: 10) {
                Text(isArtist ? "About the artist" : "About the album")
                    .font(Theme.Fonts.sectionTitle)
                if let desc {
                    // A biography runs to screens of text; an artist's opens on
                    // request, as an album's shorter note need not.
                    let collapses = isArtist && desc.count > 280
                    Text(desc)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(collapses && !aboutExpanded ? 5 : nil)
                        .textSelection(.enabled)
                    if collapses {
                        Button(aboutExpanded ? "Less" : "More") {
                            withAnimation(.easeInOut(duration: 0.2)) { aboutExpanded.toggle() }
                        }
                        .buttonStyle(.plain)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(tint.accent)
                    }
                }
                if hasStats {
                    artistStatsRow(page: page)
                        .padding(.top, 2)
                }
                if let signature = footerSignature {
                    signatureImage(signature) { Color.clear }
                    .frame(maxWidth: 260, maxHeight: 100, alignment: .leading)
                    .accessibilityLabel("Artist signature for \(signature.artistName)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 28)
        }
    }

    /// Upstream's `ArtistStatsRow`: the two counts under the About text.
    ///
    /// YouTube sends either the bare count or the count with its label, in the
    /// listener's language. Keeping only the first word turned "1,2 Mio.
    /// Abonnenten" into "1,2", so a labelled count is shown as it came.
    private func artistStatsRow(page: DetailPageModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let sub = page.subscriberCountText, !sub.isEmpty {
                statLine(
                    icon: "person.2.fill",
                    text: isBareCount(sub) ? String(localized: "\(sub) subscribers") : sub
                )
            }
            if let monthly = page.monthlyListenerCount, !monthly.isEmpty {
                let count = monthly.replacingOccurrences(of: "monthly audience", with: "")
                    .trimmingCharacters(in: .whitespaces)
                statLine(
                    icon: "waveform",
                    text: isBareCount(count) ? String(localized: "\(count) monthly listeners") : monthly
                )
            }
        }
    }

    /// "12.3M" or "1,2 Mio.", rather than "1.2M subscribers".
    private func isBareCount(_ text: String) -> Bool {
        text.filter(\.isLetter).count <= 5
    }

    private func statLine(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(text)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    /// The artist photo filling the page's width, and Apple's looping video
    /// over it once it has a frame to show.
    private func heroImage(url: String?, width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Color.secondary.opacity(heroPhoto == nil ? 0.15 : 0)
            if let photo = heroPhoto ?? url.flatMap({ ArtworkCache.shared.get($0) }) {
                heroFill(aspect: photo.size.width / max(photo.size.height, 1), width: width, height: height) {
                    #if os(iOS)
                    Image(uiImage: photo).resizable()
                    #else
                    Image(nsImage: photo).resizable()
                    #endif
                }
                .id(ObjectIdentifier(photo))
                .transition(.opacity)
            }
            if let video = appleArt?.video, artistVideoAllowed {
                heroFill(aspect: 1, width: width, height: height) {
                    CanvasPlayer(url: video, isPlaying: heroOnScreen)
                }
            }
        }
        .frame(height: height)
        .clipped()
    }

    /// Fills the hero from a picture of any shape. What a wide window has to
    /// cut comes mostly off the foot: a portrait's face is in its upper half.
    private func heroFill<Content: View>(
        aspect: CGFloat, width: CGFloat, height: CGFloat, @ViewBuilder content: () -> Content
    ) -> some View {
        let full = width / aspect >= height
            ? CGSize(width: width, height: width / aspect)
            : CGSize(width: height * aspect, height: height)
        return content()
            .frame(width: full.width, height: full.height)
            .offset(y: (full.height - height) * 0.2)
            .frame(width: width, height: height)
    }

    private var artistVideoAllowed: Bool { !artistVideoOff && NetworkQuality.shared.canvasAllowed }

    /// The video rests once it is scrolled away or the Mac's player covers it.
    private var heroOnScreen: Bool {
        #if os(macOS)
        !scrolledPastHeader && !appModel.nowPlayingPresented
        #else
        !scrolledPastHeader
        #endif
    }

    /// Apple's title logo in place of the name. Bounded in height as well as
    /// width: a logo set on three lines would otherwise cover the photo.
    private func artistLogo(
        _ image: PlatformImage, logo: AppleArtistArt.Picture,
        title: String, width: CGFloat, artHeight: CGFloat
    ) -> some View {
        let widest = min(width * (isWide ? 0.5 : 0.82), 520)
        let height = min(widest / logo.aspect, artHeight * 0.3)
        // Most logos are white, made for a dark photo. One that would vanish
        // into the page takes the text colour instead.
        let light = logo.background.map { ArtworkPalette.luminance(rgb: $0) } ?? 1
        let recolour = colorScheme == .dark ? light < 0.2 : light > 0.35
        return Group {
            #if os(iOS)
            Image(uiImage: image).renderingMode(recolour ? .template : .original).resizable()
            #else
            Image(nsImage: image).renderingMode(recolour ? .template : .original).resizable()
            #endif
        }
        .foregroundStyle(.primary)
        .frame(width: height * logo.aspect, height: height)
        .shadow(color: tintShadow, radius: 14)
        .accessibilityElement()
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
        .transition(.opacity)
    }

    private var tintShadow: Color { (colorScheme == .dark ? Color.black : .white).opacity(0.35) }

    /// A signature drawn in the page's text colour. A drawing is recoloured; a
    /// scan has paper behind the ink, which blending removes.
    private func signatureImage<Placeholder: View>(
        _ signature: ArtistSignature, @ViewBuilder placeholder: @escaping () -> Placeholder
    ) -> some View {
        AsyncImage(url: signature.imageURL) { image in
            if signature.isSVG {
                image.resizable().renderingMode(.template).scaledToFit().foregroundStyle(.primary)
            } else if colorScheme == .dark {
                image.resizable().scaledToFit().grayscale(1).colorInvert().blendMode(.screen)
            } else {
                image.resizable().scaledToFit().grayscale(1).blendMode(.multiply)
            }
        } placeholder: {
            placeholder()
        }
    }

    /// Apple's own colour for the artist's Play button on a dark page. On a
    /// pale one that colour is often white, a hole in the page, so light mode
    /// takes the photo's.
    private func playColor(_ tint: ArtworkPalette.PageTint) -> Color {
        guard colorScheme == .dark else { return tint.accent }
        guard let key = appleArt?.keyColor, ArtworkPalette.luminance(rgb: key) > 0.18 else { return .white }
        return ArtworkPalette.color(rgb: key)
    }

    private func pageWash(tint: ArtworkPalette.PageTint, isArtist: Bool) -> some View {
        ZStack(alignment: .top) {
            Rectangle().fill(.background)
            LinearGradient(
                colors: isArtist
                    ? [tint.wash, tint.wash, tint.wash.opacity(0.7)]
                    : [tint.wash, tint.wash.opacity(0.35), Color.clear],
                startPoint: .top,
                endPoint: .bottom
            )
            // An artist's photo fades into this colour halfway down the window,
            // so there it runs the whole height rather than fading first.
            .frame(height: isArtist ? nil : 520)
            // Over a whole window a light wash is a coloured page; a trace of
            // it keeps the text and the accent readable.
            .opacity(isArtist && colorScheme == .light ? 0.38 : 1)
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }

    /// The sleeve size a release header uses at this window width.
    private func releaseSleeve(_ width: CGFloat) -> CGFloat {
        isWide ? 240 : min(210, max(140, width * 0.5))
    }

    /// "2023 · 12 songs · 48 minutes" — the line under a release's credit.
    ///
    /// The year comes from the subtitle YouTube already sends; the count and the
    /// length are this page's own rows, so a playlist shows its real running
    /// time rather than a catalogue figure (F10).
    private func releaseInfoLine(_ page: DetailPageModel) -> String {
        let songs = page.songs
        let partial = hasMoreSongs
        var pieces: [String] = []
        if let year = releaseYear(page) { pieces.append(year) }
        if !songs.isEmpty {
            // A long playlist arrives a page at a time. Until the last page has
            // landed, the count is "at least this many" and the length is a
            // fragment, so neither is presented as if it were the total.
            pieces.append(partial
                ? String(localized: "\(songs.count)+ songs")
                : Counted.songs(songs.count))
            if !partial {
                let total = songs.reduce(0) { $0 + durationToSeconds($1.durationText) }
                if total > 0 { pieces.append(lengthText(total)) }
            }
        }
        return pieces.joined(separator: " · ")
    }

    /// Whether YouTube still has rows for this page that haven't been fetched.
    ///
    /// The detail page loads one page and asks for the next when the list is
    /// scrolled to its end, so the songs in memory are a window onto the
    /// playlist until this is false.
    private var hasMoreSongs: Bool {
        !(continuation ?? "").isEmpty
    }

    /// The four-digit year in a page subtitle, when it has one.
    private func releaseYear(_ page: DetailPageModel) -> String? {
        page.subtitle
            .split(whereSeparator: { $0 == "•" || $0 == "·" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.count == 4 && $0.allSatisfy(\.isNumber) }
    }

    /// "48 minutes", or "1 hour 12 minutes" past the hour.
    private func lengthText(_ seconds: Int) -> String {
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 3_600 ? [.minutes] : [.hours, .minutes]
        return Duration.seconds(seconds / 60 * 60).formatted(.units(allowed: units, width: .wide))
    }

    /// The release an artist's page opens with, and the shelf it came from when
    /// that shelf exists only to announce it.
    private func latestRelease(_ page: DetailPageModel) -> (card: ShelfCard, shelf: FeedShelf?)? {
        if let named = page.sections.first(where: {
            !$0.items.isEmpty && $0.title.localizedCaseInsensitiveContains("latest release")
        }) { return (named.items[0], named) }
        // In another language, by its shape: one release on its own, ahead of
        // the shelves that list them all.
        let releases = page.sections.filter { $0.items.first?.browseId?.hasPrefix("MPRE") == true }
        if releases.count > 1, releases[0].items.count == 1 { return (releases[0].items[0], releases[0]) }
        // Otherwise the newest by the year on its card. Ties keep YouTube's own
        // order, which lists albums first.
        var newest: (card: ShelfCard, year: Int)?
        for card in page.sections.flatMap(\.items) where card.browseId?.hasPrefix("MPRE") == true {
            let year = releaseYear(card)
            if year > (newest?.year ?? -1) { newest = (card, year) }
        }
        return newest.map { ($0.card, nil) }
    }

    private func releaseYear(_ card: ShelfCard) -> Int {
        guard let match = card.subtitle?.firstMatch(of: #/\b(19|20)\d{2}\b/#) else { return 0 }
        return Int(match.0) ?? 0
    }

    /// The cards a shelf should draw. A shelf that only announces the latest
    /// release does not repeat the card under the header; the shelves that
    /// list every release still do, because the listener looks for it there.
    private func carouselItems(_ shelf: FeedShelf, announced: FeedShelf?) -> [ShelfCard] {
        shelf.id == announced?.id ? Array(shelf.items.dropFirst()) : shelf.items
    }

    /// The promoted latest release: sleeve, title, credit, tappable through to
    /// the release's own page.
    @ViewBuilder
    private func latestReleaseCard(_ card: ShelfCard) -> some View {
        HStack(spacing: 14) {
            if let id = card.browseId, !id.isEmpty {
                PushLink(destination: DetailView(browseId: id, initialTitle: card.title)) {
                    latestReleaseBody(card)
                }
                .buttonStyle(.plain)
            } else {
                latestReleaseBody(card)
            }

            // The save circle is a sibling of the link, never inside its label:
            // a Button nested in a NavigationLink label is unreliable (the tap
            // opens the release or is swallowed), so the circle sits beside it.
            if auth.signedIn, latestReleaseLibraryId != nil {
                CircleIconButton(
                    icon: Image(systemName: latestReleaseSaved ? "checkmark" : "plus"),
                    label: latestReleaseSaved ? String(localized: "Remove from Library") : String(localized: "Add to Library"),
                    size: 40,
                    active: latestReleaseSaved,
                    disabled: savingLatestRelease
                ) {
                    Task { await toggleLatestReleaseSave() }
                }
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .shelfCardContextMenu(card)
    }

    private func latestReleaseBody(_ card: ShelfCard) -> some View {
        HStack(spacing: 14) {
            ArtworkView(url: card.thumbnailUrl, data: nil, side: 88)
                // Concentric with the panel: its corner less the inset.
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text("Latest Release")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .tracking(0.6)
                    .textCase(.uppercase)
                Text(card.title)
                    .font(.headline)
                    .lineLimit(2)
                if let subtitle = card.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Image(.bchChevronRight)
                .resizable()
                .scaledToFit()
                .frame(width: 12)
                .foregroundStyle(.tertiary)
        }
        .contentShape(.rect)
    }

    /// Upstream's `playtimeSummary`: "16 songs, 48 minutes"
    private func playtimeSummary(_ songs: [DetailPageModel.SongPayload]) -> String {
        // Same rule as the header: a partial list gets a floor, not a total.
        if hasMoreSongs {
            return String(localized: "\(songs.count)+ songs")
        }
        let count = Counted.songs(songs.count)
        let totalSeconds = songs.reduce(0) { sum, s in
            sum + durationToSeconds(s.durationText)
        }
        let minutes = totalSeconds / 60
        guard minutes > 0 else { return count }
        return "\(count), \(lengthText(totalSeconds))"
    }

    private func durationToSeconds(_ text: String?) -> Int {
        guard let text else { return 0 }
        let parts = text.split(separator: ":").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        switch parts.count {
        case 2: return parts[0] * 60 + parts[1]
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default: return 0
        }
    }

    @ViewBuilder
    private func trackList(_ page: DetailPageModel, width: CGFloat) -> some View {
        let fallback = page.thumbnailUrl
        let all = arranged(page)
        let songs = all.filter {
            filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) || $0.artist.localizedCaseInsensitiveContains(filter)
        }
        let owned = page.playlistOwned == true && filter.isEmpty && sortedSongs == nil

        if isDevice {
            deviceSongList
        } else if kind(of: page) == .artist {
            VStack(alignment: .leading, spacing: 8) {
                Text("Top songs")
                    .font(Theme.Fonts.sectionTitle)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                artistTopSongs(page, songs: songs, width: width, fallback: fallback)
            }
        } else if owned {
                List {
                    ForEach(Array(songs.enumerated()), id: \.offset) { index, song in
                        SongRow(
                            entry: toEntry(song, fallbackArt: fallback),
                            play: {
                                controller.play(
                                    page.songs.map { toEntry($0, fallbackArt: fallback) },
                                    at: page.songs.firstIndex(where: { $0.videoId == song.videoId }) ?? index,
                                    context: page.title, contextID: browseId,
                                    shuffleRequested: controller.shuffleEnabled,
                                    boundedContext: true, continuationToken: handoffContinuation(page)
                                )
                            },
                            playNext: { controller.playNext(toEntry(song, fallbackArt: fallback)) },
                            addToQueue: { controller.addToQueue(toEntry(song, fallbackArt: fallback)) },
                            playlistBrowseId: browseId,
                            playlistOwned: true
                        )
                        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                        .listRowBackground(Color.clear)
                        .onAppear {
                            if song.videoId == songs.last?.videoId {
                                requestMoreIfNeeded()
                            }
                        }
                    }
                    .onMove { source, dest in
                        Task { await reorder(from: source, to: dest) }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollDisabled(true)
                .frame(minHeight: CGFloat(max(songs.count, 1)) * 58)
                #if os(iOS)
                // Owned playlists are reorderable, so they get a real edit mode
                // with an explicit Reorder control rather than being permanently
                // in one — see the note in `NowPlayingView.UpNextPane`.
                .environment(\.editMode, $editMode)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if songs.count > 1 {
                        HStack {
                            Spacer()
                            Button(editMode == .active ? "Done" : "Reorder") {
                                withAnimation {
                                    editMode = editMode == .active ? .inactive : .active
                                }
                            }
                            .font(.callout)
                            .padding(.trailing, 16)
                            .padding(.bottom, 4)
                        }
                    }
                }
                #endif
                // ↑/↓ walk this page's tracks, so a release can be read without
                // reaching for the mouse: the keyboard focus follows the selection
                // and Return plays whatever the arrows landed on.
                .rowKeyboardNavigation(ids: songs.map { toEntry($0, fallbackArt: fallback).id })
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(songs.enumerated()), id: \.element.rowID) { index, song in
                        SongRow(
                            entry: toEntry(song, fallbackArt: fallback),
                            play: {
                                controller.play(
                                    all.map { toEntry($0, fallbackArt: fallback) },
                                    at: all.firstIndex(where: { $0.rowID == song.rowID }) ?? index,
                                    context: page.title, contextID: listID,
                                    shuffleRequested: controller.shuffleEnabled,
                                    boundedContext: true, continuationToken: handoffContinuation(page)
                                )
                            },
                            playNext: { controller.playNext(toEntry(song, fallbackArt: fallback)) },
                            addToQueue: { controller.addToQueue(toEntry(song, fallbackArt: fallback)) },
                            playlistBrowseId: browseId,
                            playlistOwned: page.playlistOwned == true
                        )
                        .onAppear {
                            if sortedSongs == nil, song.videoId == songs.last?.videoId {
                                requestMoreIfNeeded()
                            }
                        }
                    }
                }
                .rowKeyboardNavigation(ids: songs.map { toEntry($0, fallbackArt: fallback).id })
            }
    }

    /// Every song this device has by the artist, not only a top few: they are
    /// the listener's own files.
    private var deviceSongList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Songs")
                .font(Theme.Fonts.sectionTitle)
                .padding(.horizontal, 12)
                .padding(.top, 8)
            LazyVStack(spacing: 0) {
                ForEach(Array(deviceTracks.enumerated()), id: \.element.id) { index, track in
                    SongRow(
                        entry: QueueEntry.from(track),
                        play: {
                            controller.play(
                                deviceTracks.map(QueueEntry.from), at: index,
                                context: initialTitle, contextID: browseId
                            )
                        },
                        playNext: { controller.playNext(QueueEntry.from(track)) },
                        addToQueue: { controller.addToQueue(QueueEntry.from(track)) }
                    )
                }
            }
            .rowKeyboardNavigation(ids: deviceTracks.map { QueueEntry.from($0).id })
        }
    }

    /// The artist's albums on this device, in the run every other shelf uses.
    private var deviceAlbumShelf: some View {
        let side: CGFloat = isWide ? 170 : 150
        return VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            Text("Albums")
                .font(Theme.Fonts.sectionTitle)
            ShelfScroller(inset: 28) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(deviceAlbums, id: \.name) { album in
                        PushLink {
                            LocalGroupPage(
                                title: album.name,
                                subtitle: "\(initialTitle) • \(Counted.songs(album.tracks.count))",
                                artwork: album.tracks.first?.artwork,
                                tracks: album.tracks,
                                contextID: "local-album:\(initialTitle):\(album.name)",
                                showsTrackNumbers: true
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                ArtworkView(url: album.tracks.first?.artworkURL, data: album.tracks.first?.artwork, side: side)
                                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                                    .padding(.bottom, 4)
                                Text(album.name)
                                    .font(.callout.weight(.semibold))
                                    .lineLimit(1)
                                Text(Counted.songs(album.tracks.count))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: side, alignment: .leading)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 8)
        .padding(.bottom, 20)
    }

    private var deviceAlbums: [(name: String, tracks: [LocalTrack])] {
        Dictionary(grouping: deviceTracks) { $0.album.isEmpty ? String(localized: "Unknown Album") : $0.album }
            .map { name, tracks in
                (name: name, tracks: tracks.sorted {
                    localTrackComesBefore(
                        trackNumber: $0.trackNumber, path: $0.path,
                        trackNumber: $1.trackNumber, path: $1.path
                    )
                })
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// An artist's top songs as upstream lays them out: columns of four, at most
    /// twenty songs, in a carousel that snaps column by column. The next column
    /// peeks in at the edge so the reader can tell there is more. A tap plays
    /// the twenty in order from that song.
    private func artistTopSongs(
        _ page: DetailPageModel,
        songs: [DetailPageModel.SongPayload],
        width: CGFloat,
        fallback: String?
    ) -> some View {
        let top = Array(songs.prefix(20))
        let room = min(width, Self.artistColumn) - 32
        // One column fills the width minus a peek on a phone; wider layouts
        // fit as many as there is room for. When they all fit, the songs are
        // shared evenly between them and the columns fill the width, so five
        // songs are three and two rather than four and one.
        let fitting = max(1, Int((room + 12) / 340))
        let allFit = fitting > 1 && top.count <= fitting * 4
        let rows = allFit ? max(1, Int((Double(top.count) / Double(fitting)).rounded(.up))) : 4
        let columns = stride(from: 0, to: top.count, by: rows).map { Array(top[$0..<min($0 + rows, top.count)]) }
        let columnWidth = allFit
            ? (room - 12 * CGFloat(fitting - 1)) / CGFloat(fitting)
            : min(max(room - 36, 260), 360)
        let queue = top.map { toEntry($0, fallbackArt: fallback) }
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(Array(columns.enumerated()), id: \.offset) { columnIndex, column in
                    VStack(spacing: 0) {
                        ForEach(Array(column.enumerated()), id: \.element.videoId) { rowIndex, song in
                            SongRow(
                                entry: toEntry(song, fallbackArt: fallback),
                                play: {
                                    controller.play(
                                        queue, at: columnIndex * rows + rowIndex,
                                        context: page.title, contextID: browseId,
                                        shuffleRequested: controller.shuffleEnabled,
                                        boundedContext: true, continuationToken: handoffContinuation(page)
                                    )
                                },
                                playNext: { controller.playNext(toEntry(song, fallbackArt: fallback)) },
                                addToQueue: { controller.addToQueue(toEntry(song, fallbackArt: fallback)) }
                            )
                        }
                    }
                    .frame(width: columnWidth, alignment: .top)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        // The track list is padded 16 on each side; the carousel runs to the
        // screen edge and insets its content instead, so columns scroll under
        // the margin rather than being clipped at it.
        .padding(.horizontal, -16)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }

    private func toEntry(_ s: DetailPageModel.SongPayload, fallbackArt: String? = nil) -> QueueEntry {
        s.asEntry(fallbackArt: fallbackArt)
    }

    private func fallbackArt(_ page: DetailPageModel) -> String? {
        page.thumbnailUrl
    }

    /// The suggested tracks worth showing: nothing already on the playlist,
    /// and narrowed by the in-page search exactly as the track list is —
    /// upstream filters `suggestedSongs` with the same query.
    private func visibleSuggestions(_ page: DetailPageModel) -> [DetailPageModel.SongPayload] {
        let inPlaylist = Set(page.songs.map { $0.videoId })
        return suggested.filter { song in
            !inPlaylist.contains(song.videoId)
                && (filter.isEmpty
                    || song.title.localizedCaseInsensitiveContains(filter)
                    || song.artist.localizedCaseInsensitiveContains(filter))
        }
    }

    /// One row under "Suggested" — a track YouTube offers to round the playlist
    /// out but that was never added. On a playlist of the listener's own the
    /// trailing plus is the point of the row: it files the track onto the
    /// playlist (upstream's `SuggestedSongRow` / `addSuggestedSong`).
    @ViewBuilder
    private func suggestedRow(_ song: DetailPageModel.SongPayload, page: DetailPageModel) -> some View {
        let entry = toEntry(song, fallbackArt: fallbackArt(page))
        let canAdd = kind(of: page) == .playlist && page.playlistOwned == true && auth.signedIn
        HStack(spacing: 8) {
            SongRow(
                entry: entry,
                play: { controller.playRadio(entry) },
                playNext: { controller.playNext(entry) },
                addToQueue: { controller.addToQueue(entry) }
            )
            if canAdd {
                Button {
                    Task { await addSuggested(song, to: page) }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                        .frame(width: 36, height: 36)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add \(song.title) to \(page.title)")
            }
        }
        .padding(.horizontal, 16)
    }

    /// Adds one of the suggested tracks to this playlist: out of the Suggested
    /// section and into the track list above it. Both halves, because either
    /// alone is a worse answer than doing nothing — only removing it reads as
    /// the track having been discarded, and only adding it leaves YouTube
    /// suggesting a track that is now in the playlist.
    private func addSuggested(_ song: DetailPageModel.SongPayload, to page: DetailPageModel) async {
        let playlistId = browseId.hasPrefix("VL") ? String(browseId.dropFirst(2)) : browseId
        let failure = await LibraryActions.addToPlaylist(playlistId: playlistId, videoIds: [song.videoId]).failure
        guard !Task.isCancelled else { return }
        if let failure {
            toast.show(String(localized: "Couldn't add it — \(failure)"), kind: .failure)
            return
        }
        suggested.removeAll { $0.videoId == song.videoId }
        var next = page
        if !next.songs.contains(where: { $0.videoId == song.videoId }) {
            next.songs.append(song)
        }
        self.page = next
        NotificationCenter.default.post(name: .libraryPlaylistsChanged, object: nil)
        toast.show(String(localized: "Added to \(page.title)"))
    }

    /// Fills the Suggested section from YouTube Music's radio for this
    /// playlist's own tracks when the page brought no suggestions of its own —
    /// upstream's `suggestFor`. YouTube's own suggestions arrive after the last
    /// page of a long playlist, so a playlist still filling in is given the
    /// chance to bring them first; the radio fill waits for the last page.
    private func fillRadioSuggestionsIfNeeded() {
        guard let page,
              kind(of: page) == .playlist,
              page.playlistOwned == true,
              auth.signedIn,
              suggested.isEmpty,
              !page.songs.isEmpty,
              !hasMoreSongs else { return }
        let songs = page.songs
        let generation = PageSession.generation()
        let request = pageRequestID
        Task { @MainActor in
            let picks = await PlaylistSuggestions.pick(playlist: songs)
            guard generation == PageSession.generation(), pageRequestID == request,
                  !Task.isCancelled, suggested.isEmpty else { return }
            suggested = picks
        }
    }

    private enum Kind { case album, artist, playlist, other }

    /// One shelf's "Show all" destination: a snapshot of the same cards the
    /// carousel drew, so the promoted latest release is not repeated in the
    /// grid (the carousel drops it; the shelf itself still carries it).
    private struct ShowAllGrid: Hashable {
        let title: String
        let items: [ShelfCard]
    }

    private func kind(of page: DetailPageModel) -> Kind {
        switch page.type?.uppercased() {
        case "ALBUM": return .album
        case "ARTIST": return .artist
        case "PLAYLIST": return .playlist
        default:
            if browseId.hasPrefix("UC") { return .artist }
            if browseId.hasPrefix("MPREb") || browseId.hasPrefix("OLAK") { return .album }
            if browseId.hasPrefix("VL") || browseId.hasPrefix("PL") { return .playlist }
            return .other
        }
    }

    /// Splits "Album • Artist • 2023" into the credit line and the metadata
    /// line Music shows under the title. Port of upstream `headerLines`.
    private func headerLines(_ page: DetailPageModel) -> (credit: String, meta: String) {
        let parts = page.subtitle
            .split(whereSeparator: { $0 == "•" || $0 == "·" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let words = PageWords.shared
        let year = parts.last { words.isYear(segment: $0) }
        let kindWord = parts.first { words.kind(segment: $0) != nil }
        // A playlist you own lists its privacy where others list an author;
        // it is not a name to credit or link.
        let credit = parts
            .filter { $0 != year && $0 != kindWord && !words.isPrivacy(segment: $0) }
            .joined(separator: ", ")
        // A page kept from before a language change still reads in the old one.
        let kindLabel = kindWord.flatMap(words.kind).map {
            ($0 == "ep" ? "EP" : $0.capitalized).localizedLabel
        } ?? {
            switch kind(of: page) {
            case .album: return String(localized: "Album")
            case .playlist: return String(localized: "Playlist")
            case .artist: return String(localized: "Artist")
            case .other: return nil
            }
        }()
        let count = page.songs.count
        let countText = count > 0 ? Counted.songs(count) : nil
        let meta = [kindLabel, year, countText].compactMap { $0 }.joined(separator: "  ·  ")
        return (credit, meta)
    }

    /// The artist photo fills the page's width, so a sleeve's 720 is soft on it.
    private static var heroPixels: Int { NetworkQuality.shared.constrained ? 720 : 1440 }

    /// Shows the artist's picture: Apple's portrait when it is known to be
    /// this artist, YouTube's photo until then and otherwise.
    private func loadArtistArt(_ page: DetailPageModel) async {
        let repository = AppleArtistArtRepository.shared
        var art = await repository.cached(browseId)
        if art == nil { await showHero(await pagePhoto(page), page: page) }
        if !NetworkQuality.shared.constrained {
            let releases = page.sections.flatMap(\.items).filter { $0.browseId?.hasPrefix("MPRE") == true }
            art = await repository.art(
                browseId: browseId, name: page.title.isEmpty ? initialTitle : page.title,
                titles: page.songs.map(\.title) + releases.map(\.title) + deviceTracks.map(\.album)
            ) ?? art
        }
        guard !Task.isCancelled else { return }
        if let art {
            // The logo first, so the name changes with the photo and not after.
            var logo: PlatformImage?
            if let source = art.logo, let data = await ArtworkRequests.shared.data(url: source.url(width: 1000, format: "png"), headers: [:]) {
                logo = await ArtworkCache.shared.decode(data, key: ArtworkCache.key(for: data, pixels: 1000), pixels: 1000)
            }
            guard !Task.isCancelled else { return }
            let portrait = await ArtworkRequests.shared.data(url: art.hero.url(width: Self.heroPixels, format: "jpg"), headers: [:])
            if await showHero(portrait, page: page, art: art, logo: logo) { return }
        }
        if heroPhoto == nil, !Task.isCancelled {
            await showHero(await pagePhoto(page), page: page)
        }
    }

    /// The page's own picture: YouTube's photo, or a cover from the artist's files.
    private func pagePhoto(_ page: DetailPageModel) async -> Data? {
        if let url = page.thumbnailUrl,
           let data = await ArtworkRequests.shared.data(url: SharedArtwork.sized(url, Self.heroPixels) ?? url, headers: [:]) {
            return data
        }
        return deviceTracks.lazy.compactMap(\.artwork).first
    }

    @discardableResult
    private func showHero(
        _ data: Data?, page: DetailPageModel, art: AppleArtistArt? = nil, logo: PlatformImage? = nil
    ) async -> Bool {
        guard let data else { return false }
        let pixels = Self.heroPixels
        guard let photo = await ArtworkCache.shared.decode(data, key: ArtworkCache.key(for: data, pixels: pixels), pixels: pixels) else { return false }
        var colors = await sampledColors(data, seed: page.title.hashValue)
        // The video is a different picture from the photo; the page matches
        // whichever is showing. A black or grey one says nothing about colour.
        if let background = art?.videoBackground, artistVideoAllowed, ArtworkPalette.isColourful(rgb: background) {
            colors = [ArtworkPalette.color(rgb: background)]
        }
        guard !Task.isCancelled else { return false }
        withAnimation(heroPhoto == nil ? nil : .easeInOut(duration: 0.35)) {
            headerArt = data
            headerColors = colors
            heroPhoto = photo
            appleArt = art
            titleLogo = logo
        }
        return true
    }

    private func sampledColors(_ data: Data?, seed: Int) async -> [Color]? {
        guard let data else { return nil }
        return await Task.detached { ArtworkPalette.from(data: data, seed: seed) }.value
    }

    private func loadHeaderArt(_ url: String?) async -> Data? {
        guard let url else { return nil }
        let sized = SharedArtwork.sized(url, 720) ?? url
        let headers = WebDavBridge.shared.playbackHeaders(fileUrl: sized)
        return await ArtworkRequests.shared.data(url: sized, headers: headers)
    }

    private func load(force: Bool = false) async {
        guard !isDevice else { return }
        let request = UUID(); pageRequestID = request
        let generation = PageSession.generation()
        loading = page == nil
        error = nil
        subscriptionOverride = nil
        // Offline-first: a collection saved to this device opens from the
        // store before the network answers, and the network replaces it only
        // when it succeeds (upstream e99edae0). Without this, a saved
        // playlist opened offline was an error page over songs that are on
        // the disk.
        if page == nil, !browseId.hasPrefix("UC"),
           let downloaded = DetailPageModel.downloadedCopy(browseId: browseId, from: DownloadStore.shared) {
            page = downloaded
            // The Save button keeps whatever the last page said until the
            // network answers: guessing here flickers a wrong state in.
            continuation = nil
            suggested = []
            loading = false
        }
        do {
            if browseId.hasPrefix("UC") {
                let result = try await InnertubeDetail.shared.browseArtist(browseId: browseId, force: force)
                guard generation == PageSession.generation(), pageRequestID == request, !Task.isCancelled else { return }
                page = result
                // An artist with releases but no songs is still an artist's
                // page; only an empty one is worth asking about another way.
                if result.songs.isEmpty, result.sections.isEmpty {
                    let result = try await InnertubeDetail.shared.browse(browseId: browseId, params: params, force: force)
                    guard generation == PageSession.generation(), pageRequestID == request, !Task.isCancelled else { return }
                    page = result
                }
            } else {
                let result = try await InnertubeDetail.shared.browse(browseId: browseId, params: params, force: force)
                guard generation == PageSession.generation(), pageRequestID == request, !Task.isCancelled else { return }
                page = result
            }
            saved = page?.librarySaved ?? false
            continuation = page?.continuation
            suggested = page?.suggestedSongs ?? []
        } catch {
            guard generation == PageSession.generation(), pageRequestID == request, !Task.isCancelled else { return }
            AuthController.reportIfSessionExpired(error)
            if page == nil { self.error = error.localizedDescription }
        }
        guard generation == PageSession.generation(), pageRequestID == request, !Task.isCancelled else { return }
        loading = false
        mirrorPlaybackContext()
        if error == nil { await DownloadStore.shared.syncIfOwned(browseId: browseId) }
        fillRadioSuggestionsIfNeeded()
    }

    /// The page has only the first rows of a long playlist, so the rest are
    /// read before the picker opens on a list that would be short.
    private func addWholeListToPlaylist(title: String) async {
        toast.queueNotice(String(localized: "Loading all songs…"))
        do {
            let videoIds = try await LibraryActions.collectionVideoIds(browseId: browseId)
            appModel.playlistPicker = PlaylistPickerRequest(videoIds: videoIds, title: title, covers: [page?.thumbnailUrl])
        } catch is CancellationError {
        } catch {
            toast.show(String(localized: "Couldn't load \(title)"), kind: .failure)
        }
    }

    private func loadMore() async {
        // The token is kept until a page actually arrives, because it is what the
        // retry and the "12+ songs" count both read. Clearing it before the await
        // made a slow page — and a failed one for ever — look like the end of the
        // playlist. `loadingMore` is what stops the last row asking twice.
        guard !loadingMore, !controller.ownsPlaybackContextWindow(browseId),
              let token = continuation, !token.isEmpty else { return }
        loadingMore = true
        defer { loadingMore = false }
        let generation = PageSession.generation()
        let request = pageRequestID
        guard let extra = try? await InnertubeDetail.shared.more(token: token),
              generation == PageSession.generation(), !Task.isCancelled,
              pageRequestID == request, !controller.ownsPlaybackContextWindow(browseId), var page else { return }
        var known = Set(page.songs.map(\.videoId))
        let additions = extra.songs.filter { known.insert($0.videoId).inserted }
        page.songs.append(contentsOf: additions)
        suggested.append(contentsOf: extra.suggestedSongs)
        continuation = extra.continuation == token || additions.isEmpty ? nil : extra.continuation
        page.continuation = continuation
        self.page = page
        // The last page may have brought YouTube's own suggestions with it;
        // only a page still without any gets the radio fill.
        fillRadioSuggestionsIfNeeded()
    }

    private func requestMoreIfNeeded() {
        guard !controller.ownsPlaybackContextWindow(browseId), loadMoreTask == nil else { return }
        loadMoreTask = Task { @MainActor in
            await loadMore()
            loadMoreTask = nil
        }
    }

    /// Playback becomes the sole owner of paging once this page starts a
    /// context. Cancelling an in-flight view request leaves the token intact;
    /// the controller takes that token and mirrors completed pages back here.
    private func handoffContinuation(_ page: DetailPageModel) -> String? {
        loadMoreTask?.cancel()
        loadMoreTask = nil
        loadingMore = false
        // Sorted, the list already has all of it.
        return sortedSongs == nil ? continuation : nil
    }

    private func mirrorPlaybackContext() {
        guard !isDevice, controller.ownsPlaybackContextWindow(browseId), var page else { return }
        page.songs = controller.playbackContextEntries.compactMap { entry in
            guard let videoId = entry.videoId else { return nil }
            return DetailPageModel.SongPayload(
                videoId: videoId,
                title: entry.title,
                artist: entry.artist,
                thumbnailUrl: entry.thumbnailUrl,
                durationText: entry.durationText,
                albumName: entry.albumName,
                isVideo: entry.isVideo,
                artistId: entry.artistId,
                albumId: entry.albumId,
                setVideoId: entry.setVideoId,
                isExplicit: entry.isExplicit
            )
        }
        continuation = controller.playbackContextContinuation
        page.continuation = continuation
        self.page = page
    }

    private func toggleSave(_ page: DetailPageModel) async {
        guard let pid = page.libraryPlaylistId else { return }
        guard !saving else { return }
        let generation = PageSession.generation()
        saving = true
        defer { saving = false }
        let wasSaved = saved
        let next = !wasSaved
        // Optimistic, like the subscribe button beside it: flip now so the
        // control answers instantly, and roll back if the server refuses.
        // Waiting on the network made the two library toggles disagree in feel.
        saved = next
        let failure = await LibraryActions.ratePlaylist(playlistId: pid, saved: next)
        guard generation == PageSession.generation(), !Task.isCancelled else { return }
        if let failure {
            saved = wasSaved
            toast.show(String(localized: "Couldn’t update library: \(failure)"), kind: .failure)
        }
    }

    /// Reads the latest release's library id + saved state by fetching its page,
    /// the same way upstream's `releaseLibraryState(browseId)` does. The full
    /// page is cached, so this costs nothing extra if the release is opened.
    private func loadLatestReleaseLibrary(_ card: ShelfCard) async {
        guard let browseId = card.browseId, !browseId.isEmpty else { return }
        let generation = PageSession.generation()
        let request = pageRequestID
        guard let result = try? await InnertubeDetail.shared.browse(browseId: browseId, force: false),
              generation == PageSession.generation(), pageRequestID == request, !Task.isCancelled else { return }
        latestReleaseLibraryId = result.libraryPlaylistId
        latestReleaseSaved = result.librarySaved ?? false
    }

    private func toggleLatestReleaseSave() async {
        guard let pid = latestReleaseLibraryId, !savingLatestRelease else { return }
        let generation = PageSession.generation()
        savingLatestRelease = true
        defer { savingLatestRelease = false }
        let wasSaved = latestReleaseSaved
        let next = !wasSaved
        latestReleaseSaved = next
        let failure = await LibraryActions.ratePlaylist(playlistId: pid, saved: next)
        guard generation == PageSession.generation(), !Task.isCancelled else { return }
        if let failure {
            latestReleaseSaved = wasSaved
            toast.show(String(localized: "Couldn’t update library: \(failure)"), kind: .failure)
        }
    }

    private func toggleSubscription(_ subscription: ArtistSubscriptionPayload, artistName: String) async {
        guard !subscribing else { return }
        let generation = PageSession.generation()
        subscribing = true
        defer { subscribing = false }
        let wasSubscribed = subscriptionOverride ?? subscription.subscribed
        let next = !wasSubscribed
        subscriptionOverride = next
        let failure = await LibraryActions.setSubscribed(channelId: subscription.channelId, subscribed: next)
        guard generation == PageSession.generation(), !Task.isCancelled else { return }
        if let failure {
            subscriptionOverride = wasSubscribed
            toast.show(String(localized: "Couldn’t update subscription: \(failure)"), kind: .failure)
        } else {
            toast.show(next ? String(localized: "Subscribed to \(artistName)") : String(localized: "Unsubscribed from \(artistName)"))
        }
    }

    private func setPrivacy(_ value: String) async {
        let previous = privacy
        privacy = value
        let failure = await LibraryActions.setPlaylistPrivacy(playlistId: browseId, privacy: value)
        // Never leave a playlist looking private that is not.
        if failure != nil, privacy == value { privacy = previous }
        toast.libraryEdit(failure)
    }

    private func removeDuplicates(_ page: DetailPageModel) async {
        let generation = PageSession.generation()
        let pairs = page.songs.compactMap { song -> (setVideoId: String, videoId: String)? in
            guard let setVideoId = song.setVideoId else { return nil }
            return (setVideoId, song.videoId)
        }
        let failure = await LibraryActions.removeDuplicates(playlistId: browseId, songs: pairs)
        guard generation == PageSession.generation(), !Task.isCancelled else { return }
        toast.libraryEdit(failure)
        guard failure == nil else { return }
        var seen = Set<String>()
        var kept: [DetailPageModel.SongPayload] = []
        for song in page.songs {
            if seen.insert(song.videoId).inserted { kept.append(song) }
        }
        var next = page
        next.songs = kept
        self.page = next
    }

    private func reorder(from source: IndexSet, to dest: Int) async {
        guard var page else { return }
        let before = page.songs.map(\.setVideoId)
        page.songs.move(fromOffsets: source, toOffset: dest)
        self.page = page
        guard let from = source.first else { return }
        let movedIndex = dest > from ? dest - 1 : dest
        guard page.songs.indices.contains(movedIndex), let setVideoId = page.songs[movedIndex].setVideoId else { return }
        let successor = page.songs.indices.contains(movedIndex + 1) ? page.songs[movedIndex + 1].setVideoId : nil
        let moved = page.songs.map(\.setVideoId)
        let failure = await LibraryActions.movePlaylistItem(playlistId: browseId, setVideoId: setVideoId, successorSetVideoId: successor)
        toast.libraryEdit(failure)
        // Back where it was, unless the list has changed again since.
        if failure != nil, var current = self.page, current.songs.map(\.setVideoId) == moved,
           Set(before).count == before.count {
            let rows = Dictionary(uniqueKeysWithValues: current.songs.map { ($0.setVideoId, $0) })
            current.songs = before.compactMap { rows[$0] }
            self.page = current
        }
    }

    private func loadCanvas(_ page: DetailPageModel) async {
        guard kind(of: page) == .album,
              NetworkQuality.shared.canvasAllowed else {
            canvasURL = nil
            canvasFallbackURL = nil
            return
        }
        let credit = headerLines(page).credit.ifBlank { page.songs.first?.artist ?? "" }
        let title = page.title
        let json: String? = await withCheckedContinuation { cont in
            CanvasBridge.shared.lookupAlbum(album: title, artist: credit, callback: DetailCanvasCB { cont.resume(returning: $0) })
        }
        guard let json, let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = (obj["url"] as? String).flatMap(URL.init(string:)) else { return }
        canvasURL = url
        canvasFallbackURL = (obj["fallbackUrl"] as? String).flatMap(URL.init(string:))
    }
}

private extension String {
    func ifBlank(_ fallback: () -> String) -> String {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback() : self
    }
}

private final class DetailCanvasCB: CanvasBridgeCanvasCallback {
    let handler: (String?) -> Void
    init(_ handler: @escaping (String?) -> Void) { self.handler = handler }
    func onResult(json: String?) { handler(json) }
}

/// The loading detail page, shaped like the one coming (upstream
/// `detailSkeleton(isArtist:)`): the sleeve or hero block at its real size
/// (`releaseSleeve`'s and the artist hero's own formulas), the title lines,
/// the action row's controls and the song rows beneath.
private struct DetailSkeleton: View {
    var isArtist: Bool
    var wide: Bool

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ScrollView {
                if isArtist {
                    artist(width: width, height: geo.size.height)
                } else {
                    release(width: width)
                }
            }
            .ignoresSafeArea(edges: isArtist ? .top : [])
            .scrollDisabled(true)
        }
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }

    /// `artistHeader`'s box: the hero at its real height, the name and the
    /// buttons where each width puts them, then "Top songs".
    private func artist(width: CGFloat, height: CGFloat) -> some View {
        let artHeight = min(width / 0.95, height * 0.55)
        return VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                SkeletonBlock(height: artHeight, cornerRadius: 0)
                    .mask {
                        LinearGradient(
                            stops: [.init(color: .black, location: 0.48), .init(color: .clear, location: 0.96)],
                            startPoint: .top, endPoint: .bottom
                        )
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                if wide {
                    VStack(alignment: .leading, spacing: 18) {
                        SkeletonBlock(height: 52, cornerRadius: 8)
                            .frame(width: min(width * 0.4, 320))
                        HStack(spacing: 12) {
                            Capsule().fill(.quaternary).frame(width: 112, height: 46)
                            Capsule().fill(.quaternary).frame(width: 124, height: 46)
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.bottom, 20)
                    .frame(maxWidth: DetailView.artistColumn, alignment: .leading)
                } else {
                    VStack(spacing: 20) {
                        SkeletonBlock(height: 36, cornerRadius: 8)
                            .frame(width: min(width * 0.5, 260))
                        HStack(spacing: 24) {
                            Circle().fill(.quaternary).frame(width: 52, height: 52)
                            Circle().fill(.quaternary).frame(width: 70, height: 70)
                            Circle().fill(.quaternary).frame(width: 52, height: 52)
                        }
                    }
                    .padding(.bottom, 12)
                }
            }
            .frame(height: artHeight + 96)

            VStack(alignment: .leading, spacing: 8) {
                SkeletonBlock(height: 20, cornerRadius: 6).frame(width: 110)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                VStack(spacing: 0) {
                    ForEach(0..<4, id: \.self) { _ in SkeletonSongRow() }
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: DetailView.artistColumn, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    /// `releaseHeader`'s stack: the sleeve (`releaseSleeve`), title, credit and
    /// info lines, and the action row as wide or narrow draws it.
    private func release(width: CGFloat) -> some View {
        let sleeve = wide ? 240 : min(210, max(140, width * 0.5))
        return VStack(spacing: 14) {
            SkeletonBlock(height: sleeve, cornerRadius: 12)
                .frame(width: sleeve)
            VStack(spacing: 8) {
                SkeletonBlock(height: 22, cornerRadius: 6).frame(width: min(width * 0.55, 280))
                SkeletonBlock(height: 16, cornerRadius: 5).frame(width: min(width * 0.35, 170))
                SkeletonBlock(height: 11, cornerRadius: 4).frame(width: min(width * 0.45, 200))
            }
            HStack(spacing: 12) {
                if wide {
                    SkeletonBlock(height: 46, cornerRadius: 23).frame(width: 111)
                    SkeletonBlock(height: 46, cornerRadius: 23).frame(width: 95)
                } else {
                    Circle().fill(.quaternary).frame(width: 46, height: 46)
                    Circle().fill(.quaternary).frame(width: 46, height: 46)
                }
                Circle().fill(.quaternary).frame(width: 46, height: 46)
                Circle().fill(.quaternary).frame(width: 46, height: 46)
            }
            .padding(.top, 6)
            VStack(spacing: 0) {
                ForEach(0..<8, id: \.self) { _ in SkeletonSongRow() }
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, wide ? 24 : 10)
    }
}

// MARK: - Circular Action Buttons

private struct CircleIconButton: View {
    let icon: Image
    let label: String
    var size: CGFloat = 46
    /// Glass rather than the flat grey disc, for a circle standing over a photo.
    var glass: Bool = false
    var active: Bool = false
    var activeColor: Color? = nil
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(active ? (activeColor ?? .accentColor) : Color.primary.opacity(glass ? 0.04 : 0.12))
                .overlay {
                    icon
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: size * 0.44, height: size * 0.44)
                        .foregroundStyle(active ? Color.white : Color.primary)
                }
                .frame(width: size, height: size)
                .modifier(OptionalGlass(on: glass && !active))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct OptionalGlass: ViewModifier {
    let on: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if on { content.chromeGlass(in: Circle()) } else { content }
    }
}

/// The artist page's Play: a filled circle with the glyph punched out of it,
/// so the page shows through, as Apple's does (upstream `PlayCircle`, icon
/// at 56% of the circle).
private struct PlayCircle: View {
    var isPlaying: Bool
    var size: CGFloat = 70
    var color: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(color)
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.56 * 0.6, height: size * 0.56 * 0.6)
                    .offset(x: isPlaying ? 0 : size * 0.03)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
        .help(isPlaying ? "Pause" : "Play")
    }
}

private struct PlayPill: View {
    var iconOnly: Bool = true
    var size: CGFloat = 46
    var isPlaying: Bool = false
    var fill: Color = .white
    var label: Color = .black
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if iconOnly {
                    Circle()
                        .fill(fill)
                        .overlay {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .resizable()
                                .scaledToFit()
                                .frame(width: size * 0.40, height: size * 0.40)
                                .offset(x: isPlaying ? 0 : 1.5)
                                .foregroundStyle(label)
                        }
                        .frame(width: size, height: size)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.body.weight(.bold))
                            .foregroundStyle(label)
                        Text(isPlaying ? "Pause" : "Play")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(label)
                    }
                    .padding(.horizontal, 24)
                    .frame(height: size)
                    .background(fill, in: Capsule())
                }
            }
            .shadow(color: .black.opacity(0.20), radius: 6, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
        .help(isPlaying ? "Pause" : "Play")
    }
}

/// The secondary half of a release header's Play/Shuffle pair.
///
/// A capsule rather than a circle, so it reads as the peer of Play at a wide
/// width; the phone layout keeps a circle, which fits beside the sleeve's title.
private struct ShufflePill: View {
    var size: CGFloat = 46
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(.bchShuffle)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.38, height: size * 0.38)
                Text("Shuffle")
                    .font(.body.weight(.semibold))
            }
            .padding(.horizontal, 20)
            .frame(height: size)
            .background(.thinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Shuffle")
        .help("Shuffle")
    }
}

private struct CircleMenuButton<Content: View>: View {
    let label: String
    var icon = "ellipsis"
    var size: CGFloat = 46
    var busy = false
    /// Filled with it while the menu's choice is not the usual one.
    var activeColor: Color?
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu {
            content()
        } label: {
            Circle()
                .fill(activeColor ?? Color.primary.opacity(0.12))
                .overlay {
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: icon)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(activeColor == nil ? Color.primary : .white)
                    }
                }
                .frame(width: size, height: size)
        }
        #if os(macOS)
        // AppKit's borderless menu draws only a label's text and image, so
        // the circle came out as a bare ellipsis glyph. The button style with
        // a plain button draws the label as built.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        #else
        .buttonStyle(.plain)
        .menuStyle(.borderlessButton)
        #endif
        .accessibilityLabel(label)
        .help(label)
    }
}
