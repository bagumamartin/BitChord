import SwiftUI
#if os(macOS)
import AppKit
#endif

/// A pull-down that exists only while the pointer is on it.
///
/// The Mac builds a `Menu`'s whole list, icons and spoken labels included, for
/// every one on screen and again each time anything it reads changes. A new
/// song changed all of them, several times over, for menus nobody had opened.
/// Until it is reached this is only its picture.
struct LazyMenu<Items: View, Face: View>: View {
    @ViewBuilder let items: () -> Items
    @ViewBuilder let label: () -> Face

    #if os(macOS)
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @Environment(\.isEnabled) private var isEnabled
    @State private var reached = false
    @State private var hovering = false
    /// Pressed by something other than the pointer (Voice Control).
    @State private var pressed = false

    /// Opened without a pointer, there is no hover to go by.
    private var ready: Bool { reached || voiceOver || switchControl || NSApp.isFullKeyboardAccessEnabled }

    var body: some View {
        label()
            .opacity(isEnabled ? 1 : 0.4)
            .accessibilityHidden(ready)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                pressed = true
                reached = true
            }
            .overlay {
                if ready {
                    Menu(content: items) {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(.rect)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .background {
                        if pressed { MenuOpener { pressed = false } }
                    }
                }
            }
            .onHover { inside in
                _ = MenuTracking.shared
                hovering = inside
                if inside { reached = true }
            }
            .task(id: [hovering, reached]) {
                // Never while a menu is open: its items would go from under the pointer.
                guard reached, !hovering else { return }
                repeat {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                } while MenuTracking.shared.isOpen
                reached = false
            }
    }
    #else
    var body: some View { Menu(content: items, label: label) }
    #endif
}

#if os(macOS)
/// Opens the menu it lies behind, once that is on screen.
private struct MenuOpener: NSViewRepresentable {
    let done: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            let frame = view.convert(view.bounds, to: nil)
            done()
            Self.button(in: view.window?.contentView, at: CGPoint(x: frame.midX, y: frame.midY))?.performClick(nil)
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    /// SwiftUI's containers don't always enclose what they hold, so only the
    /// button itself is asked where it is.
    private static func button(in view: NSView?, at point: CGPoint) -> NSPopUpButton? {
        guard let view, !view.isHidden else { return nil }
        for child in view.subviews.reversed() {
            if let found = button(in: child, at: point) { return found }
        }
        guard let button = view as? NSPopUpButton, button.convert(button.bounds, to: nil).contains(point) else { return nil }
        return button
    }
}

/// Whether any menu of the app is open.
@MainActor
final class MenuTracking {
    static let shared = MenuTracking()
    private(set) var isOpen = false

    private init() {
        for (name, open) in [(NSMenu.didBeginTrackingNotification, true), (NSMenu.didEndTrackingNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { MenuTracking.shared.isOpen = open }
            }
        }
    }
}
#endif
