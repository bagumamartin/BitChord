import SwiftUI

extension FeedShelf {
    var hasCollection: Bool {
        guard let id = moreBrowseId, !id.isEmpty else { return false }
        // Recap headers sometimes point back to the listener's own channel.
        return !(id.hasPrefix("UC") && title.localizedCaseInsensitiveContains("recap"))
    }

    /// Whether the shelf has more to show than its row: a collection behind
    /// it, or more cards than fit across a row at once.
    var offersShowAll: Bool { hasCollection || items.count > 5 }
}

/// A shelf destination is a collection of cards. Only individual cards open
/// album, artist or playlist details, or start playback.
struct ShelfCollectionView: View {
    let shelf: FeedShelf
    /// The page's title, where Home names the shelf differently from the feed.
    var title: String? = nil
    @State private var results: [ShelfCard] = []
    @State private var next: String?
    @State private var seenTokens = Set<String>()
    @State private var loading = false
    @State private var failed = false
    @State private var generation = PageSession.generation()

    private var cards: [ShelfCard] { results.isEmpty ? shelf.items : results }

    var body: some View {
        if shelf.moreBrowseId == "FEmusic_moods_and_genres" {
            MoodDirectory().navigationTitle("Moods & genres")
        } else {
            collection
        }
    }

    private var collection: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width - 40)
            let videos = shelf.layout == "VIDEO" || (!cards.isEmpty && cards.allSatisfy { $0.isVideo == true })
            let count = max(1, Int((width + 16) / (videos ? 280 : 166)))
            let side = max(1, (width - CGFloat(count - 1) * 16) / CGFloat(count))
            ScrollView {
                LazyVStack(spacing: 16) {
                    if loading && results.isEmpty { ProgressView("Loading collection…") }
                    if failed && !loading {
                        Text(results.isEmpty ? "Showing the Home selection. The full collection couldn’t load." : "More items couldn’t load.")
                            .foregroundStyle(.secondary)
                        Button("Retry") { Task { await load(next) } }
                    }
                    if shelf.layout == "LIST" && !videos {
                        ShelfTrackGrid(cards: cards, context: shelf.title)
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: 16, alignment: .top), count: count), spacing: 20) {
                            ForEach(cards) { card in
                                if videos || card.isVideo == true {
                                    ShelfVideoCard(card: card, preferTrack: true, width: side, videoShelf: shelf.title)
                                } else {
                                    ShelfCardView(card: card, artworkSide: side, preferTrack: true)
                                }
                            }
                        }
                    }
                    if let next, !failed {
                        ProgressView().id(next).task(id: next) { await load(next) }
                    }
                }
                .padding(20)
                .padding(.bottom, 90)
            }
        }
        .navigationTitle((title ?? shelf.title).localizedLabel)
        .task { if results.isEmpty { await load(nil) } }
    }

    private func load(_ token: String?) async {
        guard !loading, shelf.hasCollection, let id = shelf.moreBrowseId, generation == PageSession.generation() else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await InnertubeFeed.shared.collection(browseId: id, params: shelf.moreParams, token: token)
            guard !Task.isCancelled, generation == PageSession.generation() else { return }
            var ids = Set(results.map(\.id))
            let added = page.shelves.flatMap(\.items).filter { ids.insert($0.id).inserted }
            if let token { seenTokens.insert(token) }
            results += added
            failed = results.isEmpty
            next = page.continuation.flatMap { added.isEmpty || $0.isEmpty || seenTokens.contains($0) ? nil : $0 }
        } catch {
            guard !Task.isCancelled, generation == PageSession.generation() else { return }
            AuthController.reportIfSessionExpired(error)
            failed = true
        }
    }
}
