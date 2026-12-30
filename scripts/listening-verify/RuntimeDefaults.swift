import Foundation

/// Stands in for the app's own, so a check never writes to its settings.
enum RuntimeDefaults {
    static let store = UserDefaults(suiteName: "app.bitchord.listening-check")!
}
