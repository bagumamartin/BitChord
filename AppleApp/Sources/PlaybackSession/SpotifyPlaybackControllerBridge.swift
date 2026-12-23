import Foundation
import BitChordShared

// Conformance of PlaybackController to the session's Controlling protocol,
// plus the appendToContext bridge that converts policy QueueEntry values to
// the app's QueueEntry. Kept in a Spotify-named file so the ownership rules
// stay clear; the additive method itself lives in PlaybackController+Queue.swift.

extension PlaybackController: SpotifyPlaybackPolicy.Controlling {
    /// True when playback stopped because the queue ran dry at a natural track
    /// end (repeat off, no next index) — not a user pause. Used by
    /// `appendToContext` to resume filling without overriding a user pause.
    var stoppedAtNaturalEnd: Bool {
        state == .stopped && pauseCause == .none && playbackContextID != nil
    }

    var currentEntryID: String? { current?.id }

    func play(
        entries: [SpotifyPlaybackPolicy.QueueEntry],
        at index: Int,
        context: String,
        contextID: String,
        continuationToken: String?
    ) {
        let converted = entries.map { e in
            QueueEntry.youtube(
                videoId: e.videoId,
                title: e.title,
                artist: e.artist,
                thumbnailUrl: e.thumbnailUrl,
                durationText: e.durationText,
                albumName: e.albumName
            )
        }
        play(
            converted,
            at: index,
            context: context,
            contextID: contextID,
            shuffleRequested: false,
            shuffleStart: false,
            boundedContext: true,
            continuationToken: continuationToken
        )
    }

    @discardableResult
    func appendToContext(
        entries: [SpotifyPlaybackPolicy.QueueEntry],
        contextID: String,
        moreComing: Bool
    ) -> Bool {
        let converted = entries.map { e in
            QueueEntry.youtube(
                videoId: e.videoId,
                title: e.title,
                artist: e.artist,
                thumbnailUrl: e.thumbnailUrl,
                durationText: e.durationText,
                albumName: e.albumName
            )
        }
        return appendToContext(converted, contextID: contextID, moreComing: moreComing)
    }
}
