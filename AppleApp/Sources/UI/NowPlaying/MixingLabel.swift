import SwiftUI
import BitChordShared

/// "Mixing", in the quality badge's place while an Automix blend runs,
/// breathing on the same beat as the bar above it. Upstream `MixingLabel` in
/// `PlayerControls.kt`.
///
/// Its opacity is read inside a `TimelineView`, so the pulse redraws the
/// label every frame without recomposing it — and the timeline is paused
/// whenever the pulse's clock is stopped, so nothing ticks when idle. Plain
/// text in the badge's own type, no icon and no glow: over artwork, a white
/// haze reads as grey fog rather than light.
struct MixingLabel: View {
    let pulse: MixPulse
    /// Opens the mix view.
    var onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !pulse.clockRunning)) { timeline in
            Text("Mixing")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .opacity(labelAlpha(at: timeline.date))
                // Plain text that takes taps: no padding, so it lays out
                // exactly as the label always did and nothing around it moves
                // when it appears.
                .contentShape(.rect)
                .onTapGesture { onTap() }
                .accessibilityLabel("Mixing")
                .accessibilityHint("Shows the Automix mix view")
                .accessibilityAddTraits(.isButton)
        }
    }

    /// `cover` times the pulse at restShare 0.5 — the label dips only to half
    /// between beats: text fading further stops reading as a word.
    private func labelAlpha(at date: Date) -> Double {
        pulse.advance(to: date, reduceMotion: reduceMotion)
        return pulse.cover * pulse.alpha(1, restShare: 0.5)
    }
}
