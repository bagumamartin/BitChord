import SwiftUI
import BitChordShared

/// The visual mix while the music video is switched on: video to video, video
/// to cover or cover to video, over both the sleeve and the video card.
///
/// Those two stay where they are underneath and are hidden only once the mix
/// has a frame up, so nothing flashes at either end.
struct PictureMixLayer: View {
    /// How a cover and a video are drawn on this stage.
    var cover = VisualMixCoordinator.Place()
    var picture = VisualMixCoordinator.Place(inset: 12, radius: 12)
    /// The full-screen player's own stage; it covers the other one.
    var theater = false
    /// True while the mix covers what is underneath.
    @Binding var covering: Bool

    @Environment(PlaybackController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDimFlashingLights) private var dimFlashingLights
    @State private var blend = ArtworkBlendModel()
    @State private var visuals = VisualMixCoordinator()
    @State private var side: CGFloat = 0

    private var video: VideoPlayback { .shared }

    private var armedPair: String? {
        guard takesPart, video.pictureWanted, side > 0, !controller.smartMixInProgress,
              controller.pendingAutomixPlan != nil,
              let current = controller.current, let next = controller.upNextEntry
        else { return nil }
        return "\(current.id)→\(next.id)"
    }

    private var takesPart: Bool { VideoTheaterHost.shared.presented == theater && !video.pictureInPictureActive }

    var body: some View {
        ZStack {
            Color.clear
            if let mix = visuals.mix {
                VisualMixStage(
                    mix: mix,
                    isPaused: !controller.isPlaying,
                    mixBeat: { [weak controller] in controller?.mixBeat() },
                    blendProgress: { [blend] in blend.progress },
                    onFirstFrame: {
                        guard visuals.mix != nil else { return }
                        covering = true
                        video.coverOutgoingDeck()
                    }
                )
                .id(mix.id)
                .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onGeometryChange(for: CGFloat.self) { min($0.size.width, $0.size.height) } action: { side = $0 }
        .artworkBlendWiring(controller: controller, model: blend)
        .task(id: armedPair) {
            guard armedPair != nil else { return }
            visuals.prepare(outgoing: controller.current, incoming: controller.upNextEntry, side: side)
        }
        .onChange(of: blend.progress != nil) { _, blending in
            guard blending else { end(); return }
            // One turn later: the same update hands over the outgoing picture.
            Task { await begin() }
        }
        .onChange(of: controller.isPlaying) { _, playing in
            if playing { video.outgoingDeck?.player.play() } else { video.outgoingDeck?.player.pause() }
        }
        .onAppear { if !reduceMotion { video.mixStages += 1 } }
        .onDisappear {
            if !reduceMotion { video.mixStages = max(0, video.mixStages - 1) }
            // Another surface may still be holding the picture.
            if visuals.mix != nil { video.endOutgoingDeck() }
            visuals.leave()
            covering = false
        }
    }

    private func begin() async {
        guard takesPart, blend.progress != nil, video.pictureWanted || video.outgoingDeck != nil else { return }
        let session = controller.mixViewSession
        // Usually ready since the mix was planned. A cover that is not is
        // fetched now; one that is going out has to be here to start from.
        visuals.prepare(outgoing: session.runningOutgoingEntry, incoming: controller.current, side: side)
        if video.outgoingDeck == nil {
            let deadline = ContinuousClock.now + .seconds(2)
            while !visuals.hasCover(session.runningOutgoingEntry), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        guard takesPart, blend.progress != nil else { return }
        visuals.begin(
            plan: session.runningPlan, outgoing: session.runningOutgoingEntry,
            incoming: controller.current,
            reduceMotion: reduceMotion, dimFlashingLights: dimFlashingLights,
            deck: video.outgoingDeck, live: true,
            cover: cover, video: picture
        )
        PlaybackDebugLog.shared.record(
            "visual mix: \(visuals.mix.map { "\($0.style) from \($0.outgoing.isVideo ? "video" : "cover")" } ?? "not drawn")",
            about: controller.current?.videoId
        )
    }

    private func end() {
        covering = false
        guard visuals.mix != nil else { return }
        withAnimation(.easeOut(duration: 0.2)) { visuals.end() }
        video.endOutgoingDeck()
    }
}
