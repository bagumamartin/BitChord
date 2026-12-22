import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BitChordShared
import UniformTypeIdentifiers

/// Made for You — the listener's personalized mixes: My Supermix, Liked Music,
/// Archive Mix, Replay Mix, Discover Mix, the My Mix rails, New Release Mix and
/// the mood supermixes, from the service's own "mixed for you" browse page
/// (`FEmusic_mixed_for_you`). Every shelf that page answers is flattened into
/// one responsive artwork grid, deduplicated in order.
///
/// A brand-new account answers that page empty, so the view then falls back to
/// the personalized mix shelves of the home feed rather than showing nothing.
struct MadeForYouView: View {
    /// The page title. "Made for You" by default; a caller embedding the same
    /// mixes under another name passes its own.
    var navigationTitle: String = String(localized: "Made for You")
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var items: [ShelfCard] = []
    @State private var phase: Phase = .loading
    @State private var dataGeneration: Int64?

    enum Phase { case loading, loaded, failed(String) }

    /// The page inset: 24pt on the Mac and on regular-width iPad, 16pt on a
    /// phone, so the adaptive grid still fits two columns on a compact width.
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
                    title: "Sign in for personalized picks",
                    subtitle: "Mixes and supermixes made for you show up here.",
                    buttonTitle: "Sign In"
                ) { auth.loginPresented = true }
            } else {
                content
            }
        }
        .navigationTitle(navigationTitle)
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
        .refreshable { await load(force: true) }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ScrollView { SkeletonGrid() }
        case .failed(let message):
            EmptyStateView(
                icon: Image(.bchMusicNote),
                title: "Made for You couldn't load",
                subtitle: message,
                buttonTitle: "Retry"
            ) { Task { await load(force: true) } }
        case .loaded:
            if items.isEmpty {
                EmptyStateView(
                    icon: Image(.bchMusicNote),
                    title: "No mixes yet",
                    subtitle: "Listen a little more and your mixes will show up here.",
                    buttonTitle: nil, action: nil
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        #if os(macOS)
                        // The Mac toolbar title is small, so the page carries
                        // its own large bold header; iOS gets the same header
                        // from the large navigation title and must not draw it
                        // twice.
                        Text(navigationTitle)
                            .font(.largeTitle.bold())
                            .padding(.horizontal, inset)
                        #endif
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 165, maximum: 215), spacing: 18)],
                            spacing: 24
                        ) {
                            ForEach(items) { card in
                                MadeForYouGridCard(card: card)
                            }
                        }
                        .padding(.horizontal, inset)
                    }
                    .padding(.vertical, 20)
                }
            }
        }
    }

    private func load(force: Bool = false) async {
        guard auth.signedIn else { items = []; phase = .loading; return }
        let generation = PageSession.generation()
        if dataGeneration != generation { items = []; dataGeneration = generation }
        if items.isEmpty { phase = .loading }
        do {
            var flattened = flatten(
                try await InnertubeFeed.shared.madeForYou(force: force)
            )
            guard generation == PageSession.generation(), !Task.isCancelled else { return }
            if flattened.isEmpty {
                // A new account has no mixes on the mixed-for-you page yet;
                // the home feed's personalized shelves still carry its picks.
                let home = try await InnertubeFeed.shared.home()
                guard generation == PageSession.generation(), !Task.isCancelled else { return }
                flattened = flatten(home.shelves.filter { isPersonalizedShelf($0) })
            }
            items = flattened
            phase = .loaded
        } catch {
            guard generation == PageSession.generation(), !Task.isCancelled else { return }
            AuthController.reportIfSessionExpired(error)
            if items.isEmpty { phase = .failed(error.localizedDescription) }
        }
    }

    /// Every shelf's cards in order, deduplicated by browse id, then video id,
    /// then the card's own id — the same card can appear on several shelves.
    private func flatten(_ shelves: [FeedShelf]) -> [ShelfCard] {
        var seen = Set<String>()
        var result: [ShelfCard] = []
        for card in shelves.lazy.flatMap(\.items) {
            if let bid = card.browseId, bid == "LM" || bid == "VLLM" { continue }
            let key = card.browseId ?? card.videoId ?? card.id
            if seen.insert(key).inserted { result.append(card) }
        }
        return result
    }

    /// Whether a home-feed shelf is personalized "made for you" content. The
    /// service titles these variously — "My Mix", "My Supermix", "Quick Picks",
    /// recaps, and similar — so this matches the common patterns rather than
    /// one exact string.
    private func isPersonalizedShelf(_ shelf: FeedShelf) -> Bool {
        let title = shelf.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Recents and new releases are not "made for you" — they are history
        // and catalogue.
        if title == "recents" || title == "recently played" { return false }
        if title.contains("new release") { return false }
        // Personalized rails.
        if title.contains("mix") { return true }
        if title.contains("quick pick") { return true }
        if title.contains("recap") { return true }
        if title.contains("made for") { return true }
        if title.contains("your ") { return true }
        if title.contains("for you") { return true }
        if title.contains("because you") { return true }
        return false
    }
}

/// One mix in the Made for You grid: a square sleeve that fills its adaptive
/// column rather than a fixed side, with the title and subtitle under it. Tap
/// behaviour and context menu are the ones every shelf card in the app shares
/// (`ShelfCardTap`, `shelfCardContextMenu`), so a mix opens its detail page and
/// a track card starts its radio exactly as it does on Home and Library.
struct MadeForYouGridCard: View {
    let card: ShelfCard
    @Environment(PlaybackController.self) private var controller
    /// Whether the pointer is over the card; the play affordance is a Mac
    /// pointer gesture, so it only ever shows on hover.
    @State private var hovering = false

    /// Whether this card is the track loaded in the player right now.
    private var isCurrentTrack: Bool {
        guard let videoId = card.videoId, !videoId.isEmpty else { return false }
        return controller.current?.id == videoId
    }

    var body: some View {
        ShelfCardTap(card: card) {
            VStack(alignment: .leading, spacing: 8) {
                ArtworkView(url: card.thumbnailUrl, data: nil, side: 215, fill: true)
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                    .modifier(NowPlayingCardAccent(
                        isCurrent: isCurrentTrack,
                        isPlaying: controller.isPlaying
                    ))
                    .overlay(alignment: .bottomTrailing) {
                        if hovering {
                            Image(systemName: "play.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(10)
                                .background(.black.opacity(0.45), in: Circle())
                                .padding(8)
                                .transition(.opacity)
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(card.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isCurrentTrack ? Theme.accent : .primary)
                            .lineLimit(1)
                        if card.isExplicit == true {
                            ExplicitMark(color: .secondary, size: 11)
                        }
                    }
                    if let subtitle = card.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .modifier(MacCardHoverLift())
        }
        .shelfCardContextMenu(card)
    }
}
