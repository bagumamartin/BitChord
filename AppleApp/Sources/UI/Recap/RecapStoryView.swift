import SwiftUI

/// The save button's state on the story's playlist page.
enum RecapSaveState { case idle, saving, saved, failed }

/// The Recap story: pages that move on by themselves, each with its own music,
/// and close when the last is done. Built from the Recap's own artwork and the
/// songs of its playlist; nothing invented, nothing estimated.
///
/// It takes the shape it is given. An iPhone gives it the whole screen, either
/// way up; an iPad and a Mac float it as a card, tall in a tall window and wide
/// in a wide one. The pages are laid out for a canvas of about a phone's size
/// (`RecapCanvas`) and scaled to fit, so they never outgrow the space.
struct RecapStoryView: View {
    let entry: RecapEntry
    let page: RecapPage?

    @Environment(PlaybackController.self) private var controller
    @Environment(AppModel.self) private var appModel
    @Environment(ToastCenter.self) private var toast
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase

    @State private var store = RecapStore.shared
    @State private var music = RecapMusic()
    @State private var songs: [DetailPageModel.SongPayload] = []
    @State private var songsLoaded = false
    @State private var songsError: String?
    /// Last time's Recap of the same kind, and its songs, for the page that
    /// puts the two side by side.
    @State private var previous: RecapEntry?
    @State private var previousSongs: [DetailPageModel.SongPayload] = []
    /// The current page by identity, not by index — the page list grows when
    /// songs arrive, and an index would point at a different page.
    @State private var currentPage: RecapPageId = .opening
    @State private var clock = RecapStoryClock()
    /// Why timing is paused: a finger hold, the app leaving the foreground,
    /// VoiceOver running, the share sheet. Each reason clears independently.
    @State private var heldByTouch = false
    @State private var heldByScene = false
    @State private var scratching = false
    @State private var shareItem: RecapShareItem?
    /// The listener's own music was playing and stopped for the story's.
    @State private var interruptedListener = false
    @State private var closed = false
    @State private var saveState: RecapSaveState = .idle
    @State private var dragOffset: CGFloat = 0
    @State private var touchStartedAt: Date?
    #if os(macOS)
    @FocusState private var focused: Bool
    #endif

    private var paused: Bool {
        heldByTouch || heldByScene || voiceOver || scratching || shareItem != nil
    }

    private var songInfos: [RecapSongInfo] {
        songs.map { RecapSongInfo(title: $0.title, artist: $0.artist, art: $0.thumbnailUrl) }
    }

    /// The pages this Recap actually has data for, in story order. While
    /// songs are still loading only the opening page is known, so the story
    /// cannot advance past it.
    private var pages: [RecapPageId] {
        recapStoryPages(
            yearly: entry.yearly,
            songsLoaded: songsLoaded,
            songCount: songs.count,
            artistCount: recapArtistCounts(songs: songInfos).count,
            badgeCount: badgesForYear().count,
            seasonCount: seasonsForYear().count,
            hasPrevious: previousSongs.count >= 5 && songs.count >= 5
        )
    }

    var body: some View {
        GeometryReader { geo in
            let card = cardSize(in: geo.size)
            let floating = card != geo.size
            ZStack {
                if floating {
                    Color.black.opacity(0.35).ignoresSafeArea()
                        .onTapGesture { dismiss() }
                        .accessibilityHidden(true)
                }
                story(size: card, floating: floating)
                    .frame(width: card.width, height: card.height)
                    .offset(y: dragOffset)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            clock.reset(now: Date())
            startMusic()
            Task { await loadSongs() }
        }
        .onDisappear { close() }
        // One clock drives both the bar and the advance. The task sleeps
        // only the *remaining* time, so resuming after a hold does not
        // restart the full duration.
        .task(id: "\(currentPage)-\(paused)-\(pages.count)") {
            guard !paused, songsLoaded else { return }
            let remaining = clock.remaining(now: Date(), duration: currentPage.seconds)
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            guard !Task.isCancelled else { return }
            step(forward: true, byItself: true)
        }
        .onChange(of: paused) { _, isPaused in
            if isPaused { clock.hold(now: Date()) } else { clock.resume(now: Date()) }
        }
        .onChange(of: currentPage) { _, _ in moveMusicToPage() }
        .onChange(of: scenePhase) { _, phase in
            #if os(iOS)
            heldByScene = phase != .active
            music.hold(phase == .background)
            #endif
        }
        .onChange(of: controller.isPlaying) { _, isPlaying in
            // Play pressed on the headphones or the Lock Screen: theirs wins.
            if isPlaying, music.playing != nil {
                interruptedListener = false
                music.stop()
                music.muted = true
            }
        }
        .sheet(item: $shareItem) { RecapShareSheet(item: $0) }
        #if os(macOS)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress { keyPress in
            switch keyPress.key {
            case .escape: dismiss(); return .handled
            case .rightArrow: step(forward: layoutDirection != .rightToLeft); return .handled
            case .leftArrow: step(forward: layoutDirection == .rightToLeft); return .handled
            case .space: heldByTouch.toggle(); return .handled
            default: return .ignored
            }
        }
        #endif
    }

    /// The whole of a phone's screen or of the Mac's sheet, which is already the
    /// story's size; a card in the middle of an iPad's.
    private func cardSize(in size: CGSize) -> CGSize {
        #if os(iOS)
        guard min(size.width, size.height) >= 600 else { return size }
        if size.width > size.height {
            let height = min(size.height * 0.88, 780)
            return CGSize(width: min(size.width * 0.9, height * 1.55), height: height)
        }
        let width = min(size.width * 0.8, 620)
        return CGSize(width: width, height: min(size.height * 0.88, width * 1.6))
        #else
        return size
        #endif
    }

    private func story(size: CGSize, floating: Bool) -> some View {
        let canvas = RecapCanvas(size: size)
        return ZStack {
            RecapStoryBackdrop(url: art(of: currentPage))
                .ignoresSafeArea(edges: floating ? [] : .all)
            Group {
                if songsError != nil { errorPage } else { pageContent(currentPage) }
            }
            .id(currentPage)
            .transition(reduceMotion ? .opacity : .asymmetric(
                insertion: .opacity.combined(with: .scale(scale: 1.08)),
                removal: .opacity.combined(with: .scale(scale: 0.92))
            ))
            .padding(.top, RecapCanvas.chrome)
            .environment(\.recapWide, canvas.wide)
            .frame(width: canvas.width, height: canvas.height)
            .scaleEffect(canvas.scale)
            .frame(width: size.width, height: size.height)
        }
        .animation(.smooth(duration: 0.55), value: currentPage)
        .contentShape(Rectangle())
        .gesture(unifiedGesture(width: size.width))
        .overlay(alignment: .top) { chrome }
        .overlay(alignment: .bottom) { if voiceOver { stepButtons } }
        .modifier(RecapCardShape(floating: floating))
    }

    // MARK: - Pages

    @ViewBuilder
    private func pageContent(_ pageId: RecapPageId) -> some View {
        switch pageId {
        case .opening: OpeningPage(entry: entry, songCount: songsLoaded ? songs.count : nil)
        case .count: CountPage(count: songs.count, covers: songs.compactMap(\.thumbnailUrl))
        case .topSong: TopSongPage(song: songs.first, entry: entry, shown: reduceMotion || voiceOver, onScratchingChanged: { scratching = $0 })
        case .topFive: TopFivePage(songs: Array(songs.prefix(5)), playing: music.playing, onPlay: { music.play(songs[$0].videoId) })
        case .artists: ArtistsPage(counts: recapArtistCounts(songs: songInfos), total: songs.count, names: Array(songs.map(\.artist).prefix(60)))
        case .badges: BadgesPage(badges: badgesForYear())
        case .seasons: SeasonsPage(seasons: seasonsForYear(), store: store, onOpen: { openSeason($0) })
        case .before:
            BeforePage(
                before: (previous?.year ?? 0, Array(previousSongs.prefix(5))),
                now: (entry.year ?? 0, Array(songs.prefix(5)))
            )
        case .playlist: PlaylistPage(entry: entry, saveState: saveState, onPlay: { playRecap(shuffled: false) }, onShuffle: { playRecap(shuffled: true) }, onSave: { saveToLibrary() })
        case .summary: SummaryPage(entry: entry, songs: Array(songs.prefix(5)), songInfos: songInfos, onShare: {
            shareItem = RecapShareItem(entry: entry, songs: Array(songs.prefix(5)), songInfos: songInfos)
        })
        }
    }

    /// The picture a page is coloured by: its own, so the light changes with it.
    private func art(of page: RecapPageId) -> String? {
        let own: String? = switch page {
        case .topSong: songs.first?.thumbnailUrl
        case .topFive: songs.dropFirst().first?.thumbnailUrl
        case .artists: recapArtistCounts(songs: songInfos).first?.art
        case .badges: badgesForYear().first?.imageUrl
        case .seasons: seasonsForYear().first?.coverUrl
        case .before: previous?.coverUrl
        default: nil
        }
        return own ?? entry.coverUrl
    }

    private var errorPage: some View {
        VStack(spacing: 16) {
            Text(String(localized: "Couldn't load this Recap's songs."))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            RecapPill(title: String(localized: "Try Again"), symbol: "arrow.clockwise", filled: true) {
                songsError = nil
                Task { await loadSongs() }
            }
            .frame(maxWidth: 260)
        }
        .padding(32)
    }

    // MARK: - Frame

    private var chrome: some View {
        VStack(spacing: 8) {
            progressSegments
            HStack {
                chromeButton(
                    music.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    label: music.muted ? "Unmute" : "Mute"
                ) {
                    music.muted.toggle()
                    if !music.muted, music.playing == nil { moveMusicToPage() }
                }
                Spacer()
                chromeButton("xmark", label: "Close") { dismiss() }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
    }

    private func chromeButton(_ symbol: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var progressSegments: some View {
        let all = pages
        let current = all.firstIndex(of: currentPage) ?? 0
        return HStack(spacing: 4) {
            ForEach(all.indices, id: \.self) { index in
                Capsule().fill(.white.opacity(0.28))
                    .overlay {
                        if index < current {
                            Capsule().fill(.white)
                        } else if index == current {
                            // Only the running segment is drawn again and again.
                            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { timeline in
                                let live = min(max(clock.elapsed(now: timeline.date) / currentPage.seconds, 0), 1)
                                Capsule().fill(.white)
                                    .scaleEffect(x: live, anchor: .leading)
                            }
                        }
                    }
                    .clipShape(Capsule())
                    .frame(height: 3)
            }
        }
        .accessibilityHidden(true)
    }

    /// VoiceOver holds the story still, so it needs its own way through it.
    private var stepButtons: some View {
        HStack {
            chromeButton("chevron.backward", label: "Previous") { step(forward: false) }
            Spacer()
            chromeButton("chevron.forward", label: "Next") { step(forward: true) }
        }
        .padding(16)
    }

    // MARK: - Unified gesture

    /// One gesture for the whole story: a short tap steps back or forward by
    /// side, a longer hold only pauses, a sideways swipe steps, and a downward
    /// drag past 80 pt closes with the story following the finger. Buttons and
    /// the foil sit inside and keep their own touches.
    private func unifiedGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if touchStartedAt == nil {
                    touchStartedAt = Date()
                    heldByTouch = true
                }
                let t = value.translation
                dragOffset = t.height > 10 && t.height > abs(t.width) ? t.height : 0
            }
            .onEnded { value in
                let held = touchStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                touchStartedAt = nil
                heldByTouch = false
                let t = value.translation
                if t.height > 80 && t.height > abs(t.width) {
                    dismiss()
                    return
                }
                withAnimation(.easeOut(duration: 0.2)) { dragOffset = 0 }
                let rtl = layoutDirection == .rightToLeft
                if abs(t.width) < 10 && abs(t.height) < 10 {
                    guard held < 0.35 else { return }
                    let onRight = value.startLocation.x > width / 3
                    step(forward: onRight != rtl)
                } else if abs(t.width) > 40 && abs(t.width) > abs(t.height) {
                    step(forward: (t.width < 0) != rtl)
                }
            }
    }

    // MARK: - Navigation

    private func step(forward: Bool, byItself: Bool = false) {
        guard let index = pages.firstIndex(of: currentPage) else { return }
        if !forward {
            if index > 0 { turn(to: pages[index - 1]) } else { clock.reset(now: Date()) }
        } else if index < pages.count - 1 {
            turn(to: pages[index + 1])
        } else if songsLoaded {
            // The end. With nothing of their own loaded, the listener is left
            // with their top song playing, as YouTube leaves them.
            if byItself, !music.muted, controller.current == nil { playRecap(shuffled: false) } else { dismiss() }
        }
    }

    /// The clock goes back with the page, not after it: the new page's timer
    /// would otherwise read the old page's spent time and skip straight on.
    private func turn(to page: RecapPageId) {
        clock.reset(now: Date())
        if paused { clock.hold(now: Date()) }
        currentPage = page
    }

    // MARK: - Data

    private func loadSongs() async {
        do {
            songs = try await store.songs(for: entry)
            songsLoaded = true
            songsError = nil
            // The opening has its time after the songs are here only if it has
            // not already had it.
            moveMusicToPage()
        } catch {
            songsError = error.localizedDescription
            return
        }
        guard let page else { return }
        let id = recapPrevious(
            of: (entry.browseId, entry.title, entry.year, entry.yearly),
            in: page.recaps.map { ($0.browseId, $0.title, $0.year, $0.yearly) }
        )
        guard let last = page.recaps.first(where: { $0.browseId == id }),
              let lastSongs = try? await store.songs(for: last) else { return }
        previous = last
        previousSongs = lastSongs
    }

    private func badgesForYear() -> [RecapBadge] {
        guard entry.yearly, let year = entry.year, let page else { return [] }
        let indices = recapBadgesForYear(
            badges: page.badges.map { (detail: $0.detail, date: $0.date) },
            year: year
        )
        return indices.map { page.badges[$0] }
    }

    private func seasonsForYear() -> [RecapEntry] {
        guard entry.yearly, let year = entry.year, let page else { return [] }
        return page.recaps.filter { $0.browseId != entry.browseId && $0.year == year }
    }

    // MARK: - Music

    private func startMusic() {
        // A speaker across the room is playing: the story is watched in silence.
        music.muted = controller.remoteSpeaker != nil
        music.onStart = {
            guard controller.isPlaying, controller.remoteSpeaker == nil else { return }
            interruptedListener = true
            controller.pausePlayback()
        }
    }

    /// Each page brings its own song, and the next page's is fetched ahead.
    private func moveMusicToPage() {
        guard !music.muted, !closed, !songs.isEmpty else { return }
        let infos = songInfos
        if let rank = recapPageSong(currentPage, songs: infos) { music.play(songs[rank].videoId) }
        let all = pages
        guard let index = all.firstIndex(of: currentPage) else { return }
        for next in all.dropFirst(index + 1).prefix(2) {
            if let rank = recapPageSong(next, songs: infos) { music.prepare(songs[rank].videoId) }
        }
    }

    /// Gives the listener their own music back where it stopped.
    private func close() {
        guard !closed else { return }
        closed = true
        music.stop()
        if interruptedListener, !controller.isPlaying, controller.current != nil { controller.togglePlayPause() }
    }

    // MARK: - Actions

    private func playRecap(shuffled: Bool) {
        let entries = songs.map { $0.asEntry(fallbackArt: entry.coverUrl) }
        guard !entries.isEmpty else { return }
        interruptedListener = false
        music.stop()
        controller.play(entries, context: entry.title, contextID: entry.browseId,
            shuffleRequested: shuffled, shuffleStart: shuffled)
        dismiss()
    }

    /// Really saves the playlist through the existing library action, showing
    /// the result on the button.
    private func saveToLibrary() {
        guard saveState == .idle || saveState == .failed else { return }
        saveState = .saving
        Task {
            let pid = entry.browseId.hasPrefix("VL") ? String(entry.browseId.dropFirst(2)) : entry.browseId
            if await LibraryActions.ratePlaylist(playlistId: pid, saved: true) == nil {
                saveState = .saved
                toast.show(String(localized: "Saved to Library"))
            } else {
                saveState = .failed
                toast.show(String(localized: "Couldn't save to Library"), kind: .failure)
            }
        }
    }

    private func openSeason(_ season: RecapEntry) {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            appModel.openPage(browseId: season.browseId, title: season.title)
        }
    }
}

/// The size the pages are laid out at, and how much that is scaled to fill the
/// story: at least a phone's width and height upright, or a phone's on its side.
struct RecapCanvas {
    /// Room at the top for the progress line and the two buttons.
    static let chrome: CGFloat = 60
    let wide: Bool
    let scale: CGFloat
    let width: CGFloat
    let height: CGFloat

    init(size: CGSize) {
        wide = size.width > size.height
        let least = wide ? CGSize(width: 740, height: 400) : CGSize(width: 390, height: 670)
        scale = max(0.1, min(size.width / least.width, size.height / least.height))
        width = size.width / scale
        height = size.height / scale
    }
}

extension EnvironmentValues {
    /// Whether the story is wider than tall, and its pages side by side.
    @Entry var recapWide = false
}

private struct RecapCardShape: ViewModifier {
    let floating: Bool
    func body(content: Content) -> some View {
        if floating {
            content
                .clipShape(.rect(cornerRadius: 34, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 40, y: 18)
        } else {
            content
        }
    }
}

// MARK: - Presentation

/// Presents the Recap story: over the whole screen on iPhone and iPad, where
/// the iPad's is a floating card, and as a sheet in the window's own shape on
/// the Mac (Escape closes).
struct RecapStoryPresentation: ViewModifier {
    @Binding var storyEntry: RecapEntry?
    var page: RecapPage?

    func body(content: Content) -> some View {
        #if os(iOS)
        content.fullScreenCover(item: $storyEntry) { entry in
            RecapStoryView(entry: entry, page: page)
                .toastHost()
                .presentationBackground(UIDevice.current.userInterfaceIdiom == .pad ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.black))
        }
        #else
        content.sheet(item: $storyEntry) { entry in
            // A sheet takes its content's size, so the size comes from the
            // window it covers, not from a GeometryReader inside it.
            let size = Self.size(over: NSApp.mainWindow?.frame.size ?? CGSize(width: 1200, height: 800))
            RecapStoryView(entry: entry, page: page)
                .toastHost()
                .frame(width: size.width, height: size.height)
        }
        #endif
    }

    #if os(macOS)
    static func size(over window: CGSize) -> CGSize {
        if window.width > window.height * 1.1 {
            let height = min(720, max(420, window.height - 100))
            return CGSize(width: min(window.width - 80, height * 1.6).rounded(), height: height.rounded())
        }
        let height = min(860, max(560, window.height - 80))
        return CGSize(width: min(window.width - 40, height * 0.6).rounded(), height: height.rounded())
    }
    #endif
}

// MARK: - Share

struct RecapShareItem: Identifiable {
    let id = UUID()
    var entry: RecapEntry
    var songs: [DetailPageModel.SongPayload]
    var songInfos: [RecapSongInfo]
}

struct RecapShareSheet: View {
    let item: RecapShareItem
    @Environment(\.dismiss) private var dismiss
    @State private var fileURL: URL?
    @State private var renderedImage: PlatformImage?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let renderedImage {
                    platformImageView(renderedImage)
                        .resizable()
                        .aspectRatio(9/16, contentMode: .fit)
                        .frame(width: 270, height: 480)
                        .clipShape(.rect(cornerRadius: 12, style: .continuous))
                        .padding(.top, 12)
                } else {
                    ProgressView()
                        .frame(width: 270, height: 480)
                }
                if let fileURL {
                    ShareLink(item: fileURL) {
                        Label(String(localized: "Share"), systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
            .navigationTitle(String(localized: "Share"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
            .task { await renderCard() }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 560)
        #endif
    }

    private func platformImageView(_ image: PlatformImage) -> Image {
        #if os(iOS)
        Image(uiImage: image)
        #else
        Image(nsImage: image)
        #endif
    }

    /// Renders the share card only after the cover, colours and song pictures
    /// have loaded, so the image is never blank.
    @MainActor
    private func renderCard() async {
        // Preload the cover and the top-five pictures.
        var images: [String: PlatformImage] = [:]
        if let url = item.entry.coverUrl,
           let img = await ArtworkCache.shared.load(SharedArtwork.sized(url, 540) ?? url) {
            images[url] = img
        }
        for song in item.songs {
            if let url = song.thumbnailUrl,
               let img = await ArtworkCache.shared.load(SharedArtwork.sized(url, 200) ?? url) {
                images[url] = img
            }
        }
        // The renderer draws once and runs no tasks: the colours go in too.
        let mesh = await ArtworkPalette.mesh(data: nil, url: item.entry.coverUrl, seed: 0)

        let card = RecapShareCard(
            item: item, preloadedImages: images,
            colors: mesh.map { [$0.base] + $0.blobs } ?? []
        )
            .frame(width: 1080, height: 1920)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 1
        #if os(iOS)
        guard let img = renderer.uiImage else { return }
        renderedImage = img
        guard let data = img.pngData() else { return }
        #else
        guard let img = renderer.nsImage else { return }
        renderedImage = img
        guard let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .png, properties: [:]) else { return }
        #endif
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bitchord-recap.png")
        try? data.write(to: url)
        fileURL = url
    }
}
