import Foundation

/// Self-check for CanvasCandidateMatcher (AppleApp/Sources/PlaybackSession/
/// CanvasCandidateMatcher.swift). The AppleApp test files are not part of a
/// runnable target, so this compiles standalone with the matcher source:
///
///   swiftc -parse-as-library \
///     AppleApp/Sources/PlaybackSession/CanvasCandidateMatcher.swift \
///     AppleApp/tests/CanvasMatching/CanvasCandidateMatcherTests.swift \
///     -o /tmp/canvas-matching-tests
///   /tmp/canvas-matching-tests
///   rm -f /tmp/canvas-matching-tests
@main
enum CanvasCandidateMatcherTests {
    static func main() throws {
        try testExactMatchAccepted()
        try testFeatCreditNormalised()
        try testRemasterNormalised()
        try testLiveVersionRejected()
        try testLiveAcceptedWhenPlayingTrackIsLive()
        try testRemixRejected()
        try testAcousticRejected()
        try testSpedUpRejected()
        try testInstrumentalRejected()
        try testDurationWithinTolerance()
        try testDurationFarOffRejected()
        try testArtistAnyOf()
        try testArtistMismatchRejected()
        try testExplicitIDMatchWins()
        try testDiacriticsFolded()
        try testCJKTitleMatches()
        try testAlbumMismatchOnlyCostsConfidence()
        try testNoMetadataAcceptedAsUnvalidatable()
        try testTitleMismatchRejected()
        try testDashStyleLiveTitleMatchesWhenPlayingLive()
        try testPlainContinuationDoesNotMatch()
        try testDeluxeSuffixMatches()
        try testCacheKeySeparatesVersions()
        print("canvas matching tests passed")
    }

    // ---- positive matches -------------------------------------------------

    private static func testExactMatchAccepted() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Midnight City", artist: "M83", album: "Hurry Up, We're Dreaming", durationSeconds: 243, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Midnight City", artist: "M83", album: "Hurry Up, We're Dreaming", durationSeconds: 244, trackId: nil)
        )
        try expect(verdict.accepted, "exact title/artist match must be accepted, got \(verdict)")
        try expect(verdict.confidence >= CanvasCandidateMatcher.acceptThreshold, "confidence must clear the threshold")
    }

    private static func testFeatCreditNormalised() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Primary", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song (feat. Guest)", artist: "Primary, Guest", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(verdict.accepted, "feat. credit in the candidate title must not reject, got \(verdict)")
    }

    private static func testRemasterNormalised() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: 200, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song (2011 Remaster)", artist: "Artist", album: nil, durationSeconds: 201, trackId: nil)
        )
        try expect(verdict.accepted, "remaster suffix must normalise away, got \(verdict)")
    }

    private static func testLiveAcceptedWhenPlayingTrackIsLive() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song (Live)", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song (Live at Wembley)", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(verdict.accepted, "live candidate must be accepted when the playing track is the live version, got \(verdict)")
    }

    private static func testDurationWithinTolerance() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: 200, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song", artist: "Artist", album: nil, durationSeconds: 202.5, trackId: nil)
        )
        try expect(verdict.accepted, "duration within tolerance must be accepted, got \(verdict)")
        try expect(verdict.reasons.contains("duration-match"), "duration within tolerance should score as a match")
    }

    private static func testArtistAnyOf() throws {
        // The playing source credits two artists; the provider only lists one.
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Alpha, Beta", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song", artist: "Beta", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(verdict.accepted, "any-of artist overlap must be accepted, got \(verdict)")
        try expect(verdict.reasons.contains("artist-any"), "partial artist overlap should be recorded")
    }

    private static func testExplicitIDMatchWins() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: 200, trackId: "spotify:track:abc123"),
            candidate: CanvasCandidateInfo(title: "Song (Remix)", artist: "Someone Else", album: nil, durationSeconds: 90, trackId: "spotify:track:abc123")
        )
        try expect(verdict.accepted, "an explicit ID match must win outright, got \(verdict)")
        try expect(verdict.confidence == 1, "ID match confidence must be 1")
        try expect(verdict.reasons.contains("id-match"), "ID match should be recorded")
    }

    private static func testDiacriticsFolded() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Beyoncé", artist: "Beyoncé", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Beyonce", artist: "Beyonce", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(verdict.accepted, "diacritics must fold away, got \(verdict)")
    }

    private static func testCJKTitleMatches() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "夜に駆ける", artist: "YOASOBI", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "夜に駆ける", artist: "YOASOBI", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(verdict.accepted, "CJK titles must survive normalisation and match, got \(verdict)")
        try expect(CanvasCandidateMatcher.normalize("夜に駆ける") == "夜に駆ける", "CJK characters must be kept by normalize")
    }

    private static func testAlbumMismatchOnlyCostsConfidence() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: "Album (Deluxe)", durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song", artist: "Artist", album: "Album", durationSeconds: nil, trackId: nil)
        )
        try expect(verdict.accepted, "album mismatch alone must not reject, got \(verdict)")
        try expect(verdict.reasons.contains("album-differs"), "album mismatch should be recorded")
    }

    private static func testNoMetadataAcceptedAsUnvalidatable() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: nil, artist: nil, album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(verdict.accepted, "a candidate with no metadata cannot be validated and must not be rejected outright")
        try expect(verdict.reasons.contains("no-candidate-metadata"), "unvalidatable candidates should be recorded")
    }

    // ---- rejections --------------------------------------------------------

    private static func testLiveVersionRejected() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song (Live at Wembley)", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(!verdict.accepted, "a live candidate must be rejected for a studio track, got \(verdict)")
        try expect(verdict.reasons.contains { $0.hasPrefix("version-mismatch") }, "rejection must cite the version mismatch")
    }

    private static func testRemixRejected() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song (Remix)", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(!verdict.accepted, "a remix candidate must be rejected for the original, got \(verdict)")
    }

    private static func testAcousticRejected() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song (Acoustic)", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(!verdict.accepted, "an acoustic candidate must be rejected for the studio track, got \(verdict)")
    }

    private static func testSpedUpRejected() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song (Sped Up)", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(!verdict.accepted, "a sped-up candidate must be rejected for the original, got \(verdict)")
    }

    private static func testInstrumentalRejected() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song (Instrumental)", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(!verdict.accepted, "an instrumental candidate must be rejected for the vocal track, got \(verdict)")
    }

    private static func testDurationFarOffRejected() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: 200, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song", artist: "Artist", album: nil, durationSeconds: 110, trackId: nil)
        )
        try expect(!verdict.accepted, "a candidate far outside the duration tolerance must be rejected, got \(verdict)")
        try expect(verdict.reasons.contains("duration-mismatch"), "rejection must cite the duration mismatch")
    }

    private static func testArtistMismatchRejected() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Alpha", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song", artist: "Beta", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(!verdict.accepted, "a candidate by a different artist must be rejected, got \(verdict)")
        try expect(verdict.reasons.contains("artist-mismatch"), "rejection must cite the artist mismatch")
    }

    private static func testTitleMismatchRejected() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song One", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song Two", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(!verdict.accepted, "a different title must be rejected, got \(verdict)")
        try expect(verdict.reasons.contains("title-mismatch"), "rejection must cite the title mismatch")
    }

    private static func testDashStyleLiveTitleMatchesWhenPlayingLive() throws {
        // No parentheses: the candidate extends the title with a version tag.
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song (Live)", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song - Live at Wembley", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(verdict.accepted, "a dash-style live title must match when the playing track is live, got \(verdict)")
    }

    private static func testPlainContinuationDoesNotMatch() throws {
        // "I Live More" extends "I Live" with an ordinary word, not a version
        // tag, so the two titles must not collide.
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "I Live", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "I Live More", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(!verdict.accepted, "a plain title continuation must not match, got \(verdict)")
        try expect(verdict.reasons.contains("title-mismatch"), "rejection must cite the title mismatch")
    }

    private static func testDeluxeSuffixMatches() throws {
        let verdict = CanvasCandidateMatcher.evaluate(
            query: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil),
            candidate: CanvasCandidateInfo(title: "Song (Deluxe)", artist: "Artist", album: nil, durationSeconds: nil, trackId: nil)
        )
        try expect(verdict.accepted, "a deluxe edition suffix must not reject, got \(verdict)")
    }

    // ---- cache key ---------------------------------------------------------
    private static func testCacheKeySeparatesVersions() throws {
        let studio = CanvasCandidateMatcher.cacheKey(for: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: 200, trackId: nil))
        let live = CanvasCandidateMatcher.cacheKey(for: CanvasTrackQuery(title: "Song (Live)", artist: "Artist", album: nil, durationSeconds: 200, trackId: nil))
        try expect(studio != live, "studio and live lookups must not share a cache key")
        let sameAgain = CanvasCandidateMatcher.cacheKey(for: CanvasTrackQuery(title: "Song", artist: "Artist", album: nil, durationSeconds: 201, trackId: nil))
        try expect(studio == sameAgain, "a 1s duration difference must stay in the same duration bucket")
    }

    // ---- helpers -----------------------------------------------------------

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw CheckFailure.failed(message) }
    }
}

private struct CheckFailure: Error {
    let message: String
    static func failed(_ message: String) -> CheckFailure { CheckFailure(message: message) }
}
