import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BitChordShared
import UniformTypeIdentifiers

/// Made for You — personalized mixes, quick picks, and recaps pulled from the
/// listener's YouTube Music home feed.
///
/// The home feed (`FEmusic_home`) carries the service's personalized shelves —
/// "My Mix" rails, quick picks, recaps, and similar "made for you" groupings —
/// alongside the recents rail and new releases. This view loads that same feed
/// and surfaces the personalized shelves, so the listener gets one clean
/// destination for everything the service picked for them rather than hunting
/// through Home.
struct MadeForYouView: View {
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel
    @State private var feed = FeedLoader(.home)

    /// Shelves that read as personalized "made for you" content rather than
    /// recents or generic new releases.
    private var personalizedShelves: [FeedShelf] {
        guard case .loaded(let shelves) = feed.phase else { return [] }
        return shelves.filter { isPersonalizedShelf($0) }
    }

    var body: some View {
        Group {
            if !auth.signedIn {
                EmptyStateView(
                    icon: Image(.bchLibrary),
                    title: "Sign in for personalized picks",
                    subtitle: "Mixes, quick picks and recaps made for you show up here.",
                    buttonTitle: "Sign In"
                ) { auth.loginPresented = true }
            } else {
                content
            }
        }
        .navigationTitle("Made for You")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            TopBarLeadingItems()
            ToolbarItem(placement: .topBarTrailing) {
                TopBarAccountButton()
            }
        }
        #endif
        .task(id: auth.sessionEpoch) { await feed.load(force: false, epoch: auth.sessionEpoch) }
        .refreshable { await feed.load(force: true, epoch: auth.sessionEpoch) }
    }

    @ViewBuilder
    private var content: some View {
        switch feed.phase {
        case .loading:
            ScrollView { FeedSkeleton() }
        case .failed(let message):
            EmptyStateView(
                icon: Image(.bchMusicNote),
                title: "Made for You couldn't load",
                subtitle: message,
                buttonTitle: "Retry"
            ) { Task { await feed.load(force: true, epoch: auth.sessionEpoch) } }
        case .loaded:
            if personalizedShelves.isEmpty {
                EmptyStateView(
                    icon: Image(.bchMusicNote),
                    title: "No personalized picks yet",
                    subtitle: "Listen a little more and your mixes and picks will show up here.",
                    buttonTitle: nil, action: nil
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        ForEach(personalizedShelves) { shelf in
                            ShelfCarousel(shelf: shelf, preferTrack: true)
                        }
                        if feed.loadingMore {
                            ProgressView("Loading more")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                }
            }
        }
    }

    /// Whether a shelf is personalized "made for you" content. The service
    /// titles these variously — "My Mix", "My Supermix", "Quick Picks", recaps,
    /// and similar — so this matches the common patterns rather than one
    /// exact string.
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
