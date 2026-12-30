import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#endif

/// The player's bare letters: F for the full player, M to mute, L for the lyrics.
@MainActor
enum PlayerKeys {
    static func fullPlayer(_ appModel: AppModel, _ controller: PlaybackController) {
        #if os(macOS)
        let window = MacFullScreenButton.playerWindow
        if appModel.nowPlayingPresented {
            window?.toggleFullScreen(nil)
        } else if controller.current != nil {
            appModel.nowPlayingPresented = true
            if window?.styleMask.contains(.fullScreen) == false { window?.toggleFullScreen(nil) }
        }
        #else
        if appModel.nowPlayingPresented { appModel.nowPlayingPresented = false }
        else if controller.current != nil { appModel.nowPlayingPresented = true }
        #endif
    }

    static func lyrics(_ appModel: AppModel, _ controller: PlaybackController) {
        #if os(iOS)
        // A player that is not up yet opens on the screen it was last left on.
        if !appModel.nowPlayingPresented {
            guard controller.current != nil else { return }
            PlatformSettings.shared.putString(key: "last_player_screen", value: "LYRICS")
            appModel.nowPlayingPresented = true
            return
        }
        #endif
        appModel.lyricsKeyPresses += 1
    }
}

#if os(iOS)
/// The Mac's bare keys, for a keyboard attached to an iPad or an iPhone.
/// Holding ⌘ lists them.
struct HardwareKeys: ViewModifier {
    let controller: PlaybackController
    let appModel: AppModel
    /// While a field is being typed in, the keys are its.
    @State private var typing = false

    func body(content: Content) -> some View {
        content
            .background { if !typing { Keys(controller: controller, appModel: appModel) } }
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { _ in typing = true }
            .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) { _ in typing = true }
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) { _ in typing = false }
            .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidEndEditingNotification)) { _ in typing = false }
    }

    private struct Keys: View {
        let controller: PlaybackController
        let appModel: AppModel

        var body: some View {
            Group {
                Button(controller.isPlaying ? "Pause" : "Play") { controller.togglePlayPause() }
                    .keyboardShortcut(.space, modifiers: [])
                Button("Next Track") { controller.next() }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Button("Previous Track") { controller.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button("Show Player") { PlayerKeys.fullPlayer(appModel, controller) }
                    .keyboardShortcut("f", modifiers: [])
                Button("Mute") { controller.toggleMute() }
                    .keyboardShortcut("m", modifiers: [])
                Button("Lyrics") { PlayerKeys.lyrics(appModel, controller) }
                    .keyboardShortcut("l", modifiers: [])
            }
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
#endif
