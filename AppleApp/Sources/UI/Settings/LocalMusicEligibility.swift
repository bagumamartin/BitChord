import Foundation

/// Whether a scanned file counts as music, for "Hide Clips and Recordings".
///
/// A folder of audio often holds ringtones and voice notes beside the songs,
/// so the scan has a second gate: long enough to be a song, and not inside a
/// folder named for something else. The container is not judged here; the scan
/// only collects files the app can play.
enum LocalMusicEligibility {
    static let minDurationSeconds = 30.0

    static let nonMusicFolders: Set<String> = [
        "alarms", "notifications", "ringtones", "podcasts", "audiobooks",
        "recordings", "voice recorder", "sound_recorder", "call_rec",
        "whatsapp voice notes",
    ]

    /// Judged from the chosen folder down: somebody who picks a folder called
    /// "Recordings" means it. A file whose length could not be read stays,
    /// because hiding a song is worse than showing a clip.
    static func isEligible(durationSeconds: Double, path: String, in folder: String) -> Bool {
        if durationSeconds > 0, durationSeconds < minDurationSeconds { return false }
        let inside = path.hasPrefix(folder) ? path.dropFirst(folder.count) : path[...]
        return !inside.lowercased().split(separator: "/").dropLast().contains {
            nonMusicFolders.contains(String($0))
        }
    }

    static func isEligible(_ track: LocalTrack, in folder: URL) -> Bool {
        isEligible(durationSeconds: track.durationSeconds, path: track.path, in: folder.path)
    }
}
