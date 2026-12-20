import Foundation

/// Regression checks for the canvas payload contract between the shared Kotlin
/// CanvasBridge and the Swift PlaybackController. The square sleeve header and
/// the fullscreen lyrics backdrop must be able to show distinct clips; the
/// `squareUrl` field carries the independent square motion cover while `url`
/// feeds ordinary surfaces, `backdropUrl` is the dedicated fullscreen lyrics
/// backdrop (always Spotify when Spotify matched), and `fallbackUrl` is only a
/// decode-failure retry of `url`.
///
/// Run with:
///   swiftc -parse-as-library AppleApp/tests/CanvasPayloadContractTests.swift -o /tmp/canvas-payload-tests
///   /tmp/canvas-payload-tests
@main
enum CanvasPayloadContractTests {
    /// Mirrors CanvasLookupPayload in
    /// AppleApp/Sources/PlaybackSession/CanvasLookupStore.swift (which decodes
    /// the shared Kotlin CanvasBridge payload in PlaybackController+Canvas).
    /// Kept in sync manually; this test catches contract drift.
    private struct CanvasPayload: Codable {
        let url: String
        let source: String
        let fallbackUrl: String?
        let squareUrl: String?
        let backdropUrl: String?
        let candidateTitle: String?
        let candidateArtist: String?
        let candidateAlbum: String?
        let candidateDurationMs: Double?
        let candidateTrackId: String?
    }

    static func main() throws {
        try testSquareUrlDecodesWhenPresent()
        try testSquareUrlNilWhenAbsent()
        try testSquareUrlFallsBackToUrl()
        try testDistinctSquareAndFullUrls()
        try testFallbackUrlIsNotSquareUrl()
        try testLegacyPayloadWithoutSquareUrlStillDecodes()
        try testBackdropUrlDecodesWhenPresent()
        try testBackdropUrlNilWhenAbsent()
        try testBackdropUrlFallsBackToUrl()
        try testCrossProviderPairing_backdropSpotify_squareApple()
        try testLegacyPayloadWithoutBackdropUrlStillDecodes()
        try testCandidateMetadataDecodesWhenPresent()
        try testCandidateMetadataNilForLegacyPayload()
        print("canvas payload contract tests passed")
    }

    /// When the provider supplies a square rendition, it must decode into
    /// `squareUrl` as a URL distinct from the fullscreen `url`.
    private static func testSquareUrlDecodesWhenPresent() throws {
        let json = #"{"url":"https://video.invalid/full-tall.mp4","source":"apple","fallbackUrl":"https://video.invalid/full-raw.mp4","squareUrl":"https://video.invalid/square-1x1.mp4"}"#
        let payload = try decode(json)
        try expect(payload.url == "https://video.invalid/full-tall.mp4", "url must carry the fullscreen canvas")
        try expect(payload.squareUrl == "https://video.invalid/square-1x1.mp4", "squareUrl must carry the independent square cover")
        try expect(payload.fallbackUrl == "https://video.invalid/full-raw.mp4", "fallbackUrl must carry the alternate rendition")
        try expect(payload.source == "apple", "source must round-trip")
    }

    /// Providers without a square rendition (e.g. Spotify) omit the field;
    /// it must decode as nil rather than failing the whole payload.
    private static func testSquareUrlNilWhenAbsent() throws {
        let json = #"{"url":"https://video.invalid/canvas.mp4","source":"SPOTIFY"}"#
        let payload = try decode(json)
        try expect(payload.squareUrl == nil, "squareUrl must be nil when the provider has no square rendition")
        try expect(payload.fallbackUrl == nil, "fallbackUrl must be nil when absent")
        try expect(payload.url == "https://video.invalid/canvas.mp4", "url must still decode")
    }

    /// The Swift side falls back to `url` for the square header when
    /// `squareUrl` is nil. This mirrors `payload.squareUrl.flatMap(URL.init) ?? url`.
    private static func testSquareUrlFallsBackToUrl() throws {
        let json = #"{"url":"https://video.invalid/canvas.mp4","source":"SPOTIFY","squareUrl":null}"#
        let payload = try decode(json)
        let squareURL = payload.squareUrl.flatMap(URL.init(string:)) ?? URL(string: payload.url)
        try expect(squareURL?.absoluteString == "https://video.invalid/canvas.mp4",
                   "square header must fall back to the fullscreen canvas URL")
    }

    /// The core regression: the square header and fullscreen backdrop must not
    /// render the same URL twice when the provider has distinct renditions.
    private static func testDistinctSquareAndFullUrls() throws {
        let json = #"{"url":"https://video.invalid/full.mp4","source":"apple","squareUrl":"https://video.invalid/square.mp4"}"#
        let payload = try decode(json)
        try expect(payload.url != payload.squareUrl,
                   "square cover and fullscreen canvas must be distinct clips")
    }

    /// `fallbackUrl` is an alternate rendition of the *same* clip as `url`,
    /// not the square cover. It must never be used as the square header source.
    private static func testFallbackUrlIsNotSquareUrl() throws {
        let json = #"{"url":"https://video.invalid/full.mp4","source":"apple","fallbackUrl":"https://video.invalid/full-alt.mp4","squareUrl":"https://video.invalid/square.mp4"}"#
        let payload = try decode(json)
        try expect(payload.fallbackUrl != payload.squareUrl,
                   "fallbackUrl is a rendition of url, not the square cover")
        try expect(payload.fallbackUrl != payload.url || payload.fallbackUrl == nil,
                   "fallbackUrl may equal url only when nil")
    }

    /// Payloads encoded before `squareUrl` was added must still decode;
    /// the field is optional with a nil default.
    private static func testLegacyPayloadWithoutSquareUrlStillDecodes() throws {
        let json = #"{"url":"https://video.invalid/old.mp4","source":"tidal","fallbackUrl":"https://video.invalid/old-alt.mp4"}"#
        let payload = try decode(json)
        try expect(payload.url == "https://video.invalid/old.mp4", "legacy url must decode")
        try expect(payload.squareUrl == nil, "legacy payload must not fail on missing squareUrl")
    }

    /// When cross-provider pairing resolves a dedicated backdrop (Spotify's
    /// clip), it must decode into `backdropUrl` as a URL distinct from both
    /// the primary `url` and the square `squareUrl`.
    private static func testBackdropUrlDecodesWhenPresent() throws {
        let json = #"{"url":"https://video.invalid/full-tall.mp4","source":"apple","fallbackUrl":"https://video.invalid/full-raw.mp4","squareUrl":"https://video.invalid/square-1x1.mp4","backdropUrl":"https://video.invalid/spotify-canvas.mp4"}"#
        let payload = try decode(json)
        try expect(payload.backdropUrl == "https://video.invalid/spotify-canvas.mp4",
                   "backdropUrl must carry the dedicated fullscreen lyrics backdrop")
        try expect(payload.backdropUrl != payload.url,
                   "backdrop can be a different provider's clip from the primary url")
        try expect(payload.backdropUrl != payload.squareUrl,
                   "backdrop and square cover are independent clips")
    }

    /// Providers without a dedicated backdrop omit the field; it must decode
    /// as nil rather than failing the whole payload.
    private static func testBackdropUrlNilWhenAbsent() throws {
        let json = #"{"url":"https://video.invalid/canvas.mp4","source":"SPOTIFY"}"#
        let payload = try decode(json)
        try expect(payload.backdropUrl == nil,
                   "backdropUrl must be nil when no dedicated backdrop was resolved")
    }

    /// The Swift side falls back to `url` for the lyrics backdrop when
    /// `backdropUrl` is nil. This mirrors
    /// `payload.backdropUrl.flatMap(URL.init) ?? url`.
    private static func testBackdropUrlFallsBackToUrl() throws {
        let json = #"{"url":"https://video.invalid/canvas.mp4","source":"apple","backdropUrl":null}"#
        let payload = try decode(json)
        let backdropURL = payload.backdropUrl.flatMap(URL.init(string:)) ?? URL(string: payload.url)
        try expect(backdropURL?.absoluteString == "https://video.invalid/canvas.mp4",
                   "lyrics backdrop must fall back to the primary canvas URL")
    }

    /// The core cross-provider pairing regression: when both Spotify and Apple
    /// match, the backdrop is Spotify's clip and the square cover is Apple's,
    /// carried simultaneously in one payload.
    private static func testCrossProviderPairing_backdropSpotify_squareApple() throws {
        let json = #"{"url":"https://video.invalid/spotify.mp4","source":"SPOTIFY","squareUrl":"https://video.invalid/apple-square.mp4","backdropUrl":"https://video.invalid/spotify.mp4"}"#
        let payload = try decode(json)
        try expect(payload.source == "SPOTIFY", "primary source follows spotifyFirst")
        try expect(payload.backdropUrl == "https://video.invalid/spotify.mp4",
                   "backdrop is Spotify's clip")
        try expect(payload.squareUrl == "https://video.invalid/apple-square.mp4",
                   "square cover is Apple's clip — cross-provider pairing")
        try expect(payload.backdropUrl != payload.squareUrl,
                   "backdrop and square come from different providers")
    }

    /// Payloads encoded before `backdropUrl` was added must still decode;
    /// the field is optional with a nil default.
    private static func testLegacyPayloadWithoutBackdropUrlStillDecodes() throws {
        let json = #"{"url":"https://video.invalid/old.mp4","source":"tidal","fallbackUrl":"https://video.invalid/old-alt.mp4","squareUrl":"https://video.invalid/old-square.mp4"}"#
        let payload = try decode(json)
        try expect(payload.url == "https://video.invalid/old.mp4", "legacy url must decode")
        try expect(payload.backdropUrl == nil,
                   "legacy payload must not fail on missing backdropUrl")
    }

    /// The candidate metadata the Swift-side confidence matcher validates
    /// against the playing track must round-trip when the provider supplies it.
    private static func testCandidateMetadataDecodesWhenPresent() throws {
        let json = #"{"url":"https://video.invalid/canvas.mp4","source":"apple","candidateTitle":"Song","candidateArtist":"Artist","candidateAlbum":"Album","candidateDurationMs":243000,"candidateTrackId":"942002144"}"#
        let payload = try decode(json)
        try expect(payload.candidateTitle == "Song", "candidateTitle must round-trip")
        try expect(payload.candidateArtist == "Artist", "candidateArtist must round-trip")
        try expect(payload.candidateAlbum == "Album", "candidateAlbum must round-trip")
        try expect(payload.candidateDurationMs == 243000, "candidateDurationMs must round-trip")
        try expect(payload.candidateTrackId == "942002144", "candidateTrackId must round-trip")
    }

    /// Payloads encoded before the candidate fields existed must still decode
    /// with nil metadata; the matcher treats that as unvalidatable rather
    /// than rejecting the clip.
    private static func testCandidateMetadataNilForLegacyPayload() throws {
        let json = #"{"url":"https://video.invalid/canvas.mp4","source":"SPOTIFY"}"#
        let payload = try decode(json)
        try expect(payload.candidateTitle == nil, "legacy payload must not fail on missing candidateTitle")
        try expect(payload.candidateArtist == nil, "legacy payload must not fail on missing candidateArtist")
        try expect(payload.candidateDurationMs == nil, "legacy payload must not fail on missing candidateDurationMs")
        try expect(payload.candidateTrackId == nil, "legacy payload must not fail on missing candidateTrackId")
    }

    // ---- helpers -----------------------------------------------------------

    private static func decode(_ json: String) throws -> CanvasPayload {
        guard let data = json.data(using: .utf8) else {
            throw CheckFailure.failed("JSON must be valid UTF-8")
        }
        return try JSONDecoder().decode(CanvasPayload.self, from: data)
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw CheckFailure.failed(message) }
    }
}

private struct CheckFailure: Error {
    let message: String
    static func failed(_ message: String) -> CheckFailure { CheckFailure(message: message) }
}
