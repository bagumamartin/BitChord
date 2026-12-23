import SwiftUI

/// The Library's Recap section, all of it YouTube Music's own: "Your Recaps",
/// the "Badges" shelf when there are any, and the year's playlists YouTube puts
/// beside them. Nothing signed out or without a Recap.
struct RecapLibrarySection: View {
    var inset: CGFloat = 24
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(PlaybackController.self) private var controller
    @State private var store = RecapStore.shared
    @State private var shelfWidth: CGFloat = 430
    @State private var storyEntry: RecapEntry?

    private var tileGap: CGFloat { 14 }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if auth.signedIn, let page = store.page, !page.isEmpty {
                recapsShelf(page)
                if !page.badges.isEmpty {
                    badgesShelf(page.badges)
                }
                if !page.popular.isEmpty {
                    popularShelf(page.popular)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
        .task(id: auth.sessionEpoch) {
            if auth.signedIn {
                await store.load()
            } else {
                store.reset()
            }
        }
        .onChange(of: auth.sessionEpoch) { _, _ in
            store.reset()
        }
        .modifier(RecapStoryPresentation(storyEntry: $storyEntry, page: store.page))
    }

    // MARK: - Your Recaps

    private func recapsShelf(_ page: RecapPage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Your Recaps"))
                .font(Theme.Fonts.sectionTitle)
                .padding(.horizontal, inset)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    ForEach(page.recaps) { entry in
                        RecapCardView(entry: entry, width: cardWidth, onOpen: {
                            storyEntry = entry
                        }, onPlay: {
                            Task { await playRecap(entry) }
                        })
                        .environment(store)
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

    private func playRecap(_ entry: RecapEntry) async {
        guard let songs = try? await store.songs(for: entry) else { return }
        let entries = songs.map { $0.asEntry(fallbackArt: entry.coverUrl) }
        guard !entries.isEmpty else { return }
        controller.play(entries, context: entry.title, contextID: entry.browseId)
    }

    /// The same for every card: a part of the next one shows at the edge.
    private var cardWidth: CGFloat {
        guard shelfWidth >= 700 else { return min(170, max(140, (shelfWidth * 0.4).rounded())) }
        return min(210, max(170, ((shelfWidth - inset * 2 - tileGap * 4) / 5).rounded(.down)))
    }

    // MARK: - YouTube Music playlists

    private func popularShelf(_ cards: [ShelfCard]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("YouTube Music playlists")
                .font(Theme.Fonts.sectionTitle)
                .padding(.horizontal, inset)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    ForEach(cards) { ShelfCardView(card: $0, artworkSide: cardWidth) }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }

    // MARK: - Badges

    private func badgesShelf(_ badges: [RecapBadge]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Badges"))
                .font(Theme.Fonts.sectionTitle)
                .padding(.horizontal, inset)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: tileGap) {
                    ForEach(badges) { badge in
                        RecapBadgeView(badge: badge)
                    }
                }
                .padding(.vertical, 2)
            }
            .contentMargins(.horizontal, inset, for: .scrollContent)
        }
    }
}

/// One monthly badge: the artist picture in a circle with YouTube's badge
/// picture on its corner, YouTube's title and detail text. Tap opens the
/// artist when the response carried the channel link.
struct RecapBadgeView: View {
    let badge: RecapBadge
    @Environment(AppModel.self) private var appModel

    private let imageSide: CGFloat = 56

    var body: some View {
        Button {
            if let artistId = badge.artistBrowseId, !artistId.isEmpty {
                appModel.pendingDetail = .detail(browseId: artistId, title: badge.title)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    ArtworkView(url: badge.imageUrl, data: nil, side: imageSide * 2, fill: true)
                        .frame(width: imageSide, height: imageSide)
                        .clipShape(Circle())
                    if let badgeUrl = badge.badgeUrl {
                        ArtworkView(url: badgeUrl, data: nil, side: 24, fill: true)
                            .frame(width: 24, height: 24)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(.background, lineWidth: 2))
                            .offset(x: 4, y: 4)
                    }
                }
                .frame(width: imageSide + 4, height: imageSide + 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(badge.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if !badge.detail.isEmpty {
                        Text(badge.detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(width: 160, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(badge.artistBrowseId == nil)
        .accessibilityLabel("\(badge.title). \(badge.detail)")
    }
}
