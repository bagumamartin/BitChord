import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BitChordShared
import UniformTypeIdentifiers

/// Upstream's unified Library landing page (`LibraryScreen.kt`):
/// 1. Replay hero banner
/// 2. Made for You row: the phone's one tap into the personalized mixes
///    (the Mac and iPad sidebars list the destination on their own)
/// 3. "On device" shelf: horizontal scroll with cards for Downloads, Local Music, WebDAV, History
/// 4. Signed-out prompt (if signed out)
/// 5. Signed-in shelves (if signed in): Playlists (with NewPlaylistTile and pinned first), Albums, Artists
struct LibraryLandingView: View {
    var onPickFolder: () -> Void
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(PlaybackController.self) private var controller
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var downloadStore = DownloadStore.shared
    @State private var local = LocalLibrary.shared
    @State private var shelves: [FeedShelf] = []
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

                // 2. Made for You: the phone's one tap into the personalized mixes.
                madeForYouEntry

                // 3. On Device Shelf
                onDeviceShelf

                // 4. Signed-out prompt or Signed-in shelves
                if !auth.signedIn {
                    signedInPrompt
                        .padding(.horizontal, inset)
                    // Upstream keeps the Playlists row visible signed out, so the
                    // page still says where playlists will live and how to start
                    // one — its New Playlist tile asks for a sign-in instead of
                    // opening a picker that could not save anything.
                    shelfSection(FeedShelf(title: "Playlists", items: []))
                } else if loading {
                    FeedSkeleton(padded: false)
                        .padding(.horizontal, inset)
                } else if let error, shelves.isEmpty {
                    EmptyStateView(
                        icon: Image(.bchLibrary),
                        title: "Library couldn't load",
                        subtitle: error,
                        buttonTitle: "Retry"
                    ) { Task { await loadShelves() } }
                    .padding(.horizontal, inset)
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

    /// The phone's destination row for the personalized mixes. The Mac and iPad
    /// sidebars list "Made for You" on their own; the phone's single Library
    /// page has no sidebar, so its entry lives here, between the Replay hero
    /// and the On Device shelf. It stays visible signed out — the destination
    /// itself asks for a sign-in.
    private var madeForYouEntry: some View {
        PushLink { MadeForYouView() } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: TileGradient.purpleGradient.colors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 52, height: 52)
                    Image(systemName: "person.crop.square")
                        .scaledFont(size: 24, weight: .semibold)
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Made for You")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("Your mixes, supermixes and recaps")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, inset)
    }

    private var onDeviceShelf: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("On Device")
                .font(.title2.weight(.bold))
                .padding(.horizontal, inset)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: tileGap) {
                    // Upstream's On-Device shelf leads with the playlists and
                    // albums downloaded whole, as artwork cards, before the
                    // folder destinations — they are the things a listener is
                    // actually going offline to play.
                    ForEach(downloadStore.collections) { collection in
                        if let browseId = collection.browseId {
                            OnDeviceCard(
                                title: collection.title,
                                subtitle: "\(collection.requests.count) saved",
                                systemImage: "square.and.arrow.down.fill",
                                gradient: .greenGradient,
                                side: cardSide,
                                destination: DetailView(browseId: browseId, initialTitle: collection.title)
                            )
                        }
                    }

                    OnDeviceCard(
                        title: "Downloads",
                        subtitle: "\(downloadStore.items.count) downloaded song\(downloadStore.items.count == 1 ? "" : "s")",
                        systemImage: "arrow.down.circle.fill",
                        gradient: .blueGradient,
                        side: cardSide,
                        destination: DownloadsView()
                    )

                    OnDeviceCard(
                        title: "Local Music",
                        subtitle: local.scanned ? "\(local.tracks.count) song\(local.tracks.count == 1 ? "" : "s")" : "Choose folder",
                        systemImage: "music.note.house.fill",
                        gradient: .greenGradient,
                        side: cardSide,
                        destination: LocalMusicView(onPickFolder: onPickFolder)
                    )

                    OnDeviceCard(
                        title: "WebDAV",
                        subtitle: WebDavStore.shared.isConfigured ? "Connected" : "Not configured",
                        systemImage: "cloud.fill",
                        gradient: .tealGradient,
                        side: cardSide,
                        destination: WebDavLibraryView()
                    )
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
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
        VStack(alignment: .leading, spacing: 26) {
            let sortedShelves = pinnedShelves(shelves)
            let hasPlaylists = sortedShelves.contains { isPlaylistsShelf($0) }

            // Upstream parity: fresh account has no Playlists shelf yet, but
            // needs the New Playlist tile to start one.
            if !hasPlaylists {
                shelfSection(FeedShelf(title: "Playlists", items: []))
            }

            ForEach(sortedShelves) { shelf in
                shelfSection(shelf)
            }
        }
    }

    private func shelfSection(_ shelf: FeedShelf) -> some View {
        let isPlaylists = isPlaylistsShelf(shelf)
        let totalCount = shelf.items.count + (isPlaylists ? 2 : 0)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(shelf.title)
                    .font(.title2.weight(.bold))
                Spacer()
                if totalCount > 5 {
                    PushLink {
                        LibraryGridView(title: shelf.title, items: shelf.items, isPlaylists: isPlaylists)
                    } label: {
                        HStack(spacing: 2) {
                            Text("Show all")
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                        }
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.accent)
                    }
                }
            }
            .padding(.horizontal, inset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    if isPlaylists && auth.signedIn {
                        LikedMusicTile(side: cardSide)
                    } else if isPlaylists {
                        NewPlaylistTile(side: cardSide) { auth.loginPresented = true }
                    }
                    ForEach(displayItems(shelf)) { card in
                        ShelfCardView(card: card, artworkSide: cardSide)
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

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

    private func displayItems(_ shelf: FeedShelf) -> [ShelfCard] {
        let cap = isPlaylistsShelf(shelf) ? 4 : 5
        return Array(shelf.items.filter { !isPlaylistsShelf(shelf) || !["LM", "VLLM"].contains($0.browseId ?? "") }.prefix(cap))
    }

    private func isPlaylistsShelf(_ shelf: FeedShelf) -> Bool {
        shelf.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "playlists"
    }

    private func loadShelves(force: Bool = false) async {
        guard auth.signedIn else {
            loading = false
            shelves = []
            return
        }
        let generation = PageSession.generation()
        if dataGeneration != generation { shelves = []; dataGeneration = generation }
        loading = shelves.isEmpty
        error = nil
        do {
            let result = try await InnertubeFeed.shared.library(force: force)
            guard generation == PageSession.generation(), !Task.isCancelled else { return }
            shelves = result
        } catch {
            guard generation == PageSession.generation(), !Task.isCancelled else { return }
            AuthController.reportIfSessionExpired(error)
            self.error = error.localizedDescription
        }
        loading = false
    }
}

// MARK: - Tile gradients

/// Saturated gradient pairs for the On Device tiles, in the spirit of the
/// desired design: rich colour fields with a centered white glyph.
enum TileGradient {
    case blueGradient
    case greenGradient
    case tealGradient
    case orangeGradient
    case purpleGradient
    case pinkGradient
    case grayGradient

    var colors: [Color] {
        switch self {
        case .blueGradient:
            [Color(red: 0.16, green: 0.22, blue: 0.55), Color(red: 0.42, green: 0.30, blue: 0.78)]
        case .greenGradient:
            [Color(red: 0.10, green: 0.38, blue: 0.30), Color(red: 0.30, green: 0.68, blue: 0.50)]
        case .tealGradient:
            [Color(red: 0.08, green: 0.35, blue: 0.40), Color(red: 0.20, green: 0.60, blue: 0.62)]
        case .orangeGradient:
            [Color(red: 0.55, green: 0.28, blue: 0.08), Color(red: 0.88, green: 0.52, blue: 0.20)]
        case .purpleGradient:
            [Color(red: 0.38, green: 0.20, blue: 0.62), Color(red: 0.62, green: 0.36, blue: 0.86)]
        case .pinkGradient:
            [Color(red: 0.62, green: 0.22, blue: 0.50), Color(red: 0.90, green: 0.38, blue: 0.64)]
        case .grayGradient:
            [Color(red: 0.18, green: 0.18, blue: 0.20), Color(red: 0.35, green: 0.35, blue: 0.38)]
        }
    }
}

// MARK: - On Device card

/// Upstream's card representation on the "On device" shelf: a saturated
/// gradient tile with a centered white glyph, title and subtitle below.
struct OnDeviceCard<Destination: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let gradient: TileGradient
    var side: CGFloat = 160
    let destination: Destination

    var body: some View {
        PushLink(destination: destination) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: gradient.colors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: side, height: side)
                    Image(systemName: systemImage)
                        .scaledFont(size: side * 0.32, weight: .medium)
                        .foregroundStyle(.white)
                }
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.2), radius: 6, y: 3)

                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: side, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .modifier(MacCardHoverLift())
    }
}

// MARK: - Liked Music tile

/// The Liked Music tile that heads the Playlists row: YouTube's purple-to-pink
/// gradient with a white thumbs-up, opening the LM browse page.
struct LikedMusicTile: View {
    var side: CGFloat = 160

    var body: some View {
        PushLink {
            DetailView(browseId: "LM", initialTitle: "Liked Music")
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.62, green: 0.42, blue: 0.96),
                                    Color(red: 0.96, green: 0.38, blue: 0.70),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: side, height: side)
                    Image(systemName: "hand.thumbsup.fill")
                        .scaledFont(size: side * 0.42, weight: .semibold)
                        .foregroundStyle(.white)
                }
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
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
