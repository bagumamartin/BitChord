import SwiftUI

/// On the Mac, a drag down over an open pane goes back to the player. The main
/// pane scrolls its page instead, on every platform.
struct StageSwipe: ViewModifier {
    @Binding var pane: PlayerPane

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            // The full-bleed cover takes no touches of its own.
            .contentShape(Rectangle())
            .accessibilityHint("Scroll for more about this song, pull down to close the player.")
        #else
        content
            .gesture(
                DragGesture(minimumDistance: 30)
                    .onEnded { value in
                        let dy = value.translation.height
                        guard dy > 60, dy > abs(value.translation.width), pane != .main else { return }
                        Haptics.play(.tap)
                        pane = .main
                    }
            )
        #endif
    }
}
