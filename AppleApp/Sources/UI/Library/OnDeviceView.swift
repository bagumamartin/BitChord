import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BitChordShared
import UniformTypeIdentifiers

/// The On Device destination: the scanned-folder library as its own sidebar
/// page, below Downloads. Mirrors `DownloadsView`'s refined layout: hero
/// header (artwork tile, title, play/shuffle/sort/search/more), a segmented
/// pill bar with live counts, and a polished empty-state card before a folder
/// is scanned. Songs, Albums and Artists each drill into clean detail pages.
struct OnDeviceView: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var local = LocalLibrary.shared
    @State private var selectedTab: Tab = .songs
    @State private var searchActive = false
    @State private var pickingFolder = false
    @State private var confirmClear = false

    init() {}

    enum Tab: String, CaseIterable, Identifiable {
        case songs = "Songs"
        case albums = "Albums"
        case artists = "Artists"
        var id: String { rawValue }
    }

    private var compact: Bool { sizeClass == .compact }

    var body: some View {
        VStack(spacing: 0) {
            heroHeader
            segmentPillBar
            if searchActive, selectedTab == .songs, local.scanned, !local.tracks.isEmpty {
                inlineSearchField
            }
            tabContent
        }
        .navigationTitle("On Device")
        #if os(iOS)
        // The hero header carries the page title; the bar stays out of its way.
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            TopBarLeadingItems()
            ToolbarItem(placement: .topBarTrailing) {
                TopBarAccountButton()
            }
        }
        #endif
        .onAppear {
            local.restoreViewPreferences()
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                local.scanPicked(url)
            }
        }
        .confirmationDialog("Clear the local library?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear Local Library", role: .destructive) {
                local.forgetFolder()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The scanned folder's tracks are removed from BitChord. The files on disk are not deleted.")
        }
    }

    // MARK: - Hero header

    private var heroHeader: some View {
        Group {
            if compact {
                compactHeroHeader
            } else {
                regularHeroHeader
            }
        }
        .padding(.horizontal, compact ? 16 : 24)
        .padding(.top, 16)
        .padding(.bottom, 14)
    }

    /// Regular width (Mac, iPad): tile on the left, title column on the right
    /// with the action bar pushed down to the tile's bottom edge.
    private var regularHeroHeader: some View {
        HStack(alignment: .bottom, spacing: 24) {
            heroArtworkTile(side: 200)
            VStack(alignment: .leading, spacing: 6) {
                heroTitleColumn
                    .padding(.top, 18)
                Spacer(minLength: 12)
                heroActionBar
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 200)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Compact width (iPhone): stacked header, tile beside the title, action
    /// bar on its own row below.
    private var compactHeroHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                heroArtworkTile(side: 140)
                heroTitleColumn
            }
            heroActionBar
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heroTitleColumn: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("On Device")
                .font(.system(size: 30, weight: .bold))
            Text("Local Music")
                .font(.title3.weight(.medium))
                .foregroundStyle(Color.accentColor)
            Text(countCaption)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var countCaption: String {
        let songs = local.tracks.count
        let albums = local.albumGroups.count
        return "\(songs) \(songs == 1 ? "song" : "songs") · \(albums) \(albums == 1 ? "album" : "albums")"
    }

    private func heroArtworkTile(side: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.11, green: 0.24, blue: 0.22),
                            Color(red: 0.08, green: 0.12, blue: 0.12)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.08))
                Circle()
                    .stroke(Color.white.opacity(0.16), lineWidth: 1)
                Image(systemName: "music.note.house")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(Color.white)
            }
            .frame(width: 56, height: 56)
        }
        .frame(width: side, height: side)
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        }
    }

    private var heroActionBar: some View {
        let empty = local.visibleTracks.isEmpty
        return HStack(spacing: 8) {
            Button {
                controller.play(
                    local.visibleTracks.map(QueueEntry.from),
                    context: "On Device", contextID: "local:songs",
                    shuffleRequested: true, shuffleStart: true
                )
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.primary)
                    .frame(width: 36, height: 36)
                    .background(Color.primary.opacity(0.08), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(empty)
            .opacity(empty ? 0.4 : 1)
            .accessibilityLabel("Shuffle local music")

            Button {
                controller.togglePlaybackContext(
                    local.visibleTracks.map(QueueEntry.from),
                    title: "On Device", contextID: "local:songs"
                )
            } label: {
                Label(controller.isPlaybackContextPlaying("local:songs") ? "Pause" : "Play",
                      systemImage: controller.isPlaybackContextPlaying("local:songs") ? "pause.fill" : "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 116, height: 36)
                    .background(Color.accentColor, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(empty)
            .opacity(empty ? 0.4 : 1)
            .accessibilityLabel("Play local music")

            Spacer(minLength: 8)

            sortMenuButton
            searchToggleButton
            moreMenuButton
        }
    }

    private var sortMenuButton: some View {
        Menu {
            Picker("Sort By", selection: Binding(get: { local.sort }, set: { local.sort = $0 })) {
                ForEach(local.sortOptions) { Text($0.label).tag($0) }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: 36, height: 36)
                .background(Color.primary.opacity(0.08), in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Sort local music")
    }

    private var searchToggleButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                searchActive.toggle()
                if !searchActive { local.query = "" }
            }
        } label: {
            Image(systemName: searchActive ? "xmark" : "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(searchActive ? Color.accentColor : Color.primary)
                .frame(width: 36, height: 36)
                .background(Color.primary.opacity(0.08), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(searchActive ? "Close search" : "Search local music")
    }

    private var moreMenuButton: some View {
        Menu {
            Button("Choose Folder…") { pickFolder() }
            Button("Rescan Folder") { local.restore() }
                .disabled(!local.scanned)
            Button("Clear Local Library", role: .destructive) { confirmClear = true }
                .disabled(!local.scanned)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: 36, height: 36)
                .background(Color.primary.opacity(0.08), in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More on-device actions")
    }

    // MARK: - Segmented pill bar

    private func count(for tab: Tab) -> Int {
        switch tab {
        case .songs: return local.tracks.count
        case .albums: return local.albumGroups.count
        case .artists: return local.artistGroups.count
        }
    }

    private var segmentPillBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Tab.allCases) { tab in
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { selectedTab = tab }
                    } label: {
                        Text("\(tab.rawValue) \(count(for: tab))")
                            .font(.subheadline.weight(selectedTab == tab ? .semibold : .regular))
                            .foregroundStyle(selectedTab == tab ? Color.primary : Color.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                selectedTab == tab ? Color.primary.opacity(0.14) : Color.clear,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .padding(.horizontal, compact ? 16 : 24)
        .padding(.bottom, 12)
    }

    private var inlineSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter local music", text: Binding(get: { local.query }, set: { local.query = $0 }))
                .textFieldStyle(.plain)
            if !local.query.isEmpty {
                Button {
                    local.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary, in: Capsule())
        .padding(.horizontal, compact ? 16 : 24)
        .padding(.bottom, 10)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    // MARK: - Tab content

    @ViewBuilder
    private var tabContent: some View {
        if !local.scanned || local.tracks.isEmpty {
            ScrollView {
                emptyStateCard
                    .padding(.top, 4)
                    .padding(.bottom, 24)
            }
        } else {
            switch selectedTab {
            case .songs:
                songsContent
            case .albums:
                albumsContent
            case .artists:
                artistsContent
            }
        }
    }

    /// The empty state before a folder is scanned, or when the scan found no
    /// supported audio files.
    private var emptyStateCard: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(0.08))
                Image(systemName: "music.note.house")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 52, height: 52)

            Text("No Local Music Yet")
                .font(.title3.weight(.bold))

            Text("Scan a folder of FLAC, ALAC, MP3, or M4A files to play them alongside your library.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            Button { pickFolder() } label: {
                Text("Choose Folder…")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(highContrastForeground)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(Color.primary, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 56)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, compact ? 16 : 24)
    }

    /// The text color that contrasts with a `Color.primary` fill.
    private var highContrastForeground: Color {
        #if os(macOS)
        return Color(NSColor.windowBackgroundColor)
        #else
        return Color(UIColor.systemBackground)
        #endif
    }

    private func pickFolder() {
        #if os(macOS)
        local.chooseFolder()
        #else
        pickingFolder = true
        #endif
    }

    // MARK: - Songs tab

    private var songsContent: some View {
        VStack(spacing: 0) {
            playShuffleBar
            if local.visibleTracks.isEmpty {
                noResultsNote
            } else {
                List {
                    ForEach(Array(local.visibleTracks.enumerated()), id: \.element.id) { index, track in
                        SongRow(
                            entry: QueueEntry.from(track),
                            play: {
                                let shown = local.visibleTracks
                                controller.play(shown.map(QueueEntry.from), at: index, context: "On Device", contextID: "local:songs")
                            },
                            playNext: { controller.playNext(QueueEntry.from(track)) },
                            addToQueue: { controller.addToQueue(QueueEntry.from(track)) }
                        )
                        .listRowInsets(EdgeInsets(top: 2, leading: 24, bottom: 2, trailing: 24))
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var playShuffleBar: some View {
        HStack(spacing: 12) {
            Button {
                controller.togglePlaybackContext(
                    local.visibleTracks.map(QueueEntry.from),
                    title: "On Device", contextID: "local:songs"
                )
            } label: {
                Label(controller.isPlaybackContextPlaying("local:songs") ? "Pause" : "Play",
                      systemImage: controller.isPlaybackContextPlaying("local:songs") ? "pause.fill" : "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .clipShape(Capsule())

            Button {
                controller.play(
                    local.visibleTracks.map(QueueEntry.from),
                    context: "On Device", contextID: "local:songs",
                    shuffleRequested: true, shuffleStart: true
                )
            } label: {
                Label("Shuffle", systemImage: "shuffle")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.bordered)
            .clipShape(Capsule())
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
    }

    private var noResultsNote: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.secondary)
            Text("No local music matches your search.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    // MARK: - Albums and Artists tabs

    private var albumsContent: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 195), spacing: 18)], spacing: 22) {
                ForEach(Array(local.albumGroups.enumerated()), id: \.offset) { _, group in
                    PushLink {
                        LocalGroupPage(
                            title: group.name,
                            subtitle: "\(group.artist) • \(group.tracks.count) song\(group.tracks.count == 1 ? "" : "s")",
                            artwork: group.tracks.first?.artwork,
                            tracks: group.tracks,
                            contextID: "local-album:\(group.artist):\(group.name)",
                            showsTrackNumbers: true
                        )
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            ArtworkView(url: group.tracks.first?.artworkURL, data: group.tracks.first?.artwork, fill: true)
                                .aspectRatio(1, contentMode: .fit)
                                .clipShape(.rect(cornerRadius: 10, style: .continuous))
                                .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                            Text(group.name)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            Text(group.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .modifier(MacCardHoverLift())
                }
            }
            .padding(20)
        }
    }

    private var artistsContent: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 170), spacing: 18)], spacing: 22) {
                ForEach(Array(local.artistGroups.enumerated()), id: \.offset) { _, group in
                    PushLink {
                        LocalArtistDetailView(group: group)
                    } label: {
                        VStack(spacing: 8) {
                            ArtworkView(url: group.tracks.first?.artworkURL, data: group.tracks.first?.artwork, fill: true)
                                .aspectRatio(1, contentMode: .fit)
                                .clipShape(Circle())
                                .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                            Text(group.name)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                            Text("\(group.tracks.count) song\(group.tracks.count == 1 ? "" : "s")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .modifier(MacCardHoverLift())
                }
            }
            .padding(20)
        }
    }
}

/// A local artist's own page: circular cover header, play and shuffle, the
/// artist's local albums (each opening its album page) and every song, all
/// from the scanned folder.
struct LocalArtistDetailView: View {
    let group: (name: String, tracks: [LocalTrack])
    @Environment(PlaybackController.self) private var controller

    private var contextID: String { "local-artist:\(group.name)" }

    /// The artist's albums, grouped from their own tracks and ordered the
    /// same way the library orders an album's songs.
    private var albums: [(name: String, tracks: [LocalTrack])] {
        Dictionary(grouping: group.tracks) { $0.album.isEmpty ? "Unknown Album" : $0.album }
            .map { name, tracks in
                (name: name, tracks: tracks.sorted { lhs, rhs in
                    localTrackComesBefore(
                        trackNumber: lhs.trackNumber, path: lhs.path,
                        trackNumber: rhs.trackNumber, path: rhs.path
                    )
                })
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                ArtworkView(url: group.tracks.first?.artworkURL, data: group.tracks.first?.artwork, side: 220)
                    .clipShape(Circle())
                    .shadow(color: .black.opacity(0.2), radius: 14, y: 6)
                    .padding(.top, 12)

                VStack(spacing: 5) {
                    Text(group.name)
                        .font(.largeTitle.bold())
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                        .multilineTextAlignment(.center)
                    Text("\(group.tracks.count) song\(group.tracks.count == 1 ? "" : "s") · \(albums.count) album\(albums.count == 1 ? "" : "s")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)

                HStack(spacing: 12) {
                    Button {
                        controller.togglePlaybackContext(
                            group.tracks.map(QueueEntry.from), title: group.name, contextID: contextID
                        )
                    } label: {
                        Label(
                            controller.isPlaybackContextPlaying(contextID) ? "Pause" : "Play",
                            systemImage: controller.isPlaybackContextPlaying(contextID) ? "pause.fill" : "play.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())

                    Button {
                        controller.play(
                            group.tracks.map(QueueEntry.from), context: group.name, contextID: contextID,
                            shuffleRequested: true, shuffleStart: true
                        )
                    } label: {
                        Label("Shuffle", systemImage: "shuffle")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                    .clipShape(Capsule())
                }
                .padding(.horizontal, 24)

                if !albums.isEmpty {
                    Text("Albums")
                        .font(.title2.weight(.bold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.top, 8)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 20) {
                        ForEach(Array(albums.enumerated()), id: \.offset) { _, album in
                            PushLink {
                                LocalGroupPage(
                                    title: album.name,
                                    subtitle: "\(group.name) • \(album.tracks.count) song\(album.tracks.count == 1 ? "" : "s")",
                                    artwork: album.tracks.first?.artwork,
                                    tracks: album.tracks,
                                    contextID: "local-album:\(group.name):\(album.name)",
                                    showsTrackNumbers: true
                                )
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    ArtworkView(url: album.tracks.first?.artworkURL, data: album.tracks.first?.artwork, fill: true)
                                        .aspectRatio(1, contentMode: .fit)
                                        .clipShape(.rect(cornerRadius: 10, style: .continuous))
                                    Text(album.name)
                                        .font(.callout.weight(.semibold))
                                        .lineLimit(1)
                                    Text("\(album.tracks.count) song\(album.tracks.count == 1 ? "" : "s")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 24)
                }

                Text("Songs")
                    .font(.title2.weight(.bold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)

                VStack(spacing: 2) {
                    ForEach(Array(group.tracks.enumerated()), id: \.element.id) { index, track in
                        SongRow(
                            entry: QueueEntry.from(track),
                            play: {
                                controller.play(group.tracks.map(QueueEntry.from), at: index, context: group.name, contextID: contextID)
                            },
                            playNext: { controller.playNext(QueueEntry.from(track)) },
                            addToQueue: { controller.addToQueue(QueueEntry.from(track)) }
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .navigationTitle(group.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
