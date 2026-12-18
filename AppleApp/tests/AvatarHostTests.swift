import Foundation

/// Standalone executable checks for the avatar chrome policy, so the
/// repository's Swift project does not need a separate XCTest target just to
/// exercise the pure decision. Run with:
///
///   swiftc -parse-as-library \
///     AppleApp/Sources/UI/AvatarHost.swift \
///     AppleApp/tests/AvatarHostTests.swift -o /tmp/avatar-tests
///   /tmp/avatar-tests
///
/// or simply `bash scripts/check-avatar-toolbar.sh`.
@main
enum AvatarHostTests {
    static func main() throws {
        try testFloatingAvatarDrawsOwnPaneOnLiquidGlass()
        try testFloatingAvatarDrawsOwnPaneBeforeLiquidGlass()
        try testMacToolbarAvatarDrawsNoSecondPaneOnLiquidGlass()
        try testMacToolbarAvatarKeepsOwnPaneBeforeLiquidGlass()
        print("avatar host tests passed")
    }

    /// Every existing call site (sheets, rows, the iOS top bar) keeps its own
    /// glass on Liquid Glass systems — normal UI preserved.
    private static func testFloatingAvatarDrawsOwnPaneOnLiquidGlass() throws {
        try expect(AvatarHost.floating.drawsOwnPane(liquidGlassOS: true), "a floating avatar must keep its own pane on Liquid Glass systems")
    }

    /// ... and on the material era before it.
    private static func testFloatingAvatarDrawsOwnPaneBeforeLiquidGlass() throws {
        try expect(AvatarHost.floating.drawsOwnPane(liquidGlassOS: false), "a floating avatar must keep its own pane before Liquid Glass")
    }

    /// The #21 fix: in the Mac titlebar on Liquid Glass systems the toolbar
    /// already draws a pane around every item; the avatar must not stack a
    /// second glass lens inside it — that double lens is what rendered the
    /// loaded account photo oversized and square with glass escaping the
    /// toolbar.
    private static func testMacToolbarAvatarDrawsNoSecondPaneOnLiquidGlass() throws {
        try expect(!AvatarHost.macToolbar.drawsOwnPane(liquidGlassOS: true), "a Mac toolbar avatar must not draw a second pane on Liquid Glass systems")
    }

    /// Before Liquid Glass the toolbar draws nothing, so the avatar keeps
    /// drawing its own material, exactly as it always has.
    private static func testMacToolbarAvatarKeepsOwnPaneBeforeLiquidGlass() throws {
        try expect(AvatarHost.macToolbar.drawsOwnPane(liquidGlassOS: false), "a Mac toolbar avatar must keep its own pane before Liquid Glass")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw AvatarCheckFailure.failed(message) }
    }
}

private enum AvatarCheckFailure: Error {
    case failed(String)
}
