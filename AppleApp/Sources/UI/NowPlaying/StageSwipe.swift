import SwiftUI

/// The stage's swipe up to Up Next.
///
/// On iOS a downward pull belongs to the system, which carries the whole player
/// back into the pill. A SwiftUI drag on the same area races it: whichever
/// notices the finger first wins, so a slow pull closed the player and a fast one
/// did nothing. This recognizer refuses to begin on anything but an upward
/// drag, so a pull down has one owner at every speed.
struct StageSwipe: ViewModifier {
    @Binding var pane: PlayerPane

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            // The full-bleed cover takes no touches of its own.
            .contentShape(Rectangle())
            .gesture(UpwardPan(isEnabled: pane == .main) {
                Haptics.play(.expand)
                pane = .queue
            })
            .accessibilityHint("Swipe up for Up Next, pull down to close the player.")
        #else
        content
            .gesture(
                DragGesture(minimumDistance: 30)
                    .onEnded { value in
                        let dy = value.translation.height
                        guard abs(dy) > abs(value.translation.width) else { return }
                        if dy < -60 && pane == .main {
                            Haptics.play(.expand)
                            pane = .queue
                        } else if dy > 60 && pane != .main {
                            Haptics.play(.tap)
                            pane = .main
                        }
                    }
            )
            .accessibilityHint("Swipe up for Up Next, swipe down to return to the player.")
        #endif
    }
}

#if os(iOS)
import UIKit

private struct UpwardPan: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let action: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        pan.isEnabled = isEnabled
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        pan.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard pan.state == .ended else { return }
        let moved = pan.translation(in: pan.view)
        if moved.y < -60, abs(moved.y) > abs(moved.x) { action() }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return velocity.y < 0 && abs(velocity.y) > abs(velocity.x)
        }
    }
}
#endif
