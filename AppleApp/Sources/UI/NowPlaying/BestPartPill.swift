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
                    HStack(spacing: 5) {
                        Image(systemName: "flame.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Best Part")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: Capsule())
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay {
                        Capsule()
                            .stroke(.white.opacity(0.25), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Skip to the best part")
                .accessibilityHint("Jumps to the most replayed part of this song")
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9)).combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.8), value: controller.showsBestPartPill)
    }
}
