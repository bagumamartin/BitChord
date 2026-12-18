import CoreGraphics
import Foundation

/// Where the keyboard-up iPhone playback pill goes relative to the native
/// search field the listener is typing in.
///
/// While the keyboard is up the pill floats at the bottom of the tab view.
/// Where the system anchors the `.searchable` field differs between devices
/// and configurations — top on some, bottom on others — so the placement is
/// computed from the *measured* frames rather than assumed: a top-anchored
/// field never moves the pill (floating above the keyboard is desirable
/// there), a bottom-anchored field gets the pill stacked above it when there
/// is room, and only a collision with no room above stands the pill down,
/// only while the collision lasts.
///
/// All frames arrive in one coordinate space — the space the pill overlay
/// lays out in, which the mount's probe shares.
enum KeyboardPillPlacement: Equatable, Sendable {
    /// Keep the pill at its resting spot at the bottom.
    case rest
    /// Lift the pill by this many points so it stacks above the field.
    case stacked(lift: CGFloat)
    /// Hide the pill while the collision lasts.
    case suppressed

    /// - Parameters:
    ///   - pillFrame: the pill's resting frame.
    ///   - searchFieldFrame: the focused native search field's frame, nil
    ///     when no search field holds the keyboard.
    ///   - areaFrame: the area both frames are measured in.
    ///   - spacing: the gap kept between a stacked pill and the field.
    ///   - topMargin: the clearance a stacked pill must keep from the area's top.
    static func resolve(
        pillFrame: CGRect,
        searchFieldFrame: CGRect?,
        areaFrame: CGRect,
        spacing: CGFloat = 6,
        topMargin: CGFloat = 8
    ) -> KeyboardPillPlacement {
        guard let searchFieldFrame,
              !pillFrame.isEmpty,
              !searchFieldFrame.isEmpty,
              pillFrame.intersects(searchFieldFrame)
        else {
            return .rest
        }

        // Stack the pill so its bottom edge sits `spacing` above the field's
        // top edge.
        let lift = pillFrame.maxY - searchFieldFrame.minY + spacing
        guard pillFrame.minY - lift >= areaFrame.minY + topMargin else {
            return .suppressed
        }
        return .stacked(lift: lift)
    }
}
