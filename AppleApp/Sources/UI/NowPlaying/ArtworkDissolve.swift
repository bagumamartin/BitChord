import SwiftUI
import BitChordShared

/// Brings each new item in over the one before it.
///
/// The outgoing layer stays opaque until the incoming one has covered it. A
/// plain cross-fade has both layers half transparent in the middle, which lets
/// whatever is behind show through and reads as a dip on every track change.
struct DissolveStack<Item, Content: View>: View {
    let item: Item?
    /// What counts as a different picture. A changed item with the same key is
    /// swapped in place, without a fade.
    let key: String?
    /// Changes when the item for the same key has something new to draw, such
    /// as artwork bytes that arrived late.
    var revision = 0
    var duration: Double = 0.45
    /// Runs before an incoming layer is shown, so a cover that is still being
    /// fetched does not fade in as a placeholder.
    var prepare: (Item) async -> Void = { _ in }
    @ViewBuilder let content: (Item) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var layers: [Layer] = []

    private struct Layer: Identifiable {
        let id = UUID()
        let key: String
        var item: Item
        var opacity: Double
    }

    init(
        item: Item?,
        key: String?,
        revision: Int = 0,
        duration: Double = 0.45,
        prepare: @escaping (Item) async -> Void = { _ in },
        @ViewBuilder content: @escaping (Item) -> Content
    ) {
        self.item = item
        self.key = key
        self.revision = revision
        self.duration = duration
        self.prepare = prepare
        self.content = content
        if let item, let key {
            _layers = State(initialValue: [Layer(key: key, item: item, opacity: 1)])
        }
    }

    var body: some View {
        ZStack {
            ForEach(layers) { layer in
                content(layer.item)
                    .opacity(layer.opacity)
            }
        }
        .task(id: key) { await bringIn() }
        .onChange(of: revision) {
            guard let item, let index = layers.lastIndex(where: { $0.key == key }) else { return }
            layers[index].item = item
        }
    }

    private func bringIn() async {
        guard let item, let key else {
            guard !layers.isEmpty else { return }
            reveal(nil)
            return
        }
        // An incoming layer that never got to show is no longer wanted.
        layers.removeAll { $0.opacity == 0 }
        if layers.last?.key == key { return }
        await prepare(item)
        guard !Task.isCancelled else { return }
        let layer = Layer(key: key, item: item, opacity: 0)
        layers.append(layer)
        // One turn of the run loop with the layer in the tree at zero, or it
        // would be inserted already at its final opacity.
        await Task.yield()
        guard !Task.isCancelled else { return }
        reveal(layer.id)
    }

    /// Fades `id` in and drops everything beneath it, or fades everything out
    /// when there is nothing to replace it with.
    private func reveal(_ id: UUID?) {
        func finish() {
            if let id {
                guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
                layers.removeFirst(index)
            } else {
                layers.removeAll { $0.opacity == 0 }
            }
        }
        func settle() {
            for index in layers.indices {
                if id == nil { layers[index].opacity = 0 }
                else if layers[index].id == id { layers[index].opacity = 1 }
            }
        }
        if reduceMotion {
            settle()
            finish()
        } else {
            withAnimation(.easeInOut(duration: duration)) { settle() } completion: { finish() }
        }
    }
}

/// The player's still cover, dissolving from one track's to the next.
///
/// Two tracks off the same album share a cover, and that is not a change.
struct DissolvingArtwork: View {
    var entry: QueueEntry?
    var side: CGFloat

    var body: some View {
        if let entry {
            DissolveStack(
                item: entry,
                key: Self.key(entry),
                revision: entry.artworkData?.count ?? 0,
                prepare: { await Self.warm($0, side: side) }
            ) { ArtworkView(entry: $0, side: side) }
        } else {
            ArtworkView(entry: nil, side: side)
        }
    }

    static func key(_ entry: QueueEntry) -> String { entry.thumbnailUrl ?? entry.id }

    /// The address [ArtworkView] caches a cover under at this size.
    static func sizedURL(_ url: String, side: CGFloat) -> String {
        SharedArtwork.sized(url, Int((side * PlatformScale.current).rounded())) ?? url
    }

    /// Puts the cover in the memory cache at the size [ArtworkView] will ask
    /// for. Gives up waiting after a second: past that the old cover would be
    /// sitting under the new track's title.
    static func warm(_ entry: QueueEntry, side: CGFloat) async {
        guard entry.artworkData == nil, let url = entry.thumbnailUrl else { return }
        let sized = sizedURL(url, side: side)
        guard ArtworkCache.shared.get(sized) == nil else { return }
        // Not a task group: a group waits for its cancelled children, and a
        // disk read or decode in progress would hold the wait open.
        let load = Task { _ = await ArtworkCache.shared.load(sized) }
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if ArtworkCache.shared.get(sized) != nil { return }
            try? await Task.sleep(for: .milliseconds(30))
        }
        _ = load
    }
}

/// Fetches the next track's cover while this one plays, so the change has the
/// picture and its blurred backdrop ready.
struct NextArtworkWarmer: ViewModifier {
    let next: QueueEntry?
    let side: CGFloat

    func body(content: Content) -> some View {
        content.task(id: next.map(DissolvingArtwork.key)) {
            guard let next, side > 0 else { return }
            // Out of the way of the track change that made this the next one.
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await DissolvingArtwork.warm(next, side: side)
            await PlayerBackdrops.warm(next)
        }
    }
}

/// Everything the player draws behind a cover, made before it is needed.
enum PlayerBackdrops {
    static func warm(_ entry: QueueEntry) async {
        _ = await ArtworkPalette.mesh(data: entry.artworkData, url: entry.thumbnailUrl, seed: entry.id.hashValue)
        await ArtworkContinuation.warm(entry)
        await FullArtworkBlurBackdrop.warm(entry)
    }
}
