import Foundation
import BitChordShared

/// Holds every Spotify playback session, keyed by playlist id, so a session
/// outlives the page that opened it. Clears when the Spotify token changes
/// (sign-out or account switch) and drops idle sessions.
///
/// Kept in its own file so the session test build (which compiles
/// SpotifyPlaybackSession.swift with fakes) does not need the real matcher,
/// loader or PlatformSettings.
@MainActor
final class SpotifyPlaybackStore {
    static let shared = SpotifyPlaybackStore()

    private var sessions: [String: SpotifyPlaybackSession] = [:]
    private var lastToken: String?

    private init() {
        lastToken = currentToken()
    }

    func session(
        playlistId: String,
        title: String,
        owner: String?,
        initialImageUrl: String?,
        controller: any SpotifyPlaybackPolicy.Controlling,
        onError: (@MainActor (SpotifyPlaybackPolicy.PlayFailure) -> Void)? = nil
    ) -> SpotifyPlaybackSession {
        // Clear all sessions when the Spotify account changes.
        let token = currentToken()
        if token != lastToken {
            sessions.removeAll()
            lastToken = token
        }
        if let existing = sessions[playlistId] { return existing }
        let session = SpotifyPlaybackSession(
            playlistId: playlistId,
            title: title,
            owner: owner,
            initialImageUrl: initialImageUrl,
            matcher: SpotifyPlaybackMatcher.shared,
            loader: SpotifyLibraryTrackLoader.shared,
            controller: controller,
            onError: onError
        )
        sessions[playlistId] = session
        return session
    }

    /// Drops sessions that are idle: no page open and not the playing context.
    func dropIdleSessions(activeContextID: String?) {
        sessions = sessions.filter { _, session in
            session.pageOpenCount > 0 || session.contextID == activeContextID
        }
    }

    private func currentToken() -> String? {
        PlatformSettings.shared.getSecret(key: "spotify_spdc_token")
    }
}
