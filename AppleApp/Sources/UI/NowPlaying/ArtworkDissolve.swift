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
    /// The audio blend's progress, 0...1, while an Automix fade is in flight.
    /// While non-nil the incoming layer follows it instead of the timed
    /// dissolve, so the picture moves in step with the audio; nil keeps the
    /// ordinary dissolve. The outgoing layer stays opaque underneath, as
    /// upstream keeps it.
    var blendProgress: Double?
    /// Runs before an incoming layer is shown, so a cover that is still being
    /// fetched does not fade in as a placeholder.
    var prepare: (Item) async -> Void = { _ in }
    @ViewBuilder let content: (Item) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var layers: [Layer] = []
    /// The layer the blend is driving, if any.
    @State private var blendLayerID: UUID?
    /// The latest blend progress, mirrored into state so the async bring-in
    /// reads the current value rather than the one its render captured.
    @State private var latestBlendProgress: Double?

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
        blendProgress: Double? = nil,
        prepare: @escaping (Item) async -> Void = { _ in },
        @ViewBuilder content: @escaping (Item) -> Content
    ) {
        self.item = item
        self.key = key
        self.revision = revision
        self.duration = duration
        self.blendProgress = blendProgress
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
        .onChange(of: blendProgress) {
            latestBlendProgress = blendProgress
            applyBlend()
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
        // The render this task started from may be a tick stale by the time
        // the prepare finishes; the mirrored state carries the current value.
        latestBlendProgress = blendProgress
        await prepare(item)
        guard !Task.isCancelled else { return }
        let layer = Layer(key: key, item: item, opacity: 0)
        layers.append(layer)
        // One turn of the run loop with the layer in the tree at zero, or it
        // would be inserted already at its final opacity.
        await Task.yield()
        guard !Task.isCancelled else { return }
        if latestBlendProgress != nil {
            // The audio blend drives this layer; start it where the audio
            // already is rather than at zero.
            blendLayerID = layer.id
            applyBlend()
        } else {
            reveal(layer.id)
        }
    }

    /// Moves the blend-driven layer to the audio's progress. The opacity only
    /// ever rises: a sample that lands a hair behind the last frame's
    /// interpolation must not step the picture back.
    private func applyBlend() {
        guard let id = blendLayerID,
              let index = layers.firstIndex(where: { $0.id == id })
        else { return }
        if let progress = latestBlendProgress {
            let target = max(layers[index].opacity, ArtworkBlendMachine.eased(progress))
            if target >= 1 {
                // The audio blend is over; the incoming picture owns the
                // frame and the outgoing layer goes, with no second dissolve.
                layers[index].opacity = 1
                layers.removeFirst(index)
                blendLayerID = nil
            } else if target > layers[index].opacity {
                // One sample interval of linear interpolation carries the
                // picture to the next tick; nothing runs per frame.
                withAnimation(.linear(duration: 0.3)) {
                    layers[index].opacity = target
                }
            }
        } else {
            // The blend ended away from its end: a skip moved the session to
            // another item, or a seek bailed the engine's fade. Settle on
            // whatever is playing now — the current item if it is this layer,
            // otherwise the new item's own bring-in dissolves over this stack.
            blendLayerID = nil
            if layers[index].key == key { reveal(id) }
        }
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
/// During an Automix blend the dissolve follows the audio's own progress
/// instead of running on a timer. When `mixes` is on, the side is large
/// enough and both covers are ready, a visual mix is drawn over it: the picture is mixed in the style the audio's technique asks
/// for, so eyes and ears agree.
struct DissolvingArtwork: View {
    var entry: QueueEntry?
    var side: CGFloat
    /// Whether this copy takes part in visual mixing. Small or reflected
    /// copies opt out; below `minMixSide` the plain dissolve always runs.
    var mixes: Bool = true
    @Environment(PlaybackController.self) private var controller: PlaybackController?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDimFlashingLights) private var dimFlashingLights
    @State private var blend = ArtworkBlendModel()
    @State private var visuals = VisualMixCoordinator()

    /// Below this side the plain dissolve is cheaper and reads the same.
    /// With the video switched on, [PictureMixLayer] draws the mix instead.
    private var canMix: Bool { mixes && side >= 160 && !VideoPlayback.shared.pictureWanted }

    /// The pair the armed plan is about, while no blend is running.
    private var armedPair: String? {
        guard canMix, let controller, !controller.smartMixInProgress,
              controller.pendingAutomixPlan != nil,
              let current = controller.current, let next = controller.upNextEntry
        else { return nil }
        return "\(current.id)→\(next.id)"
    }

    var body: some View {
        ZStack {
            if let entry {
                DissolveStack(
                    item: entry,
                    key: Self.key(entry),
                    revision: entry.artworkData?.count ?? 0,
                    blendProgress: blend.progress,
                    prepare: { await Self.warm($0, side: side) }
                ) { ArtworkView(entry: $0, side: side) }
            } else {
                ArtworkView(entry: nil, side: side)
            }
            // Over the dissolve, never instead of it: a stage that has no frame
            // yet, or cannot draw, leaves the cover as it always was.
            if let mix = visuals.mix {
                VisualMixStage(
                    mix: mix,
                    isPaused: controller?.isPlaying == false,
                    mixBeat: { [weak controller] in controller?.mixBeat() },
                    blendProgress: { [blend] in blend.progress }
                )
                .id(mix.id)
                .frame(width: side, height: side)
                .allowsHitTesting(false)
            }
        }
        .artworkBlendWiring(controller: controller, model: blend)
        .task(id: armedPair) {
            guard armedPair != nil else { return }
            visuals.prepare(outgoing: controller?.current, incoming: controller?.upNextEntry, side: side)
        }
        .onChange(of: blend.progress != nil) { _, blending in
            guard blending, canMix, let session = controller?.mixViewSession else { visuals.end(); return }
            visuals.begin(
                plan: session.runningPlan, outgoing: session.runningOutgoingEntry,
                incoming: controller?.current,
                reduceMotion: reduceMotion, dimFlashingLights: dimFlashingLights
            )
        }
        .onDisappear { visuals.leave() }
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
        guard let url = entry.thumbnailUrl, entry.artworkData == nil || url.hasPrefix("http") else { return }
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
