import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BitChordShared
import UniformTypeIdentifiers

/// The Songs row: liked tracks from the signed-in library on top, this
/// device's scanned songs below. Either half alone is a complete page, so
/// the row is never the empty "choose a folder" wall it used to be.
struct UnifiedSongsView: View {
    var title = String(localized: "Songs")
    var onPickFolder: (() -> Void)? = nil
    var hostsWindowControls: Bool = false
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var local = LocalLibrary.shared
    @State private var pickingFolder = false
    @State private var songs: [YouTubeSong] = []
    @State private var dataGeneration: Int64?
    @State private var songsLoading = true
    @State private var songsError: String?

    /// The page inset: 24pt on the Mac and on regular-width iPad, 16pt on a
    /// phone, so the adaptive grid still fits two columns on a compact width.
    private var inset: CGFloat {
        #if os(macOS)
        24
        #else
        sizeClass == .regular ? 24 : 16
        #endif
    }

    private var cloudEntries: [QueueEntry] { songs.map(songEntry) }

    /// Every playable entry on the page, cloud first then device, matching
    /// the order the rows are drawn in.
    private var allEntries: [QueueEntry] {
        cloudEntries + local.visibleTracks.map(QueueEntry.from)
    }

    private func songEntry(_ song: YouTubeSong) -> QueueEntry {
        QueueEntry(
            id: song.videoId, title: song.title, artist: song.artist,
            source: "yt:\(song.videoId)", thumbnailUrl: song.thumbnailUrl,
            durationText: song.durationText, albumName: song.albumName,
            artworkData: nil, isLocal: false, isExplicit: song.isExplicit
        )
    }

    var body: some View {
        Group {
            if !auth.signedIn && !local.scanned {
                EmptyStateView(
                    icon: Image(.bchMusicNote),
                    title: "Your songs live here",
                    subtitle: "Songs you add to your YouTube Music library, or a folder you scan on this device.",
                    buttonTitle: "Sign In"
                ) { auth.loginPresented = true }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        #if os(macOS)
                        Text(title)
                            .font(.largeTitle.bold())
                            .padding(.horizontal, inset)
                        #endif

                        // Compact play and shuffle over every visible track.
                        if !allEntries.isEmpty {
                            HStack(spacing: 10) {
                                Button {
                                    controller.togglePlaybackContext(
                                        allEntries, title: title, contextID: "library:all-songs"
                                    )
                                } label: {
                                    Label(
                                        controller.isPlaybackContextPlaying("library:all-songs") ? "Pause" : "Play",
                                        systemImage: controller.isPlaybackContextPlaying("library:all-songs") ? "pause.fill" : "play.fill"
                                    )
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                }
                                .buttonStyle(.borderedProminent)
                                .clipShape(Capsule())

                                Button {
                                    controller.play(
                                        allEntries, context: title, contextID: "library:all-songs",
                                        shuffleRequested: true, shuffleStart: true
                                    )
                                } label: {
                                    Label("Shuffle", systemImage: "shuffle")
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 8)
                                }
                                .buttonStyle(.bordered)
                                .clipShape(Capsule())
                            }
                            .padding(.horizontal, inset)
                        }

                        if auth.signedIn {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Your Songs")
                                    .font(.title3.weight(.bold))
                                    .padding(.horizontal, inset)
                                if songsLoading {
                                    SkeletonRows(count: 6)
                                        .padding(.horizontal, inset)
                                } else if let songsError, songs.isEmpty {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(songsError)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                        Button("Try again") {
                                            Task { await loadSongs() }
                                        }
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.tint)
                                    }
                                    .padding(.horizontal, inset)
                                } else if songs.isEmpty {
                                    Text("Songs you add to your library show up here.")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, inset)
                                } else {
                                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                                        SongRow(
                                            entry: songEntry(song),
                                            play: { controller.play(cloudEntries, at: index, context: title, contextID: "library:songs") },
                                            playNext: { controller.playNext(songEntry(song)) },
                                            addToQueue: { controller.addToQueue(songEntry(song)) }
                                        )
                                        .padding(.horizontal, inset)
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("On This Device")
                                .font(.title3.weight(.bold))
                                .padding(.horizontal, inset)
                            if !local.scanned {
                                Button {
                                    pickFolder()
                                } label: {
                                    HStack {
                                        Text("Scan a folder to see its songs here too.")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.forward")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, inset)
                                    .padding(.vertical, 8)
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                            } else {
                                SongFilterControls(local: local)
                                    .padding(.horizontal, inset)
                                if local.visibleTracks.isEmpty {
                                    Text(local.tracks.isEmpty ? "No audio files in the scanned folder." : "Nothing matches the current filter.")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, inset)
                                } else {
                                    ForEach(Array(local.visibleTracks.enumerated()), id: \.element.id) { index, track in
                                        SongRow(
                                            entry: QueueEntry.from(track),
                                            play: {
                                                controller.play(local.visibleTracks.map(QueueEntry.from), at: index, context: String(localized: "On Device"), contextID: "local:songs")
                                            },
                                            playNext: { controller.playNext(QueueEntry.from(track)) },
                                            addToQueue: { controller.addToQueue(QueueEntry.from(track)) }
                                        )
                                        .padding(.horizontal, inset)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 20)
                }
                // ↑/↓ walk the page's songs, cloud section first, exactly as it
                // is drawn: the keyboard focus follows the selection and Return
                // plays what the arrows landed on.
                .rowKeyboardNavigation(ids: cloudEntries.map(\.id) + local.visibleTracks.map { QueueEntry.from($0).id })
            }
        }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            TopBarLeadingItems()
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    pickFolder()
                } label: {
                    Image(systemName: "plus")
                        .scaledFont(size: 15, weight: .medium)
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .toolbarChrome(in: Circle())
                }
                .buttonStyle(ProfileCircleButtonStyle())
                .accessibilityLabel("Scan a folder")

                TopBarAccountButton()
            }
        }
        #else
        .toolbar {
            if !appModel.nowPlayingPresented {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        pickFolder()
                    } label: {
                        Image(.bchPlus)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 15)
                    }
                    .help("Scan a folder")
                    .accessibilityLabel("Scan a Folder")
                }
                if hostsWindowControls {
                    MacWindowControls()
                }
            }
        }
        #endif
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                local.scanPicked(url)
            }
        }
        .task(id: auth.sessionEpoch) { await loadSongs() }
    }

    private func loadSongs(force: Bool = false) async {
        guard auth.signedIn else {
            songsLoading = false
            songs = []
            return
        }
        let generation = PageSession.generation()
        if dataGeneration != generation { songs = []; dataGeneration = generation }
        songsLoading = songs.isEmpty
        songsError = nil
        do {
            let result = try await InnertubeFeed.shared.librarySongs(force: force)
            guard generation == PageSession.generation(), !Task.isCancelled else { return }
            songs = result
        } catch {
            guard generation == PageSession.generation(), !Task.isCancelled else { return }
            self.songsError = error.localizedDescription
        }
        songsLoading = false
    }

    private func pickFolder() {
        if let onPickFolder {
            onPickFolder()
        } else {
            #if os(macOS)
            local.chooseFolder()
            #else
            pickingFolder = true
            #endif
        }
    }
}
