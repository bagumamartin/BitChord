import Foundation

/// What the player can honestly tell the listener about local word timing.
enum LyricsAlignmentState: Equatable {
    case idle
    /// Held back to save power, until that ends or the listener asks.
    case batterySaver
    case permissionNeeded
    case languageUnavailable
    case deviceUnavailable
    case analyzing
    case partial
    case complete
    case noMatch
    case audioUnavailable
    case failed

    var message: String? {
        switch self {
        case .idle: nil
        case .batterySaver: String(localized: "Battery Saver is holding back word-by-word timing.")
        case .permissionNeeded: String(localized: "Speech Recognition permission is needed. Tap Retry to request it or enable it in Settings.")
        case .languageUnavailable: String(localized: "No supported speech language matches these lyrics.")
        case .deviceUnavailable: String(localized: "On-device speech recognition is unavailable for this language.")
        case .analyzing: String(localized: "Analyzing locally…")
        case .partial: String(localized: "Some lines synced locally; other lines remain untimed.")
        case .complete: String(localized: "Lyrics synced locally.")
        case .noMatch: String(localized: "No lyric words matched the audio confidently.")
        case .audioUnavailable: String(localized: "Audio could not be read for local syncing.")
        case .failed: String(localized: "Local lyric syncing failed.")
        }
    }

    var canRetry: Bool {
        switch self {
        case .languageUnavailable, .deviceUnavailable, .analyzing, .idle: false
        case .batterySaver, .permissionNeeded, .partial, .complete, .noMatch, .audioUnavailable, .failed: true
        }
    }
}
