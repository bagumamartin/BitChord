import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
import AVKit
import CoreImage
import CoreImage.CIFilterBuiltins
#if os(iOS)
import UIKit
import AVFAudio
#else
import AppKit
#endif

/// Upstream `MeshGradientBackground`: four luminous radial blobs sampled from
/// the sleeve, blurred into a wash. Not SwiftUI `MeshGradient` — that warps a
/// vertex grid and is what tore the artwork's edges. Blobs drift once on a
/// track change, then rest.
struct MeshBackdrop: View {
    var seed: Int
    var artwork: Data? = nil
    /// Where the cover is when its bytes are not in hand: any streamed track.
    var artworkURL: String? = nil

    init(seed: Int, artwork: Data? = nil, artworkURL: String? = nil) {
        self.seed = seed
        self.artwork = artwork
        self.artworkURL = artworkURL
        // In the cover's colours from the first frame when they are known.
        if let mesh = ArtworkPalette.knownMesh(data: artwork, url: artworkURL, seed: seed) {
            _base = State(initialValue: mesh.base)
            _blob0 = State(initialValue: mesh.blobs[0])
            _blob1 = State(initialValue: mesh.blobs[1])
            _blob2 = State(initialValue: mesh.blobs[2])
            _blob3 = State(initialValue: mesh.blobs[3])
            _targetMesh = State(initialValue: mesh)
        }
    }

    @Environment(PlaybackController.self) private var controller: PlaybackController?
    @State private var blend = ArtworkBlendModel()
    @State private var phase: Double = 0
    @State private var shownSeed: Int?
    @State private var base: Color = .black
    @State private var blob0 = Color.clear
    @State private var blob1 = Color.clear
    @State private var blob2 = Color.clear
    @State private var blob3 = Color.clear
    /// The current source's colours, sampled; the blend mixes towards these.
    @State private var targetMesh: ArtworkPalette.MeshBlobs?
    /// The outgoing source's colours, captured when a blend takes over.
    @State private var outgoingMesh: ArtworkPalette.MeshBlobs?
    @State private var lastSource: Source?

    private var reduceBlur: Bool {
        PlatformSettings.shared.getBoolean(key: "reduce_dynamic_blur", default: false)
            || AnalysisResourceGovernor.shared.isBatterySaverActive
    }
    private var reduceAnimation: Bool {
        PlatformSettings.shared.getBoolean(key: "reduce_animation", default: false)
            || AnalysisResourceGovernor.shared.isBatterySaverActive
    }

    var body: some View {
        Group {
            if legacyMesh || AnalysisResourceGovernor.shared.isBatterySaverActive {
                // Static artwork wash: color follows the cover without
                // animated full-screen 64 pt blur redraws.
                base
                    .overlay {
                        LinearGradient(
                            colors: [Color.black.opacity(0.10), Color.black.opacity(0.38)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            } else {
                animatedMesh
            }
        }
        .task(id: Source(seed: seed, artwork: artwork, url: artworkURL)) { await follow() }
        .onChange(of: blend.progress) { applyBlendColors() }
        .artworkBlendWiring(controller: controller, model: blend)
    }

    private struct Source: Equatable { let seed: Int; let artwork: Data?; let url: String? }

    /// Moves the wash to the current artwork's colours.
    private func follow() async {
        let first = shownSeed == nil
        let changedTrack = shownSeed != seed
        let source = Source(seed: seed, artwork: artwork, url: artworkURL)
        let previous = lastSource
        shownSeed = seed
        lastSource = source
        // A blend that is taking over keeps the outgoing colours to mix from;
        // they were sampled while that track played, so the cache has them.
        if changedTrack, blend.progress != nil {
            outgoingMesh = previous.flatMap {
                ArtworkPalette.knownMesh(data: $0.artwork, url: $0.url, seed: $0.seed)
            }
        }
        if !first, changedTrack, !reduceAnimation, !legacyMesh {
            withAnimation(.timingCurve(0.4, 0.0, 0.2, 1.0, duration: 8)) { phase += .pi * 0.45 }
        }
        // Whatever is on screen stays until the new cover has been sampled:
        // made-up colours are for tracks that have no cover at all.
        let mesh = await ArtworkPalette.mesh(data: artwork, url: artworkURL, seed: seed)
            ?? ArtworkPalette.meshBlobs(from: nil, seed: seed)
        guard !Task.isCancelled else { return }
        targetMesh = mesh
        // While a blend is running its driver owns the colours; a blend with
        // no outgoing colours to mix from falls back to the ordinary move.
        if blend.progress == nil || outgoingMesh == nil {
            apply(mesh, animated: !first && !legacyMesh)
        }
    }

    /// Walks the wash from the outgoing cover's colours to the incoming's in
    /// step with the audio blend.
    private func applyBlendColors() {
        guard let progress = blend.progress,
              let outgoing = outgoingMesh,
              let incoming = targetMesh
        else {
            // The blend ended; settle whatever remainder is left on the
            // colours the session is actually playing.
            if blend.progress == nil, outgoingMesh != nil {
                outgoingMesh = nil
                if let targetMesh { apply(targetMesh, animated: true, duration: 0.45) }
            }
            return
        }
        let t = ArtworkBlendMachine.eased(progress)
        let run = {
            base = outgoing.base.mixing(incoming.base, t)
            blob0 = outgoing.blobs[0].mixing(incoming.blobs[0], t)
            blob1 = outgoing.blobs[1].mixing(incoming.blobs[1], t)
            blob2 = outgoing.blobs[2].mixing(incoming.blobs[2], t)
            blob3 = outgoing.blobs[3].mixing(incoming.blobs[3], t)
        }
        if reduceAnimation {
            run()
        } else {
            withAnimation(.linear(duration: 0.3), run)
        }
    }

    private var legacyMesh: Bool {
        PlatformSettings.shared.getBoolean(key: "legacy_mesh_gradient", default: false)
    }

    private var animatedMesh: some View {
        let blobs = [blob0, blob1, blob2, blob3]
        // Render the low-frequency color wash into a small 240×240 rasterized
        // layer and let the GPU upscale it smoothly across the screen. Cuts
        // Retina blur fill-rate and WindowServer CPU by >100× during track
        // changes and Automix blends with identical visual softness.
        return GeometryReader { geo in
            let side: CGFloat = 240
            let sx = max(1, (geo.size.width * 1.3) / side)
            let sy = max(1, (geo.size.height * 1.3) / side)
            Canvas { context, size in
                let anchors: [(CGFloat, CGFloat)] = [
                    (0.20, 0.25), (0.80, 0.20), (0.75, 0.80), (0.25, 0.75),
                ]
                let speeds: [Double] = [1, -0.7, 0.85, -1.15]
                let radius = max(size.width, size.height) * 0.62
                for i in 0..<4 {
                    let color = blobs[i]
                    let x = (anchors[i].0 + 0.16 * cos(phase * speeds[i] + Double(i) * 1.7)) * size.width
                    let y = (anchors[i].1 + 0.16 * sin(phase * speeds[i] * 0.9 + Double(i) * 2.3)) * size.height
                    let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                    context.fill(
                        Path(ellipseIn: rect),
                        with: .radialGradient(
                            Gradient(colors: [color.opacity(0.85), color.opacity(0)]),
                            center: CGPoint(x: x, y: y),
                            startRadius: 0,
                            endRadius: radius
                        )
                    )
                }
                context.fill(
                    Path(CGRect(origin: .zero, size: size)),
                    with: .linearGradient(
                        Gradient(colors: [Color.black.opacity(0.10), Color.black.opacity(0.38)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )
            }
            .frame(width: side, height: side)
            .background(base)
            .blur(radius: reduceBlur ? 0 : 12)
            .drawingGroup(opaque: true)
            .scaleEffect(x: sx, y: sy)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func apply(_ mesh: ArtworkPalette.MeshBlobs, animated: Bool, duration: Double = 1.4) {
        let run = {
            base = mesh.base
            blob0 = mesh.blobs[0]
            blob1 = mesh.blobs[1]
            blob2 = mesh.blobs[2]
            blob3 = mesh.blobs[3]
        }
        if animated && !reduceAnimation {
            withAnimation(.easeInOut(duration: duration), run)
        } else {
            run()
        }
    }
}
