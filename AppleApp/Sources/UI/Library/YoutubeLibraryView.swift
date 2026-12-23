import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BitChordShared
import UniformTypeIdentifiers

/// Recently Played — the unified listening history and library recents view.
///
/// Merges the signed-in YouTube Music library shelves (`library()` feed) with
/// the listening history (`history()` feed) in one clean destination, replacing
/// the separate Recent and History tabs. The sidebar's Recently Played row is
/// this feed as a destination (it owns its title and toolbar like every other
/// locked section, since the hosting `LibraryView` adds no outer chrome).
struct YoutubeLibraryView: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var shelves: [FeedShelf] = []
    @State private var historySongs: [YouTubeSong] = []
    @State private var dataGeneration: Int64?
    @State private var loading = true
    @State private var error: String?

    /// The page inset: 24pt on the Mac and on regular-width iPad, 16pt on a
    /// phone. Horizontal carousels scroll edge-to-edge; the inset lives inside
    /// each scroll content, never on an outer container.
    private var inset: CGFloat {
        #if os(macOS)
        24
        #else
        sizeClass == .regular ? 24 : 16
        #endif
    }

    var body: some View {
        Group {
            if !auth.signedIn {
                EmptyStateView(
                    icon: Image(.bchLibrary),
                    title: "Sign in for your library",
                    subtitle: "Liked playlists, albums and artists live here.",
                    buttonTitle: "Sign In"
                ) { auth.loginPresented = true }
            } else if loading {
                ScrollView { FeedSkeleton() }
            } else if let error, shelves.isEmpty, historySongs.isEmpty {
                EmptyStateView(
                    icon: Image(.bchLibrary),
                    title: "Recently Played couldn't load",
                    subtitle: error,
                    buttonTitle: "Retry"
                ) { Task { await load() } }
            } else if shelves.isEmpty, historySongs.isEmpty {
                EmptyStateView(
                    icon: Image(.bchClock),
                    title: "Nothing played yet",
                    subtitle: "Tracks you play and save will show up here.",
                    buttonTitle: nil, action: nil
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        #if os(macOS)
                        Text("Recently Played")
                            .font(.largeTitle.bold())
                            .padding(.horizontal, inset)
                        #endif

                        ReplayHeroSection(inset: inset) { page in appModel.openReplay(at: page) }

                        // Listening history, newest first, from FEmusic_history.
                        if !historySongs.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("History")
                                    .font(.title3.weight(.bold))
                                    .padding(.horizontal, inset)
                                ForEach(Array(historySongs.prefix(20).enumerated()), id: \.element.id) { index, song in
                                    SongRow(
                                        entry: QueueEntry(
                                            id: song.videoId, title: song.title, artist: song.artist,
                                            source: "yt:\(song.videoId)", thumbnailUrl: song.thumbnailUrl,
                                            durationText: song.durationText, albumName: song.albumName,
                                            artworkData: nil, isLocal: false, isExplicit: song.isExplicit,
                                            feedbackToken: song.feedbackToken
                                        ),
                                        play: {
                                            controller.play(historySongs.prefix(20).map {
                                                QueueEntry(
                                                    id: $0.videoId, title: $0.title, artist: $0.artist,
                                                    source: "yt:\($0.videoId)", thumbnailUrl: $0.thumbnailUrl,
                                                    durationText: $0.durationText, albumName: $0.albumName,
                                                    artworkData: nil, isLocal: false, isExplicit: $0.isExplicit,
                                                    feedbackToken: $0.feedbackToken
                                                )
                                            }, at: index)
                                        }
                                    )
                                    .padding(.horizontal, inset)
                                }
                            }
                        }

                        // Library shelves: playlists, albums, artists.
                        ForEach(pinnedShelves(shelves)) { shelf in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(shelf.title.localizedLabel).font(.title3.weight(.bold))
                                    Spacer()
                                    if shelf.items.count > 5 {
                                        PushLink("Show all") {
                                            LibraryGridView(title: shelf.title.localizedLabel, items: shelf.items, isPlaylists: isPlaylistsShelf(shelf))
                                        }
                                        .font(.callout)
                                    }
                                }
                                .padding(.horizontal, inset)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 14) {
                                        if isPlaylistsShelf(shelf) {
                                            NewPlaylistTile {
                                                appModel.playlistPicker = PlaylistPickerRequest(videoId: "", title: "")
                                            }
                                        }
                                        ForEach(displayItems(shelf)) { card in
                                            ShelfCardView(card: card)
                                        }
                                    }
                                    .padding(.horizontal, inset)
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 20)
                }
                .refreshable { await load(force: true) }
            }
        }
        .navigationTitle("Recently Played")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            TopBarLeadingItems()
            ToolbarItem(placement: .topBarTrailing) {
                TopBarAccountButton()
            }
        }
        #endif
        .task(id: auth.sessionEpoch) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .historyItemRemoved)) { note in
            guard let videoId = note.userInfo?["videoId"] as? String else { return }
            historySongs.removeAll { $0.videoId == videoId }
        }
    }

    private func pinnedShelves(_ shelves: [FeedShelf]) -> [FeedShelf] {
        let pinned = PlatformSettings.shared.getString(key: "pinned_playlists", default: "")
            .split(separator: ",").map(String.init)
        return shelves.map { shelf in
            let items = shelf.items.sorted { a, b in
                let ap = pinned.contains(a.browseId ?? "")
                let bp = pinned.contains(b.browseId ?? "")
                if ap == bp { return false }
                return ap && !bp
            }
            return FeedShelf(title: shelf.title, items: items, subtitle: shelf.subtitle)
        }
    }

    /// Upstream's `LIBRARY_ROW_MAX_ITEMS`: a Library row stops at five cards,
    /// with "Show all" opening the rest as a grid. The leading New Playlist
    /// tile counts against the cap.
    private func displayItems(_ shelf: FeedShelf) -> [ShelfCard] {
        let cap = isPlaylistsShelf(shelf) ? 4 : 5
        return Array(shelf.items.prefix(cap))
    }

    private func isPlaylistsShelf(_ shelf: FeedShelf) -> Bool {
        let t = shelf.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return t == "playlists"
    }

    private func load(force: Bool = false) async {
        guard auth.signedIn else {
            loading = false
            shelves = []
            historySongs = []
            return
        }
        let generation = PageSession.generation()
        if dataGeneration != generation { shelves = []; historySongs = []; dataGeneration = generation }
        loading = shelves.isEmpty && historySongs.isEmpty
        error = nil
        async let shelvesResult = Result { try await InnertubeFeed.shared.library(force: force) }
        async let historyResult = Result { try await InnertubeFeed.shared.history(force: force) }
        do {
            let (shelvesVal, historyVal) = try await (shelvesResult.get(), historyResult.get())
            guard generation == PageSession.generation(), !Task.isCancelled else { return }
            shelves = shelvesVal
            historySongs = historyVal
        } catch {
            guard generation == PageSession.generation(), !Task.isCancelled else { return }
            AuthController.reportIfSessionExpired(error)
            self.error = error.localizedDescription
        }
        loading = false
    }
}

/// Upstream's `NewShelfCard` on the Library's playlist row: a dashed tile that
/// creates a playlist, sized to sit in line with the covers beside it.
struct NewPlaylistTile: View {
    var onCreate: () -> Void
    /// Tile side; callers on wide windows pass a larger value so the dashed
    /// tile matches its neighbours.
    var side: CGFloat = 160

    var body: some View {
        Button(action: onCreate) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .foregroundStyle(.secondary)
                        .frame(width: side, height: side)
                    Image(systemName: "plus")
                        .font(.title2)
                        .foregroundStyle(.tint)
                }
                Text("New Playlist")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text("Saved to YouTube Music")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: side, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New playlist")
        .accessibilityHint("Creates a playlist")
    }
}

/// One `.m3u`/`.m3u8` playlist from the scanned music folder.
struct LocalM3uPlaylist: Identifiable {
    let id: String
    let name: String
    let tracks: [LocalTrack]
}

/// The tracks of one local `.m3u` playlist.
struct LocalM3uDetailView: View {
    let playlist: LocalM3uPlaylist
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        List {
            ForEach(Array(playlist.tracks.enumerated()), id: \.element.id) { index, track in
                SongRow(
                    entry: QueueEntry.from(track),
                    play: {
                        controller.play(playlist.tracks.map(QueueEntry.from), at: index, context: playlist.name, contextID: "m3u:\(playlist.id)")
                    },
                    playNext: { controller.playNext(QueueEntry.from(track)) },
                    addToQueue: { controller.addToQueue(QueueEntry.from(track)) }
                )
                .listRowInsets(EdgeInsets(top: 2, leading: 24, bottom: 2, trailing: 24))
            }
        }
        .listStyle(.plain)
        .navigationTitle(playlist.name)
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                TopBarAccountButton()
            }
        }
        #endif
    }
}
