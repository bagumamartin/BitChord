import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BitChordShared
import UniformTypeIdentifiers

/// The iPhone's unified Library landing page:
/// 1. Replay hero banner
/// 2. Swipeable horizontal shelves for every Library section (each with a
///    "Show all" header navigating to the full section), ordered consistently
///    with Mac and iPad:
///    Recently Played, Artists, Albums, Songs, Subscriptions, Made for You,
///    Downloads, On Device, Playlists, and conditional WebDAV and SMB.
struct LibraryLandingView: View {
    @Environment(\.openLibraryShelf) private var openShelf

    @ViewBuilder
    private func shelfLink<Destination: View, Label: View>(
        _ tab: AppModel.Tab, destination: @escaping () -> Destination,
        @ViewBuilder label: () -> Label
    ) -> some View {
        if let openShelf {
            Button { openShelf(tab) } label: { label() }
        } else {
            PushLink(destination: destination, label: label)
        }
    }

    var onPickFolder: () -> Void
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(PlaybackController.self) private var controller
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var downloadStore = DownloadStore.shared
    @State private var local = LocalLibrary.shared
    @State private var shelves: [FeedShelf] = []
    @State private var historySongs: [YouTubeSong] = []
    @State private var librarySongs: [YouTubeSong] = []
    @State private var madeForYouCards: [ShelfCard] = []
    @State private var dataGeneration: Int64?
    @State private var loading = true
    @State private var error: String?

    /// 16pt on a phone, 24pt on iPad/Mac — the page inset headings and the
    /// first tile of every row share, so the left edges line up.
    private var inset: CGFloat { shelfWidth >= 700 || sizeClass == .regular ? 24 : 16 }

    /// Gap between tiles in a horizontal row.
    private var tileGap: CGFloat { 12 }

    /// The shelf's own width, measured for adaptive tile sizing.
    @State private var shelfWidth: CGFloat = 430

    /// Adaptive shelf-card side: 160 on a phone, growing on iPad/Mac so the
    /// row shows a partial next tile at the trailing edge.
    private var cardSide: CGFloat {
        guard shelfWidth >= 700 else { return min(160, max(132, (shelfWidth * 0.35).rounded())) }
        let quarter = (shelfWidth - inset * 2 - tileGap * 3) / 4
        return min(200, max(160, quarter.rounded(.down)))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                // 1. Replay hero: cards when there is listening data, banner before.
                ReplayHeroSection(inset: inset) { page in appModel.openReplay(at: page) }

                // 2. Signed-out prompt or Signed-in Library shelves
                if !auth.signedIn {
                    signedInPrompt
                        .padding(.horizontal, inset)
                    downloadsShelf
                    onDeviceShelf
                    playlistsShelf(FeedShelf(title: "Playlists", items: []))
                    if WebDavStore.shared.isConfigured {
                        webDavShelf
                    }
                    if !SMBStore.shared.shares.isEmpty {
                        smbShelf
                    }
                } else if loading && shelves.isEmpty && historySongs.isEmpty && librarySongs.isEmpty && madeForYouCards.isEmpty {
                    FeedSkeleton(padded: false)
                        .padding(.horizontal, inset)
                    downloadsShelf
                    onDeviceShelf
                    if WebDavStore.shared.isConfigured {
                        webDavShelf
                    }
                    if !SMBStore.shared.shares.isEmpty {
                        smbShelf
                    }
                } else if let error, shelves.isEmpty && historySongs.isEmpty && librarySongs.isEmpty && madeForYouCards.isEmpty {
                    EmptyStateView(
                        icon: Image(.bchLibrary),
                        title: "Library couldn't load",
                        subtitle: error,
                        buttonTitle: "Retry"
                    ) { Task { await loadShelves() } }
                    .padding(.horizontal, inset)
                    downloadsShelf
                    onDeviceShelf
                    if WebDavStore.shared.isConfigured {
                        webDavShelf
                    }
                    if !SMBStore.shared.shares.isEmpty {
                        smbShelf
                    }
                } else {
                    signedInShelves
                }
            }
            .padding(.vertical, 16)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        .refreshable {
            downloadStore.refresh()
            await loadShelves(force: true)
        }
        .task(id: auth.sessionEpoch) {
            downloadStore.refresh()
            await loadShelves()
        }
    }

    private var signedInPrompt: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 56, height: 56)
                Image(systemName: "person.crop.circle.badge.plus")
                    .scaledFont(size: 26, weight: .semibold)
                    .foregroundStyle(.tint)
            }
            Text("Sign in for your library")
                .font(.headline)
            Text("Liked playlists, albums and artists you save show up here.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Sign In") {
                auth.loginPresented = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 20)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
        )
    }

    private var signedInShelves: some View {
        let sorted = pinnedShelves(shelves)
        let artistsShelf = sorted.first { normalizedTitle($0) == "artists" }
        let albumsShelf = sorted.first { normalizedTitle($0) == "albums" }
        let subscriptionsShelf = sorted.first { normalizedTitle($0) == "subscriptions" }
        let playlists = sorted.first { isPlaylistsShelf($0) } ?? FeedShelf(title: "Playlists", items: [])

        return VStack(alignment: .leading, spacing: 26) {
            // 1. Recently Played
            if !historySongs.isEmpty {
                songPreviewShelf(.libraryYouTube,
                    title: "Recently Played",
                    songs: Array(historySongs.prefix(10)),
                    queue: Array(historySongs.prefix(20)),
                    context: "Recently Played",
                    contextID: "library:history"
                ) {
                    YoutubeLibraryView()
                }
            }

            // 2. Artists
            if let artistsShelf, !artistsShelf.items.isEmpty {
                cardPreviewShelf(.libraryArtists, title: "Artists", items: Array(artistsShelf.items.prefix(10)), circular: true) {
                    UnifiedArtistsView()
                }
            }

            // 3. Albums
            if let albumsShelf, !albumsShelf.items.isEmpty {
                cardPreviewShelf(.libraryAlbums, title: "Albums", items: Array(albumsShelf.items.prefix(10))) {
                    UnifiedAlbumsView()
                }
            }

            // 4. Songs
            if !librarySongs.isEmpty {
                songPreviewShelf(.librarySongs,
                    title: "Songs",
                    songs: Array(librarySongs.prefix(10)),
                    queue: Array(librarySongs.prefix(20)),
                    context: "Songs",
                    contextID: "library:songs"
                ) {
                    UnifiedSongsView()
                }
            }

            // 5. Subscriptions
            if let subscriptionsShelf, !subscriptionsShelf.items.isEmpty {
                cardPreviewShelf(.librarySubscriptions, title: "Subscriptions", items: Array(subscriptionsShelf.items.prefix(10)), circular: true) {
                    SavedShelfView(
                        shelfName: "Subscriptions",
                        title: "Subscriptions",
                        emptySubtitle: "Channels you subscribe to show up here."
                    )
                }
            }

            // 6. Made for You
            if !madeForYouCards.isEmpty {
                cardPreviewShelf(.libraryMadeForYou, title: "Made for You", items: Array(madeForYouCards.prefix(10))) {
                    MadeForYouView()
                }
            }

            // 7. Downloads
            downloadsShelf

            // 8. On Device
            onDeviceShelf

            // 9. Playlists
            playlistsShelf(playlists)

            // 10. WebDAV (conditional)
            if WebDavStore.shared.isConfigured {
                webDavShelf
            }

            // 11. SMB (conditional)
            if !SMBStore.shared.shares.isEmpty {
                smbShelf
            }
        }
    }

    // MARK: - Shelf builders

    private func shelfHeader<Destination: View>(
        _ tab: AppModel.Tab,
        title: String,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        HStack {
            Text(title)
                .font(.title2.weight(.bold))
            Spacer()
            shelfLink(tab, destination: destination) {
                HStack(spacing: 2) {
                    Text("Show all")
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(Theme.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, inset)
    }

    private func cardPreviewShelf<Destination: View>(
        _ tab: AppModel.Tab,
        title: String,
        items: [ShelfCard],
        circular: Bool = false,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            shelfHeader(tab, title: title, destination: destination)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    ForEach(items) { card in
                        if circular {
                            circularArtistTile(card: card)
                        } else {
                            ShelfCardView(card: card, artworkSide: cardSide)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

    private func circularArtistTile(card: ShelfCard) -> some View {
        ShelfCardTap(card: card) {
            VStack(spacing: 8) {
                ArtworkView(url: card.thumbnailUrl, data: nil, side: cardSide, fill: true)
                    .frame(width: cardSide, height: cardSide)
                    .clipShape(Circle())
                    .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                VStack(spacing: 2) {
                    Text(card.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .multilineTextAlignment(.center)
                    if let subtitle = card.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .multilineTextAlignment(.center)
                    }
                }
            }
            .frame(width: cardSide)
            .contentShape(.rect)
        }
        .shelfCardContextMenu(card)
    }

    private func songPreviewShelf<Destination: View>(
        _ tab: AppModel.Tab,
        title: String,
        songs: [YouTubeSong],
        queue: [YouTubeSong],
        context: String,
        contextID: String,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            shelfHeader(tab, title: title, destination: destination)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        songTile(
                            title: song.title,
                            subtitle: song.artist,
                            artworkURL: song.thumbnailUrl,
                            artworkData: nil
                        ) {
                            let entries = queue.map {
                                QueueEntry(
                                    id: $0.videoId, title: $0.title, artist: $0.artist,
                                    source: "yt:\($0.videoId)", thumbnailUrl: $0.thumbnailUrl,
                                    durationText: $0.durationText, albumName: $0.albumName,
                                    artworkData: nil, isLocal: false, isExplicit: $0.isExplicit
                                )
                            }
                            controller.play(entries, at: index, context: context, contextID: contextID)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

    private var downloadsShelf: some View {
        let tracks = Array(downloadStore.items.prefix(10))
        return VStack(alignment: .leading, spacing: 10) {
            shelfHeader(.libraryDownloads, title: "Downloads") {
                DownloadsView()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    if tracks.isEmpty {
                        destinationHeroTile(.libraryDownloads,
                            title: "Downloads",
                            subtitle: "Offline library",
                            symbol: "arrow.down",
                            colors: [
                                Color(red: 0.24, green: 0.14, blue: 0.18),
                                Color(red: 0.12, green: 0.09, blue: 0.12),
                            ]
                        ) {
                            DownloadsView()
                        }
                    } else {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                            songTile(
                                title: track.title,
                                subtitle: track.artist,
                                artworkURL: track.artworkURL,
                                artworkData: track.artwork
                            ) {
                                let entries = downloadStore.items.map { item in
                                    QueueEntry(
                                        id: item.path,
                                        title: item.title.isEmpty ? URL(fileURLWithPath: item.path).deletingPathExtension().lastPathComponent : item.title,
                                        artist: item.artist,
                                        source: item.path,
                                        thumbnailUrl: item.artworkURL,
                                        durationText: nil,
                                        albumName: item.album.isEmpty ? nil : item.album,
                                        artworkData: item.artwork,
                                        isLocal: true
                                    )
                                }
                                controller.play(
                                    entries,
                                    at: index,
                                    context: "Downloads",
                                    contextID: "downloads:songs"
                                )
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

    private var onDeviceShelf: some View {
        let tracks = Array(local.visibleTracks.prefix(10))
        return VStack(alignment: .leading, spacing: 10) {
            shelfHeader(.libraryOnDevice, title: "On Device") {
                OnDeviceView()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    if tracks.isEmpty {
                        destinationHeroTile(.libraryOnDevice,
                            title: "On Device",
                            subtitle: "Local music",
                            symbol: "music.note.house",
                            colors: [
                                Color(red: 0.12, green: 0.22, blue: 0.20),
                                Color(red: 0.08, green: 0.12, blue: 0.14),
                            ]
                        ) {
                            OnDeviceView()
                        }
                    } else {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                            songTile(
                                title: track.title,
                                subtitle: track.artist,
                                artworkURL: track.artworkURL,
                                artworkData: track.artwork
                            ) {
                                controller.play(
                                    local.visibleTracks.map(QueueEntry.from),
                                    at: index,
                                    context: "On Device",
                                    contextID: "local:songs"
                                )
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

    private func playlistsShelf(_ shelf: FeedShelf) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            shelfHeader(.libraryPlaylists, title: "Playlists") {
                SavedPlaylistsView()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    if auth.signedIn {
                        LikedMusicTile(side: cardSide)
                    } else {
                        NewPlaylistTile(side: cardSide) { auth.loginPresented = true }
                    }
                    ForEach(displayPlaylistItems(shelf)) { card in
                        ShelfCardView(card: card, artworkSide: cardSide)
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

    private var webDavShelf: some View {
        VStack(alignment: .leading, spacing: 10) {
            shelfHeader(.libraryWebDav, title: "WebDAV") {
                WebDavLibraryView()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    destinationHeroTile(.libraryWebDav,
                        title: "WebDAV",
                        subtitle: "Remote library",
                        symbol: "cloud",
                        colors: [
                            Color(red: 0.14, green: 0.18, blue: 0.26),
                            Color(red: 0.09, green: 0.11, blue: 0.16),
                        ]
                    ) {
                        WebDavLibraryView()
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

    /// The SMB shelf: one tile per configured share, each opening the SMB
    /// page. Unlike the WebDAV shelf it links with `PushLink` rather than a
    /// sidebar tab — `AppModel.Tab` has no SMB case, and that enum lives
    /// outside this file.
    private var smbShelf: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("SMB")
                    .font(.title2.weight(.bold))
                Spacer()
                PushLink { SMBLibraryView() } label: {
                    HStack(spacing: 2) {
                        Text("Show all")
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, inset)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    ForEach(SMBStore.shared.shares) { share in
                        smbShareTile(share)
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

    /// One share on the landing shelf: a gradient tile with the share's name
    /// and state, opening the SMB page.
    private func smbShareTile(_ share: SMBShare) -> some View {
        PushLink { SMBLibraryView() } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.16, green: 0.20, blue: 0.16),
                                    Color(red: 0.10, green: 0.12, blue: 0.10),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Circle()
                        .fill(.white.opacity(0.08))
                        .overlay(Circle().strokeBorder(.white.opacity(0.16), lineWidth: 1))
                        .frame(width: 52, height: 52)
                    Image(systemName: "server.rack")
                        .scaledFont(size: 22, weight: .medium)
                        .foregroundStyle(.white)
                }
                .frame(width: cardSide, height: cardSide)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.15), radius: 5, y: 2)

                VStack(alignment: .leading, spacing: 2) {
                    Text(share.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(share.stateLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: cardSide, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func songTile(
        title: String,
        subtitle: String,
        artworkURL: String?,
        artworkData: Data?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                ArtworkView(url: artworkURL, data: artworkData, side: cardSide, fill: true)
                    .frame(width: cardSide, height: cardSide)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(width: cardSide, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func destinationHeroTile<Destination: View>(
        _ tab: AppModel.Tab,
        title: String,
        subtitle: String,
        symbol: String,
        colors: [Color],
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        shelfLink(tab, destination: destination) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: colors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Circle()
                        .fill(.white.opacity(0.08))
                        .overlay(Circle().strokeBorder(.white.opacity(0.16), lineWidth: 1))
                        .frame(width: 52, height: 52)
                    Image(systemName: symbol)
                        .scaledFont(size: 22, weight: .medium)
                        .foregroundStyle(.white)
                }
                .frame(width: cardSide, height: cardSide)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.15), radius: 5, y: 2)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: cardSide, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Helpers & Loading

    private func pinnedShelves(_ shelves: [FeedShelf]) -> [FeedShelf] {
        let pinned = PlaylistPinning.pinnedIds()
        return shelves.map { shelf in
            guard isPlaylistsShelf(shelf) else { return shelf }
            let items = shelf.items.sorted { a, b in
                let ap = pinned.contains(a.browseId ?? "")
                let bp = pinned.contains(b.browseId ?? "")
                if ap == bp { return false }
                return ap && !bp
            }
            return FeedShelf(title: shelf.title, items: items, subtitle: shelf.subtitle)
        }
    }

    private func displayPlaylistItems(_ shelf: FeedShelf) -> [ShelfCard] {
        Array(shelf.items.filter { !["LM", "VLLM"].contains($0.browseId ?? "") }.prefix(8))
    }

    private func normalizedTitle(_ shelf: FeedShelf) -> String {
        shelf.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func isPlaylistsShelf(_ shelf: FeedShelf) -> Bool {
        normalizedTitle(shelf) == "playlists"
    }

    private func loadShelves(force: Bool = false) async {
        guard auth.signedIn else {
            loading = false
            shelves = []
            historySongs = []
            librarySongs = []
            madeForYouCards = []
            return
        }
        let generation = PageSession.generation()
        if dataGeneration != generation {
            shelves = []
            historySongs = []
            librarySongs = []
            madeForYouCards = []
            dataGeneration = generation
        }
        loading = shelves.isEmpty && historySongs.isEmpty && librarySongs.isEmpty && madeForYouCards.isEmpty
        error = nil

        async let libraryTask = Result { try await InnertubeFeed.shared.library(force: force) }
        async let historyTask = Result { try await InnertubeFeed.shared.history(force: force) }
        async let songsTask = Result { try await InnertubeFeed.shared.librarySongs(force: force) }
        async let mixesTask = Result { try await InnertubeFeed.shared.moodGenreShelves(browseId: "FEmusic_mixed_for_you", params: nil) }

        let (libResult, histResult, songsResult, mixesResult) = await (libraryTask, historyTask, songsTask, mixesTask)
        guard generation == PageSession.generation(), !Task.isCancelled else { return }

        switch libResult {
        case .success(let value):
            shelves = value
        case .failure(let err):
            AuthController.reportIfSessionExpired(err)
            if shelves.isEmpty { error = err.localizedDescription }
        }

        if case .success(let value) = histResult {
            historySongs = value
        }
        if case .success(let value) = songsResult {
            librarySongs = value
        }
        if case .success(let mixShelves) = mixesResult {
            var seen = Set<String>()
            var flattened: [ShelfCard] = []
            for shelf in mixShelves {
                for card in shelf.items {
                    if let bid = card.browseId, ["LM", "VLLM"].contains(bid) { continue }
                    let key = card.browseId ?? card.videoId ?? card.id
                    if seen.insert(key).inserted {
                        flattened.append(card)
                    }
                }
            }
            madeForYouCards = flattened
        }

        loading = false
    }
}

// MARK: - Liked Music tile

struct LikedMusicArtwork: View {
    let side: CGFloat
    var cornerRadius: CGFloat = 10
    var symbolScale: CGFloat = 0.42

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(LinearGradient(
                colors: [
                    Color(red: 0.62, green: 0.42, blue: 0.96),
                    Color(red: 0.96, green: 0.38, blue: 0.70),
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ))
            .frame(width: side, height: side)
            .overlay {
                Image(systemName: "hand.thumbsup.fill")
                    .scaledFont(size: side * symbolScale, weight: .semibold)
                    .foregroundStyle(.white)
            }
    }
}

/// The Liked Music tile that heads the Playlists row: YouTube's purple-to-pink
/// gradient with a white thumbs-up, opening the LM browse page.
struct LikedMusicTile: View {
    var side: CGFloat = 160

    var body: some View {
        PushLink {
            DetailView(browseId: "VLLM", initialTitle: "Liked Music")
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                LikedMusicArtwork(side: side)
                .shadow(color: .black.opacity(0.15), radius: 5, y: 2)

                Text("Liked Music")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text("Songs you liked")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: side, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .modifier(MacCardHoverLift())
        .accessibilityLabel("Liked Music")
    }
}

extension EnvironmentValues {
    @Entry var openLibraryShelf: ((AppModel.Tab) -> Void)? = nil
}
