import AppIntents

// The transport buttons outside the app: the home-screen widget's and Control
// Center's. Compiled into both the widget extension, which draws the buttons,
// and the app, which owns the player.
//
// They are `AudioPlaybackIntent`s, so the system performs them in the app's
// own process, launching it in the background when it is not running and
// letting it start audio from there. A command left in shared defaults for the
// app to find reached it only while it was already playing.

enum TransportCommand: String, Sendable {
    case toggle, play, pause, next, previous
}

/// Where the app plugs its player in. Empty in the widget extension, where
/// these intents are described but never performed.
@MainActor
enum TransportIntentHandler {
    static var perform: ((TransportCommand) async -> Void)?
}

/// The home-screen widget's three buttons.
struct WidgetTransportIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "BitChord Transport"
    static let isDiscoverable = false

    @Parameter(title: "Command")
    var command: String

    init() { command = TransportCommand.toggle.rawValue }
    init(command: String) { self.command = command }

    func perform() async throws -> some IntentResult {
        if let command = TransportCommand(rawValue: command) {
            await TransportIntentHandler.perform?(command)
        }
        return .result()
    }
}

/// Control Center's play/pause. It is told which of the two was asked for, so a
/// control drawn from a stale state still does what its face says.
struct PlayPauseControlIntent: SetValueIntent, AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play or Pause"
    static let isDiscoverable = false

    @Parameter(title: "Playing")
    var value: Bool

    init() {}

    func perform() async throws -> some IntentResult {
        await TransportIntentHandler.perform?(value ? .play : .pause)
        return .result()
    }
}

/// Control Center's skip.
struct NextTrackControlIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Next Track"
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        await TransportIntentHandler.perform?(.next)
        return .result()
    }
}
