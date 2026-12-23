import Foundation

// Stubs for the BitChordShared types that SpotifyPlaybackMatcher.swift
// references, so the matcher can be compiled and tested in isolation with a
// fake bridge.

protocol SpotifyImportBridgeResultCallback: AnyObject {
    func onResult(json: String?, message: String?)
}

/// A fake SpotifyImportBridge. The test sets `handler` to control what the
/// "network" returns: matched JSON, missing JSON, an error message, or nothing.
final class SpotifyImportBridge {
    static let shared = SpotifyImportBridge()

    typealias Handler = (String, String, Int64, String?, @escaping (String?, String?) -> Void) -> Void
    static var handler: Handler?

    /// Records every call so tests can assert no duplicate searches fire.
    private(set) var calls: [(title: String, artist: String, durationMs: Int64)] = []

    func match(
        title: String,
        artists: String,
        durationMs: Int64,
        language: String?,
        callback: SpotifyImportBridgeResultCallback
    ) {
        calls.append((title, artists, durationMs))
        Self.handler?(title, artists, durationMs, language) { json, message in
            callback.onResult(json: json, message: message)
        }
    }

    func reset() {
        calls = []
        Self.handler = nil
    }
}
