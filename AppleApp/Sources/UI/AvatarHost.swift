import Foundation

/// Where an avatar is mounted, which decides who draws the glass behind it.
///
/// An avatar floating in a sheet, a row or a top bar draws its own pane, as it
/// always has. An avatar mounted in the Mac titlebar must not stack a
/// `glassEffect` of its own inside the toolbar item: on Liquid Glass systems
/// the toolbar already draws a pane around every item, and the second lens
/// inside the first is what rendered the loaded account photo as an oversized
/// square with glass escaping the toolbar. Before Liquid Glass the toolbar
/// draws nothing, so the avatar keeps drawing its own material there, exactly
/// as it always has.
enum AvatarHost: Equatable, Sendable {
    /// Sheets, rows and floating controls — the avatar draws its own pane.
    case floating
    /// The Mac titlebar — the toolbar draws the pane on Liquid Glass systems.
    case macToolbar

    /// Whether the avatar draws a pane of its own.
    ///
    /// `liquidGlassOS` is read at the call site with `#available` and handed
    /// in so the policy stays unit-testable.
    func drawsOwnPane(liquidGlassOS: Bool) -> Bool {
        switch self {
        case .floating:
            return true
        case .macToolbar:
            return !liquidGlassOS
        }
    }
}
