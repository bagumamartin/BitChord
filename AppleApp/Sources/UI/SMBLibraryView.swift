import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import UniformTypeIdentifiers

/// A network share, read as a library.
///
/// The SMB answer on Apple platforms, next to upstream's `local:webdav` page:
/// the share reaches the app as a folder the system has mounted or the listener
/// has picked, and from there it is read exactly like a local library — tags
/// from the same lofty reader, covers from the same artwork pipeline, playback
/// and seek through the same engine path. The states mirror [WebDavLibraryView]
/// on purpose: a share that answered with tracks, one that answered with none,
/// and one that is not reachable are three different sentences.
struct SMBLibraryView: View {
    @Environment(PlaybackController.self) private var controller
    @State private var store = SMBStore.shared
    @State private var pickingFolder = false
    @State private var showingSignIn = false

    var body: some View {
        content
            .navigationTitle("SMB")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                TopBarLeadingItems()
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showingSignIn = true
                        } label: {
                            Label("Connect to Server", systemImage: "server.rack")
                        }
                        Button {
                            pickingFolder = true
                        } label: {
                            Label("Choose Folder", systemImage: "folder")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .scaledFont(size: 15, weight: .medium)
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .toolbarChrome(in: Circle())
                    }
                    .buttonStyle(ProfileCircleButtonStyle())
                    .accessibilityLabel("Add a Share")

                    TopBarAccountButton()
                }
            }
            #else
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            showingSignIn = true
                        } label: {
                            Label("Connect to Server", systemImage: "server.rack")
                        }
                        Button {
                            store.chooseShare()
                        } label: {
                            Label("Choose Folder", systemImage: "folder")
                        }
                    } label: {
                        Image(.bchPlus)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 15)
                    }
                    .help("Add a Share")
                    .accessibilityLabel("Add a Share")
                }
            }
            #endif
            // The Files app's connected servers appear as locations in this
            // picker; the picked folder arrives security-scoped.
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result {
                    store.addShare(url: url)
                }
            }
            .sheet(isPresented: $showingSignIn) {
                SMBSignInSheet().toastHost()
            }
            .refreshable { store.rescanAll() }
    }

    @ViewBuilder
    private var content: some View {
        if store.shares.isEmpty {
            EmptyStateView(
                icon: Image(.bchLibrary),
                title: "No network shares yet",
                subtitle: "Connect to a server directly, mount a share in Finder on a Mac, or connect in the Files app, then add its folder here. BitChord reads it like any local folder — tags, covers, gapless playback and seek included.",
                buttonTitle: "Add Share"
            ) { showingSignIn = true }
        } else {
            list
        }
    }

    private var list: some View {
        List {
            sharesSection
            #if os(macOS)
            mountedSection
            #endif
            ForEach(store.shares) { share in
                shareContent(share)
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
    }

    /// The configured shares, with the way to remove one. Removal only drops
    /// the app's grant — the files on the share are never touched.
    private var sharesSection: some View {
        Section {
            ForEach(store.shares) { share in
                HStack(spacing: 10) {
                    Image(systemName: "server.rack")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(share.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(shareSubtitle(share))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Text(share.stateLabel)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Button(role: .destructive) {
                        store.removeShare(id: share.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(share.name)")
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Shares")
        }
    }

    /// The share's address as a subtitle: the folder path for a mounted
    /// share, the server and share for a direct connection.
    private func shareSubtitle(_ share: SMBShare) -> String {
        switch share.kind {
        case .mounted:
            return share.folderPath
        case .direct(let host, let port, let shareName, let folder, _, _):
            var s = host
            if port != 445 { s += ":\(port)" }
            s += "/\(shareName)"
            if !folder.isEmpty { s += "/\(folder)" }
            return s
        }
    }

    #if os(macOS)
    /// SMB volumes Finder has already mounted, offered as one-tap adds.
    private var mountedSection: some View {
        let volumes = store.unaddedMountedVolumes()
        return Group {
            if !volumes.isEmpty {
                Section {
                    ForEach(volumes) { volume in
                        Button {
                            store.addShare(url: volume.url)
                        } label: {
                            Label(volume.name, systemImage: "plus.circle")
                        }
                    }
                } header: {
                    Text("Mounted Shares")
                } footer: {
                    Text("SMB volumes mounted under /Volumes. Tap to add one as a library.")
                }
            }
        }
    }
    #endif

    @ViewBuilder
    private func shareContent(_ share: SMBShare) -> some View {
        switch share.state {
        case .loading:
            Section {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Scanning \(share.name)…")
                        .foregroundStyle(.secondary)
                }
            }
        case .empty:
            Section {
                Text("No audio files found on this share. If you expected a folder here, it may be somewhere else on the share.")
                    .foregroundStyle(.secondary)
            } header: {
                Text(share.name)
            }
        case .failed(let message):
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                        .foregroundStyle(.secondary)
                    Button("Rescan") { store.rescan(share.id) }
                        .buttonStyle(.bordered)
                }
            } header: {
                Text(share.name)
            }
        case .loaded:
            ForEach(share.albums) { album in
                Section {
                    ForEach(Array(album.songs.enumerated()), id: \.element.id) { _, song in
                        SongRow(
                            entry: QueueEntry.from(song),
                            play: { play(song, in: share) }
                        )
                        .listRowInsets(EdgeInsets(top: 2, leading: 24, bottom: 2, trailing: 24))
                    }
                } header: {
                    SMBAlbumHeader(
                        album: album,
                        shareName: store.shares.count > 1 ? share.name : nil
                    )
                }
            }
        }
    }

    /// Play a track, with the rest of the share behind it — the whole share
    /// rather than the album, for the same reason as the WebDAV page: a queue
    /// that stopped at the end of an album is not what pressing play in a
    /// library means.
    private func play(_ song: SMBTrack, in share: SMBShare) {
        let entries = share.albums.flatMap { $0.songs }.map(QueueEntry.from)
        guard let index = entries.firstIndex(where: { $0.id == song.path }) else { return }
        controller.play(entries, at: index, context: share.name, contextID: "smb:\(share.id)")
    }
}

/// One folder's heading: its cover, and its name.
///
/// The filed picture (`cover.jpg` and friends) wins when it exists; the first
/// track's embedded cover is the fallback, drawn through the same
/// `LocalArtwork` reference pipeline the On Device library uses. The filed
/// picture is read off the main thread and on demand — a cover on a network
/// share costs whatever the network is slow at, and a scan should not pay it
/// for every folder up front.
private struct SMBAlbumHeader: View {
    let album: SMBAlbum
    var shareName: String? = nil
    @State private var coverData: Data?

    var body: some View {
        HStack(spacing: 10) {
            ArtworkView(url: album.coverReference, data: coverData, side: 34)
                .clipShape(.rect(cornerRadius: 5, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(album.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(album.name), \(album.songs.count) tracks")
        .task(id: album.coverPath) {
            coverData = nil
            guard let path = album.coverPath else { return }
            if path.hasPrefix("smb://") {
                // A direct-share cover on iOS: fetch it through the loopback
                // server, which reads it off the share in bounded chunks.
                coverData = await loadDirectCover(path)
            } else {
                coverData = await Task.detached(priority: .utility) {
                    try? Data(contentsOf: URL(fileURLWithPath: path))
                }.value
            }
        }
    }

    /// Loads a cover from a direct-share `smb://` path through the loopback
    /// server. Covers are kilobytes; the server caps what it will read.
    private func loadDirectCover(_ path: String) async -> Data? {
        #if os(iOS)
        guard let urlString = await SMBStore.shared.resolveLoopbackURL(for: path),
              let url = URL(string: urlString)
        else { return nil }
        return try? await URLSession.shared.data(from: url).0
        #else
        return nil
        #endif
    }

    private var subtitle: String {
        let tracks = album.songs.count == 1 ? String(localized: "1 track") : String(localized: "\(album.songs.count) tracks")
        if let shareName { return "\(shareName) · \(tracks)" }
        return tracks
    }
}
