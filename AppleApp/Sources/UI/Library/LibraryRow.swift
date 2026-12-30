import SwiftUI
import BitChordShared

/// Whether the library's pages list what they hold or show it as a grid. One
/// choice for all of them.
enum LibraryLayout {
    static let listKey = "library_shows_list"
}

/// Switches the library's pages between rows and a grid.
struct LibraryLayoutButton: View {
    /// The round glass the page's other toolbar buttons have, on iOS.
    var circled = false
    @AppStorage(LibraryLayout.listKey) private var asList = false

    private var title: LocalizedStringKey { asList ? "Show as Grid" : "Show as List" }
    private var symbol: String { asList ? "square.grid.2x2" : "list.bullet" }

    var body: some View {
        #if os(iOS)
        if circled {
            Button { asList.toggle() } label: {
                Image(systemName: symbol)
                    .scaledFont(size: 14, weight: .medium)
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .toolbarChrome(in: Circle())
            }
            .buttonStyle(ProfileCircleButtonStyle())
            .accessibilityLabel(title)
        } else {
            plain
        }
        #else
        plain
        #endif
    }

    private var plain: some View {
        Button(title, systemImage: symbol) { asList.toggle() }
            .help(title)
    }
}

/// One line of a library list: square art, the title in bold, and what it is
/// under it.
struct LibraryRow<Artwork: View>: View {
    static var artSide: CGFloat { 54 }

    let title: String
    var subtitle: String?
    var isExplicit = false
    var isPinned = false
    var isCurrent = false
    var opens = true
    @ViewBuilder var artwork: Artwork
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            artwork
                .frame(width: Self.artSide, height: Self.artSide)
                .clipShape(.rect(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isCurrent ? Theme.accent : .primary)
                        .lineLimit(1)
                    if isExplicit { ExplicitMark(color: .secondary, size: 11) }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if isPinned {
                Image(systemName: "pin.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Pinned")
            }
            if opens {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background {
            RoundedRectangle(cornerRadius: Theme.Metrics.rowRadius, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.06) : .clear)
        }
        // The highlight reaches past the page's margin; the art does not.
        .padding(.horizontal, -8)
        .contentShape(.rect)
        .onHover { hovering = $0 }
    }
}

/// A saved playlist or album as a row, doing all that its card does.
struct LibraryCardRow: View {
    let card: ShelfCard
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        ShelfCardTap(card: card) {
            LibraryRow(
                title: card.title,
                subtitle: card.subtitle,
                isExplicit: card.isExplicit == true,
                isPinned: PlaylistPinning.pinnedIds().contains(card.browseId ?? ""),
                isCurrent: controller.marks.role(card.videoId) != .idle,
                opens: card.browseId?.isEmpty == false
            ) {
                ArtworkView(url: card.thumbnailUrl, data: nil, side: LibraryRow<EmptyView>.artSide, fill: true)
            }
        }
        .shelfCardContextMenu(card)
    }
}

/// Liked Music as a row, for a library whose playlists do not list it.
struct LikedMusicRow: View {
    var body: some View {
        PushLink {
            DetailView(browseId: "VLLM", initialTitle: "Liked Music")
        } label: {
            LibraryRow(title: String(localized: "Liked Music"), subtitle: String(localized: "Songs you liked")) {
                LikedMusicArtwork(side: LibraryRow<EmptyView>.artSide, cornerRadius: 0)
            }
        }
        .buttonStyle(.plain)
    }
}

struct NewPlaylistRow: View {
    let onCreate: () -> Void

    var body: some View {
        Button(action: onCreate) {
            LibraryRow(title: String(localized: "New Playlist"), subtitle: String(localized: "Saved to YouTube Music"), opens: false) {
                Image(systemName: "plus")
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Creates a playlist")
    }
}
