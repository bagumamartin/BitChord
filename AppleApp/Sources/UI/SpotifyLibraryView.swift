import SwiftUI
import BitChordShared

/// The signed-in Spotify account's library: Liked Songs first, then every
/// playlist, read through the web player's own GraphQL endpoint.
///
/// The session is the same `sp_dc` cookie the Canvas feature stores — the
/// bridge mints the bearer from it, so nothing new is signed into. A tap on a
/// playlist opens it as a playable page; the page's own menu keeps the import
/// action, and the list keeps a standalone import button for one-off pastes.
struct SpotifyLibraryView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthController.self) private var auth
    @Environment(ToastCenter.self) private var toast

    @State private var playlists: [SpotifyLibraryPlaylist] = []
    @State private var loading = false
    @State private var error: String?
    @State private var showImport = false
    @State private var selectedPage: SpotifyLibraryPlaylist?

    private var hasCookie: Bool {
        PlatformSettings.shared.getSecret(key: "spotify_spdc_token")?.isEmpty == false
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Spotify")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                            .accessibilityLabel("Done")
                    }
                }
                .navigationDestination(item: $selectedPage) { playlist in
                    SpotifyPlaylistPageView(
                        playlistId: playlist.id,
                        initialName: playlist.name,
                        initialOwner: playlist.owner,
                        initialImageUrl: playlist.imageUrl
                    )
                }
        }
        .task { await load() }
        .sheet(isPresented: $showImport) {
            SpotifyImportSheet().toastHost()
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 400)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        List {
            Button("Import from a link") { showImport = true }
            if !hasCookie {
                Section {
                    Text("Connect Spotify to browse your library, Liked Songs and playlists. The sp_dc cookie from an open Spotify web session is all BitChord needs — it stays in the Keychain and is never sent anywhere but Spotify.")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Add it in Settings › Spotify Canvas, then come back.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if loading && playlists.isEmpty {
                Section { ProgressView() }
            } else {
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                        Button("Retry") { Task { await load() } }
                    }
                }
                Section {
                    ForEach(playlists) { playlist in
                        Button {
                            selectedPage = playlist
                        } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: playlist.imageURL) { phase in
                                    switch phase {
                                    case .success(let image):
                                        image.resizable().scaledToFill()
                                    default:
                                        Color.secondary.opacity(0.15)
                                    }
                                }
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(playlist.name).lineLimit(1)
                                    if let owner = playlist.owner, !owner.isEmpty {
                                        Text(owner).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.forward")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(playlist.name)
                        .accessibilityHint(playlist.owner.map { String(localized: "By \($0). Tap to open.") } ?? String(localized: "Tap to open."))
                    }
                } header: { Text("Your Spotify library") } footer: {
                    Text("Tap a playlist to open it and play. Each track is matched to YouTube Music in the background.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
    }

    private func load() async {
        guard hasCookie else { return }
        loading = true
        defer { loading = false }
        error = nil
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            SpotifyLibraryBridge.shared.playlists(callback: SpotifyLibraryCallback { json, message in
                if let json, let payload = SpotifyLibraryPlaylistsPayload.decode(json) {
                    playlists = payload.items.map { item in
                        SpotifyLibraryPlaylist(id: item.id, name: item.name, owner: item.owner, imageUrl: item.imageUrl)
                    }
                } else if let message {
                    error = message
                }
                cont.resume()
            })
        }
    }
}

// MARK: - Payloads

struct SpotifyLibraryPlaylist: Identifiable, Hashable {
    let id: String
    let name: String
    let owner: String?
    let imageUrl: String?

    var imageURL: URL? {
        guard let imageUrl, !imageUrl.isEmpty else { return nil }
        return URL(string: imageUrl)
    }
}

private struct SpotifyLibraryPlaylistsPayload: Decodable {
    struct Item: Decodable {
        let id: String
        let name: String
        let owner: String?
        let imageUrl: String?
    }

    let playlists: [Item]

    var items: [Item] { playlists }

    static func decode(_ json: String) -> SpotifyLibraryPlaylistsPayload? {
        json.data(using: .utf8).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
}

/// The Kotlin bridge calls back off the main thread.
private final class SpotifyLibraryCallback: SpotifyLibraryBridgeResultCallback {
    let handler: (String?, String?) -> Void

    init(_ handler: @escaping (String?, String?) -> Void) {
        self.handler = handler
    }

    func onResult(json: String?, message: String?) {
        Task { @MainActor in handler(json, message) }
    }
}
