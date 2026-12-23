import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The shelves Speed Dial is drawn from, by the titles YouTube gives them.
///
/// Port of upstream `SPEED_DIAL_SOURCE_TITLES` (SpeedDialShelf.kt). YouTube
/// Music's apps replaced Listen again with Speed dial: the same picks of what
/// the account plays most — songs, albums, artists, playlists — laid out as a
/// grid. The web feed this app reads still sends that shelf as Listen again,
/// so that is Speed dial's source; a shelf YouTube already calls Speed dial is
/// taken too, should the web feed start sending one. Matched whole and
/// case-blind in the languages they have been seen in, as Home matches its
/// other named shelves: the feed marks them no other way.
private let speedDialSourceTitles = [
    "Speed dial",
    "Panggilan cepat",
    "Quay số nhanh",
    "スピードダイヤル",
    "스피드 다이얼",
    "Listen again",
    "Nghe lại",
    "もう一度聴く",
    "Dengarkan lagi",
    "Putar ulang",
    "다시 듣기",
]

/// Whether a Home shelf is the one Speed Dial is drawn from.
@MainActor
func isSpeedDialSource(title: String) -> Bool {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return (speedDialSourceTitles + [SpeedDialTitle.shared.learned].compactMap { $0 })
        .contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
}

/// What YouTube calls that shelf in a language not listed above, found by
/// looking for the shelf that holds what the English one does. Asked once per
/// language and remembered.
@MainActor @Observable
final class SpeedDialTitle {
    static let shared = SpeedDialTitle()
    private(set) var learned: String?
    private var language: String?

    func learn(from shelves: [FeedShelf]) async {
        let current = Innertube.shared.currentLanguage
        let key = "speed_dial_title:\(current)"
        if language != current {
            language = current
            let saved = PlatformSettings.shared.getString(key: key, default: "")
            learned = saved.isEmpty ? nil : saved
        }
        guard current != "en", !shelves.contains(where: { isSpeedDialSource(title: $0.title) }),
              let english = try? await InnertubeFeed.shared.inEnglish(mixes: false),
              let source = english.first(where: { isSpeedDialSource(title: $0.title) }) else { return }
        let wanted = Self.ids(source)
        let match = shelves.map { ($0, Self.ids($0).intersection(wanted).count) }.max { $0.1 < $1.1 }
        guard current == Innertube.shared.currentLanguage,
              let match, match.1 >= 2, match.1 * 2 >= wanted.count else { return }
        learned = match.0.title
        PlatformSettings.shared.putString(key: key, value: match.0.title)
    }

    private static func ids(_ shelf: FeedShelf) -> Set<String> {
        Set(shelf.items.compactMap { $0.browseId ?? $0.videoId })
    }
}

// MARK: - Metrics

/// Tiles stacked in each column of the grid.
private let speedDialRows = 3

/// How many columns a phone's row is wide: three whole ones and a sliver of
/// the fourth at the edge, which is what says the row goes on sideways.
private let speedDialColumnsInView: CGFloat = 3.35

private let speedDialGap: CGFloat = 8

/// The largest a tile is let get. A phone in portrait never reaches it; on a
/// tablet, or a phone on its side, tiles stop here and the row shows more
/// columns instead of each cover growing — three rows of full-width thirds ran
/// far below the fold on a tablet.
private let speedDialTileMax: CGFloat = 132

/// A tile's side in a row `available` wide: see `speedDialColumnsInView` and
/// `speedDialTileMax`.
private func speedDialTileSize(available: CGFloat, inset: CGFloat) -> CGFloat {
    let inView = available - inset - speedDialGap * speedDialColumnsInView
    return min(inView / speedDialColumnsInView, speedDialTileMax)
}

// MARK: - Speed Dial Shelf

/// Speed Dial: YouTube's picks of what the account plays most, as a grid of
/// covers three high that scrolls sideways a column at a time.
///
/// Port of upstream `SpeedDialShelf` (SpeedDialShelf.kt). A song starts a
/// station, as any song card on Home does; an album, artist or playlist opens
/// its page.
struct SpeedDialShelf: View {
    let shelf: FeedShelf
    /// The heading, "Speed Dial"; `shelf` is still titled as YouTube sent it.
    var title: String = String(localized: "Speed Dial")
    var preferTrack: Bool = true
    /// The side padding of the page the shelf sits in.
    var inset: CGFloat = 24

    @Environment(PlaybackController.self) private var controller
    @State private var width: CGFloat = 0

    /// The cards that are the current track, for the playing indicator.
    private func isCurrent(_ card: ShelfCard) -> Bool {
        guard let videoId = card.videoId, !videoId.isEmpty else { return false }
        return controller.current?.id == videoId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            FeedSectionHeader(title: title, shelf: shelf)
            ShelfScroller(inset: inset) {
                LazyHStack(alignment: .top, spacing: speedDialGap) {
                    ForEach(Array(shelf.items.chunked(speedDialRows).enumerated()), id: \.offset) { _, column in
                        VStack(spacing: speedDialGap) {
                            ForEach(column) { card in
                                SpeedDialTile(
                                    card: card,
                                    side: tileSide,
                                    preferTrack: preferTrack,
                                    showPlaying: isCurrent(card) && controller.isPlaying
                                )
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private var tileSide: CGFloat {
        guard width > 0 else { return 104 }
        return speedDialTileSize(available: width, inset: inset)
    }
}

/// One Speed Dial tile: its cover filling the tile, and its title along the
/// foot over a light shade.
private struct SpeedDialTile: View {
    let card: ShelfCard
    let side: CGFloat
    var preferTrack: Bool = true
    var showPlaying: Bool = false

    @Environment(PlaybackController.self) private var controller
    @State private var hovering = false

    private var isCurrentTrack: Bool {
        guard let videoId = card.videoId, !videoId.isEmpty else { return false }
        return controller.current?.id == videoId
    }

    var body: some View {
        ShelfCardTap(card: card, preferTrack: preferTrack) {
            ZStack(alignment: .bottom) {
                ArtworkView(url: card.thumbnailUrl, data: nil, side: side)
                    .frame(width: side, height: side)
                LinearGradient(
                    colors: [.clear, .black.opacity(0.6)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .frame(height: side * 0.45)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                Text(card.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.bottom, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showPlaying {
                    PlayingBars(color: .white)
                        .frame(width: 16, height: 12)
                        .padding(6)
                        .background(.black.opacity(0.52), in: Capsule())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
            .frame(width: side, height: side)
            .clipShape(.rect(cornerRadius: 10, style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.06) : .clear)
                    .padding(-4)
            }
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .modifier(MacCardHoverLift())
            .shelfCardContextMenu(card)
            .accessibilityLabel(card.title)
            .accessibilityHint(card.subtitle ?? "")
        }
    }
}

// MARK: - Skeleton

/// Speed Dial's place at the head of Home while the feed loads, to the grid's
/// own metrics so the covers land where the tiles stood. Four columns: the
/// three in view and the sliver of the next.
struct SpeedDialSkeleton: View {
    var inset: CGFloat = 24
    @State private var width: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            SectionTitleSkeleton(width: 120)
            let side = width > 0 ? speedDialTileSize(available: width, inset: inset) : 104
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: speedDialGap) {
                    ForEach(0..<4, id: \.self) { _ in
                        VStack(spacing: speedDialGap) {
                            ForEach(0..<speedDialRows, id: \.self) { _ in
                                SkeletonBlock(height: side, cornerRadius: 10)
                                    .frame(width: side, height: side)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollDisabled(true)
            .contentMargins(.horizontal, inset, for: .scrollContent)
            .padding(.horizontal, -inset)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityHidden(true)
    }
}

private extension Array {
    /// Splits into consecutive runs of `size`, like Kotlin's `chunked`.
    func chunked(_ size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        var out: [[Element]] = []
        var index = startIndex
        while index < endIndex {
            let end = self.index(index, offsetBy: size, limitedBy: endIndex) ?? endIndex
            out.append(Array(self[index..<end]))
            index = end
        }
        return out
    }
}
