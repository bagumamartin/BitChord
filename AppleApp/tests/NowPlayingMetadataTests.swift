import Foundation

/// Standalone executable checks for the Now Playing explicit-flag publish
/// policy (#26/#27), so the repository's Swift project does not need a separate
/// XCTest target just to exercise the pure decision. The policy is extracted
/// from the production NowPlayingController.swift by
/// scripts/check-now-playing-metadata.sh, which also greps the wiring
/// contracts (every track publish passes the flag, update() consults the
/// policy). Run with:
///
///   bash scripts/check-now-playing-metadata.sh
@main
enum NowPlayingMetadataTests {
    static func main() throws {
        try testTrackChangeWithNoClaimClearsStoredFlag()
        try testTrackChangeReplacesStoredFlag()
        try testTrackChangeSetsFlagFromNoClaim()
        try testFreshTrackWithNoClaimStaysClear()
        try testSameTrackUpdateWithoutFlagKeepsStoredValue()
        try testSameTrackUpdateReplacesStoredValue()
        try testSameTrackNoClaimKeepsNoClaim()
        print("now playing metadata tests passed")
    }

    /// The #26 follow-up: a track whose catalogue row makes no claim must not
    /// inherit the previous track's explicit badge on the lock screen.
    private static func testTrackChangeWithNoClaimClearsStoredFlag() throws {
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: true, incoming: nil, trackChanged: true) == nil,
            "a track change with no claim must clear the previous track's explicit flag"
        )
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: false, incoming: nil, trackChanged: true) == nil,
            "a track change with no claim must clear a stored clean flag too"
        )
    }

    /// A new track's stated edition always wins over the stored one.
    private static func testTrackChangeReplacesStoredFlag() throws {
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: true, incoming: false, trackChanged: true) == false,
            "a clean track must replace a stored explicit flag"
        )
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: false, incoming: true, trackChanged: true) == true,
            "an explicit track must replace a stored clean flag"
        )
    }

    private static func testTrackChangeSetsFlagFromNoClaim() throws {
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: nil, incoming: true, trackChanged: true) == true,
            "a track change must publish a newly stated explicit flag"
        )
    }

    private static func testFreshTrackWithNoClaimStaysClear() throws {
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: nil, incoming: nil, trackChanged: true) == nil,
            "a fresh track with no claim must publish no flag"
        )
    }

    /// Re-publishes that omit the flag (position/rate refreshes, the auxiliary
    /// re-publish after a canvas lookup) must not wipe a flag set earlier for
    /// the same track.
    private static func testSameTrackUpdateWithoutFlagKeepsStoredValue() throws {
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: true, incoming: nil, trackChanged: false) == true,
            "a same-track update without the flag must keep the stored explicit value"
        )
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: false, incoming: nil, trackChanged: false) == false,
            "a same-track update without the flag must keep the stored clean value"
        )
    }

    /// When the caller does pass a value for the same track, it wins.
    private static func testSameTrackUpdateReplacesStoredValue() throws {
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: true, incoming: false, trackChanged: false) == false,
            "a same-track update with a clean claim must replace the stored flag"
        )
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: nil, incoming: true, trackChanged: false) == true,
            "a same-track update with an explicit claim must replace no claim"
        )
    }

    private static func testSameTrackNoClaimKeepsNoClaim() throws {
        try expect(
            NowPlayingExplicitPolicy.resolved(stored: nil, incoming: nil, trackChanged: false) == nil,
            "a same-track update with no claim must keep no claim"
        )
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw MetadataCheckFailure.failed(message) }
    }
}

private enum MetadataCheckFailure: Error {
    case failed(String)
}
