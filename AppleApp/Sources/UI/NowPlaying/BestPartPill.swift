import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// "Best Part" pill — a small button overlaid on the artwork that skips to
/// the part of the song people replay most.
///
/// Shown only when a best part exists for the current track, playback is
/// before it, the listener hasn't already used it this session, and the
/// feature is enabled in Settings. Hides once the playhead passes the best
/// part start. Honours Reduce Motion for the appear/disappear animation.
struct BestPartPill: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if controller.showsBestPartPill {
                Button {
                    controller.skipToBestPart()
                } label: {
                    pillLabel
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Skip to the best part")
                .accessibilityHint("Jumps to the most replayed part of this song")
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9)).combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.8), value: controller.showsBestPartPill)
    }

    /// Text only — no symbol — on a light frosted pill: the system's own glass
    /// from iOS/macOS 26 (the same styling as the rest of the player's chrome),
    /// an ultra-thin material with a hairline stroke before it.
    @ViewBuilder
    private var pillLabel: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            pillText
                .glassEffect(.regular.interactive(), in: Capsule())
                .shadow(color: .black.opacity(0.25), radius: 6, y: 1)
        } else {
            pillText
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    Capsule()
                        .stroke(.white.opacity(0.28), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.25), radius: 6, y: 1)
        }
    }

    private var pillText: some View {
        Text("Best Part")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
    }
}
