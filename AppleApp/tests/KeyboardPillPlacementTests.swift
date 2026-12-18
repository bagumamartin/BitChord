import Foundation

/// Standalone executable checks for the keyboard-up pill placement, so the
/// repository's Swift project does not need a separate XCTest target just to
/// exercise the pure frame math. Run with:
///
///   swiftc -parse-as-library \
///     AppleApp/Sources/UI/KeyboardPillPlacement.swift \
///     AppleApp/tests/KeyboardPillPlacementTests.swift -o /tmp/pill-tests
///   /tmp/pill-tests
///
/// or simply `bash scripts/check-keyboard-pill.sh`.
@main
enum KeyboardPillPlacementTests {
    static func main() throws {
        try testTopAnchoredFieldLeavesPillAtRest()
        try testNoFocusedFieldLeavesPillAtRest()
        try testFieldBelowPillDoesNotCollide()
        try testHorizontallyDisjointFieldDoesNotCollide()
        try testEmptyFramesLeavePillAtRest()
        try testBottomFieldStacksPillAboveIt()
        try testStackedPillClearsTheField()
        try testCollisionWithoutRoomSuppressesPill()
        try testSuppressionLiftsWhenCollisionClears()
        print("keyboard pill placement tests passed")
    }

    /// The reporter's iPhone 15 case: the field sits at the top, the pill
    /// floats above the keyboard undisturbed.
    private static func testTopAnchoredFieldLeavesPillAtRest() throws {
        let area = CGRect(x: 0, y: 0, width: 390, height: 844)
        let pill = CGRect(x: 10, y: 780, width: 370, height: 56)
        let topField = CGRect(x: 16, y: 100, width: 358, height: 36)
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: pill, searchFieldFrame: topField, areaFrame: area) == .rest,
            "a top-anchored field must leave the pill at rest"
        )
    }

    /// No search field holds the keyboard (another field, or none): the pill
    /// behaves exactly as it always has.
    private static func testNoFocusedFieldLeavesPillAtRest() throws {
        let area = CGRect(x: 0, y: 0, width: 390, height: 844)
        let pill = CGRect(x: 10, y: 780, width: 370, height: 56)
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: pill, searchFieldFrame: nil, areaFrame: area) == .rest,
            "no focused search field must leave the pill at rest"
        )
    }

    /// A field lower on screen than the pill never collides with it.
    private static func testFieldBelowPillDoesNotCollide() throws {
        let area = CGRect(x: 0, y: 0, width: 390, height: 844)
        let pill = CGRect(x: 10, y: 100, width: 370, height: 56)
        let lowerField = CGRect(x: 16, y: 700, width: 358, height: 36)
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: pill, searchFieldFrame: lowerField, areaFrame: area) == .rest,
            "a field below the pill must not move it"
        )
    }

    /// Vertical overlap alone is not a collision: the frames must overlap on
    /// both axes.
    private static func testHorizontallyDisjointFieldDoesNotCollide() throws {
        let area = CGRect(x: 0, y: 0, width: 390, height: 844)
        let pill = CGRect(x: 10, y: 780, width: 200, height: 56)
        let sideField = CGRect(x: 300, y: 790, width: 80, height: 36)
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: pill, searchFieldFrame: sideField, areaFrame: area) == .rest,
            "a horizontally disjoint field must not move the pill"
        )
    }

    /// Before the first measurement the frames are empty; the pill must not
    /// be suppressed by a phantom collision.
    private static func testEmptyFramesLeavePillAtRest() throws {
        let area = CGRect(x: 0, y: 0, width: 390, height: 844)
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: .zero, searchFieldFrame: CGRect(x: 16, y: 780, width: 358, height: 36), areaFrame: area) == .rest,
            "an empty pill frame must read as no collision"
        )
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: CGRect(x: 10, y: 780, width: 370, height: 56), searchFieldFrame: .zero, areaFrame: area) == .rest,
            "an empty field frame must read as no collision"
        )
    }

    /// The reporter's iPhone 13 case: the field is anchored at the bottom and
    /// the pill's resting spot covers it, so the pill stacks above the field.
    private static func testBottomFieldStacksPillAboveIt() throws {
        // The area ends above the keyboard; the bottom field sits just above
        // the keyboard too, inside the pill's resting strip.
        let area = CGRect(x: 0, y: 0, width: 390, height: 553)
        let pill = CGRect(x: 10, y: 489, width: 370, height: 56) // maxY 545
        let bottomField = CGRect(x: 16, y: 497, width: 358, height: 36)
        guard case .stacked(let lift) = KeyboardPillPlacement.resolve(
            pillFrame: pill, searchFieldFrame: bottomField, areaFrame: area
        ) else {
            throw PillCheckFailure.failed("a colliding bottom field must stack the pill")
        }
        // The lift puts the pill's bottom edge `spacing` (6) above the field's top.
        try expect(lift == 545 - 497 + 6, "the lift must clear the field by the spacing")
        let stacked = pill.offsetBy(dx: 0, dy: -lift)
        try expect(stacked.maxY <= bottomField.minY - 6 + 0.001, "the stacked pill must sit above the field")
    }

    /// After applying the lift the pill no longer collides: resolving again
    /// from the stacked frame returns to rest, so the placement is stable
    /// rather than oscillating.
    private static func testStackedPillClearsTheField() throws {
        let area = CGRect(x: 0, y: 0, width: 390, height: 553)
        let pill = CGRect(x: 10, y: 489, width: 370, height: 56)
        let bottomField = CGRect(x: 16, y: 497, width: 358, height: 36)
        guard case .stacked(let lift) = KeyboardPillPlacement.resolve(
            pillFrame: pill, searchFieldFrame: bottomField, areaFrame: area
        ) else {
            throw PillCheckFailure.failed("expected a stacked placement")
        }
        let stacked = pill.offsetBy(dx: 0, dy: -lift)
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: stacked, searchFieldFrame: bottomField, areaFrame: area) == .rest,
            "the stacked pill must no longer collide with the field"
        )
    }

    /// A short area (landscape, large keyboard, tall field): there is no room
    /// above the field, so the pill stands down rather than covering it.
    private static func testCollisionWithoutRoomSuppressesPill() throws {
        let area = CGRect(x: 0, y: 0, width: 844, height: 120)
        let pill = CGRect(x: 10, y: 56, width: 824, height: 56) // maxY 112
        let bottomField = CGRect(x: 16, y: 60, width: 812, height: 36)
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: pill, searchFieldFrame: bottomField, areaFrame: area) == .suppressed,
            "a collision with no room above must suppress the pill"
        )
    }

    /// Suppression lasts only while the collision does: once the field moves
    /// away, the pill returns.
    private static func testSuppressionLiftsWhenCollisionClears() throws {
        let area = CGRect(x: 0, y: 0, width: 844, height: 120)
        let pill = CGRect(x: 10, y: 56, width: 824, height: 56)
        let collidingField = CGRect(x: 16, y: 60, width: 812, height: 36)
        let clearedField = CGRect(x: 16, y: 200, width: 812, height: 36)
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: pill, searchFieldFrame: collidingField, areaFrame: area) == .suppressed,
            "precondition: the close field suppresses"
        )
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: pill, searchFieldFrame: clearedField, areaFrame: area) == .rest,
            "the pill must return once the field no longer collides"
        )
        try expect(
            KeyboardPillPlacement.resolve(pillFrame: pill, searchFieldFrame: nil, areaFrame: area) == .rest,
            "the pill must return once the field resigns"
        )
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw PillCheckFailure.failed(message) }
    }
}

private enum PillCheckFailure: Error {
    case failed(String)
}
