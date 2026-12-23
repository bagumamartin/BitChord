import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Watches the playback controller and turns its Automix signals into the
/// artwork blend's progress.
///
/// The engine exposes no live blend-progress value to Swift, so the model
/// derives it (see `ArtworkBlendMachine`): the plan is captured while it is
/// armed — `pendingAutomixPlan` is consumed by the handoff that starts the
/// fade — and the progress then reads off the session playhead, which follows
/// the incoming track from the handoff on. Reading the controller directly in
/// `progress` means the render that sees the handoff also sees the blend;
/// there is no one-frame lag in which the ordinary timed dissolve could start.
@MainActor
@Observable
final class ArtworkBlendModel {
    weak var controller: PlaybackController?
    private(set) var machine = ArtworkBlendMachine()

    /// Blend progress 0...1, or nil when the artwork should keep its ordinary
    /// timed dissolve. Reads the controller directly so the render that sees
    /// the handoff also sees the blend; there is no one-frame lag in which the
    /// ordinary timed dissolve could start. The guards come first so an idle
    /// player never reads the playhead — no blend, no per-tick renders.
    var progress: Double? {
        guard let controller,
              controller.smartMixInProgress,
              machine.hasAnchors
        else { return nil }
        return machine.progress(position: controller.position, mixing: true)
    }

    /// Captures the armed plan if one is in flight, so a view that appears
    /// between the plan's delivery and the handoff still blends.
    func attach(_ controller: PlaybackController?) {
        self.controller = controller
        // Mid-blend, any armed plan belongs to the next pair.
        guard let controller, !controller.smartMixInProgress,
              let plan = controller.pendingAutomixPlan else { return }
        capture(plan, controller: controller)
    }

    func planChanged(_ plan: TransitionPlanRec?, controller: PlaybackController?) {
        // The plan for the pair after this one can be armed while this blend
        // is still sounding. Taking it now would move the anchors under the
        // picture; `mixingChanged` picks it up once the blend is over.
        guard let plan, let controller, !controller.smartMixInProgress else { return }
        capture(plan, controller: controller)
    }

    func mixingChanged(_ mixing: Bool, controller: PlaybackController?) {
        guard !mixing, let controller else { return }
        // This blend's anchors end with it: a later mix that arrives with no
        // plan of its own must not be drawn from them.
        machine.reset()
        if let plan = controller.pendingAutomixPlan { capture(plan, controller: controller) }
    }

    func positionSampled(_ position: Double?, controller: PlaybackController?) {
        guard let position, let controller else { return }
        // Outside a blend there is no history to keep and no seek to detect;
        // do not touch the machine, so an idle player costs nothing per tick.
        guard !machine.cancelled,
              controller.smartMixInProgress || machine.hasHistory
        else { return }
        if machine.sample(
            position: position,
            at: Date(),
            mixing: controller.smartMixInProgress
        ) {
            // A seek bailed the engine's blend; settle on the playing cover.
            machine.cancel()
        }
    }

    private func capture(_ plan: TransitionPlanRec, controller: PlaybackController) {
        // Mirror the mixer: an explicit fade length wins, otherwise the
        // engine's crossfade window is the fade.
        let fade = plan.fadeSeconds > 0
            ? plan.fadeSeconds
            : Double(PlatformSettings.shared.getInt(key: "crossfade_seconds", default: 0))
        machine.planArrived(
            fadeSeconds: fade,
            cueSeconds: plan.cueSeconds,
            rate: plan.playbackRate * controller.playbackRate
        )
    }
}

/// Feeds an `ArtworkBlendModel` from the controller's observable state. The
/// samples arrive at the controller's own tick rate (a quarter second), which
/// is the modest rate the artwork observes; the renderer interpolates between
/// them. While the view is off screen nothing fires.
struct ArtworkBlendWiring: ViewModifier {
    let controller: PlaybackController?
    let model: ArtworkBlendModel

    func body(content: Content) -> some View {
        content
            .task { model.attach(controller) }
            .onChange(of: controller?.pendingAutomixPlan) { _, plan in
                model.planChanged(plan, controller: controller)
            }
            .onChange(of: controller?.smartMixInProgress ?? false) { _, mixing in
                model.mixingChanged(mixing, controller: controller)
            }
            // Watched only during a blend: nothing else wants the playhead here.
            .onChange(of: controller?.smartMixInProgress == true ? controller?.position : nil) { _, position in
                model.positionSampled(position, controller: controller)
            }
    }
}

extension View {
    func artworkBlendWiring(controller: PlaybackController?, model: ArtworkBlendModel) -> some View {
        modifier(ArtworkBlendWiring(controller: controller, model: model))
    }
}

extension Color {
    /// The two covers' colours meet in the middle of a blend.
    func mixing(_ other: Color, _ t: Double) -> Color {
        let fraction = CGFloat(min(1, max(0, t)))
        #if os(iOS)
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard UIColor(self).getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              UIColor(other).getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        else { return t < 0.5 ? self : other }
        #else
        let c1 = NSColor(self).usingColorSpace(.deviceRGB) ?? NSColor(self)
        let c2 = NSColor(other).usingColorSpace(.deviceRGB) ?? NSColor(other)
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        c1.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        c2.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        #endif
        return Color(
            red: Double(r1 + (r2 - r1) * fraction),
            green: Double(g1 + (g2 - g1) * fraction),
            blue: Double(b1 + (b2 - b1) * fraction),
            opacity: Double(a1 + (a2 - a1) * fraction)
        )
    }
}
