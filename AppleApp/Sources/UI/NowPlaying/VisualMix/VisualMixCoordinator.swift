import Foundation
import SwiftUI
import BitChordShared
import MediaAccessibility
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Decides whether an Automix blend is drawn as a visual mix, and holds what
/// the stage needs while it is.
///
/// Both covers and the renderer are made ready while the plan is armed, so the
/// stage can take the frame in the same render that starts the blend. When
/// anything is missing the ordinary dissolve, which always runs underneath,
/// simply stays visible.
@MainActor
@Observable
final class VisualMixCoordinator {
    /// Everything one blend is drawn from.
    struct Mix: Identifiable {
        let id: String
        let outgoing: VisualMixSource
        let incoming: VisualMixSource
        let renderer: VisualMixRenderer
        let style: VisualMixStyle
        let seed: UInt32
        let timing: VisualMixTiming
        /// Where covers and videos sit on this stage: side margins in points
        /// and corner radius.
        var cover = Place()
        var video = Place()
    }

    struct Place {
        var inset: CGFloat = 0, radius: CGFloat = 0
        /// Drawn over the whole stage, cropped, rather than inside it.
        var fills = false
    }

    private(set) var mix: Mix?

    /// One stage at a time across the app. Weak: a view that goes away without
    /// a word must not keep every later blend from being drawn.
    private static weak var running: VisualMixCoordinator?

    /// Shared, so the same style never runs twice in a row whichever view of
    /// the player drew the last one.
    private static var director = VisualMixDirector()

    @ObservationIgnored private var covers: [String: StillCoverSource] = [:]
    @ObservationIgnored private var preparing: Task<Void, Never>?

    /// Gets both covers and the renderer ready for the pair about to blend.
    func prepare(outgoing: QueueEntry?, incoming: QueueEntry?, side: CGFloat) {
        guard mix == nil, let outgoing, let incoming, Self.wanted else { return }
        let ids = [outgoing.id, incoming.id]
        covers = covers.filter { ids.contains($0.key) }
        guard covers.count < 2 else { return }
        preparing?.cancel()
        // Device-appropriate cover texture ceiling: iPhone cards never need
        // Mac/iPad-sized GPU textures.
        #if os(iOS)
        let cap = UIDevice.current.userInterfaceIdiom == .phone ? 720 : 1024
        #else
        let cap = 1024
        #endif
        let pixels = min(cap, Int((side * PlatformScale.current).rounded()))
        preparing = Task { [weak self] in
            guard let renderer = await Task.detached(priority: .utility, operation: { VisualMixRenderer.shared }).value,
                  renderer.isReady else { return }
            for entry in [outgoing, incoming] {
                guard !Task.isCancelled else { return }
                guard self?.covers[entry.id] == nil, let image = await Self.picture(entry, pixels: pixels) else { continue }
                let source = await Task.detached(priority: .utility) {
                    StillCoverSource(image: image, renderer: renderer)
                }.value
                guard !Task.isCancelled else { return }
                self?.covers[entry.id] = source
            }
        }
    }

    func hasCover(_ entry: QueueEntry?) -> Bool { entry.map { covers[$0.id] != nil } ?? false }

    /// The blend has begun: takes the frame if everything is ready.
    func begin(
        plan: TransitionPlanRec?, outgoing: QueueEntry?, incoming: QueueEntry?,
        reduceMotion: Bool, dimFlashingLights: Bool,
        deck: VideoSideController.Deck? = nil, live: Bool = false,
        cover: Place = Place(), video: Place = Place()
    ) {
        guard mix == nil, !reduceMotion, Self.wanted,
              Self.running == nil || Self.running === self,
              let plan, let outgoing, let incoming,
              live || DissolvingArtwork.key(outgoing) != DissolvingArtwork.key(incoming),
              let renderer = VisualMixRenderer.shared, renderer.isReady
        else { return }
        let fade = plan.fadeSeconds > 0
            ? plan.fadeSeconds
            : Double(PlatformSettings.shared.getInt(key: "crossfade_seconds", default: 0))
        let playing = deck.flatMap { deck in
            deck.player.currentItem.map { VideoPlayerSource(item: $0, aspect: deck.aspect, share: deck.share) }
        }
        guard let from: VisualMixSource = playing ?? covers[outgoing.id],
              let to: VisualMixSource = live
                ? IncomingPicture(cover: { [weak self] in self?.covers[incoming.id] }, fade: fade)
                : covers[incoming.id]
        else { return }
        Self.director.mode = Self.mode
        guard let style = Self.director.choose(
            technique: VisualMixTechnique(plan.style),
            isLoopMix: plan.loopmixTotalBars > 0 && plan.loopmixOutLoopEnd > plan.loopmixOutLoopStart,
            fadeSeconds: fade,
            outgoingID: outgoing.id, incomingID: incoming.id,
            sameCover: false, isGapless: plan.style == .gapless,
            reduceMotion: false, dimFlashingLights: dimFlashingLights
        ) else { from.finish(); return }
        Self.running = self
        let id = outgoing.id + "→" + incoming.id
        mix = Mix(
            id: id, outgoing: from, incoming: to, renderer: renderer, style: style,
            seed: VisualMixDirector.hash(id),
            timing: VisualMixTiming(bassSwapFraction: plan.bassSwap ? plan.bassSwapFraction : nil),
            cover: cover, video: video
        )
    }

    /// The blend is over, was skipped, or the view is going.
    func end() {
        if Self.running === self { Self.running = nil }
        guard let mix else { return }
        mix.outgoing.finish()
        mix.incoming.finish()
        self.mix = nil
        covers = [:]
        Self.director.reset()
    }

    /// Leaving the screen also drops covers made for a blend that never came.
    func leave() {
        preparing?.cancel()
        end()
        covers = [:]
    }

    /// A style for a blend drawn elsewhere: the Picture in Picture window.
    static func style(for plan: TransitionPlanRec, from outgoing: String, to incoming: String) -> VisualMixStyle? {
        guard wanted, !reduceMotion else { return nil }
        director.mode = mode
        let fade = plan.fadeSeconds > 0
            ? plan.fadeSeconds
            : Double(PlatformSettings.shared.getInt(key: "crossfade_seconds", default: 0))
        return director.choose(
            technique: VisualMixTechnique(plan.style),
            isLoopMix: plan.loopmixTotalBars > 0 && plan.loopmixOutLoopEnd > plan.loopmixOutLoopStart,
            fadeSeconds: fade, outgoingID: outgoing, incomingID: incoming,
            sameCover: false, isGapless: plan.style == .gapless,
            reduceMotion: false, dimFlashingLights: dimsFlashes
        )
    }

    private static var reduceMotion: Bool {
        #if os(iOS)
        UIAccessibility.isReduceMotionEnabled
        #else
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
    }
    private static var dimsFlashes: Bool { MADimFlashingLightsEnabled() }

    // MARK: - Private

    private static var mode: VisualMixMode {
        VisualMixMode(rawValue: PlatformSettings.shared.getString(
            key: "visual_mix_mode", default: VisualMixMode.matchMix.rawValue
        )) ?? .matchMix
    }

    /// Whether a mix of moving pictures could be drawn if one began now.
    static var available: Bool {
        wanted && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
            && VisualMixRenderer.shared?.isReady == true
    }

    /// A hot or power-saving device keeps the ordinary dissolve.
    private static var wanted: Bool {
        let device = ProcessInfo.processInfo
        return mode != .crossfade && !device.isLowPowerModeEnabled && device.thermalState != .critical
    }

    static func picture(_ entry: QueueEntry, pixels: Int) async -> CGImage? {
        let image: PlatformImage?
        let sized = entry.thumbnailUrl.map { SharedArtwork.sized($0, pixels) ?? $0 }
        if let sized, let sharp = ArtworkCache.shared.get(sized) {
            image = sharp
        } else if let data = entry.artworkData {
            image = PlatformImage(data: data)
        } else if let sized {
            image = await ArtworkCache.shared.load(sized)
        } else {
            image = nil
        }
        #if os(iOS)
        return image?.cgImage
        #else
        return image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }
}

extension VisualMixTechnique {
    init(_ style: TransitionStyleRec) {
        switch style {
        case .equalPower: self = .equalPower
        case .djFilter: self = .djFilter
        case .djBlend: self = .djBlend
        case .gapless: self = .gapless
        case .echoOut: self = .echoOut
        case .loopRoll: self = .loopRoll
        case .reverbWash: self = .reverbWash
        case .dropCut: self = .dropCut
        case .texture: self = .texture
        case .brake: self = .brake
        case .backspin: self = .backspin
        case .dubEcho: self = .dubEcho
        }
    }
}
