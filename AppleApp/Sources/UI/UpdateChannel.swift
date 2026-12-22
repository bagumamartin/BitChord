import Foundation
import BitChordShared

/// The release track this install listens to.
///
/// Stable is the default: the appcast baked into the app and the repository's
/// latest full release. Nightly is opt in, and the default only for builds
/// stamped nightly at release time: it follows the prereleases cut from the
/// Nightly branch on a separate appcast, so a stable listener is never offered
/// an unreviewed build and a nightly listener is not moved back by one.
enum UpdateChannel: String, CaseIterable, Identifiable {
    case stable
    case nightly

    var id: String { rawValue }

    /// The stamp decides the default only; the setting outlives updates.
    static var `default`: UpdateChannel {
        let stamp = Bundle.main.object(forInfoDictionaryKey: "BitChordUpdateChannel") as? String
        return UpdateChannel(rawValue: stamp ?? "") ?? .stable
    }

    static var current: UpdateChannel {
        let stored = PlatformSettings.shared.getString(key: "update_channel", default: "")
        return UpdateChannel(rawValue: stored) ?? `default`
    }

    static func set(_ channel: UpdateChannel) {
        PlatformSettings.shared.putString(key: "update_channel", value: channel.rawValue)
    }

    /// Sparkle checks one feed at a time. The updater delegate hands it this
    /// URL on the nightly track and nothing on stable, where the feed baked
    /// into the app applies. Both feeds are signed with the same EdDSA key.
    static let nightlyFeedURL = "https://raw.githubusercontent.com/bagumamartin/BitChord/main/appcast-nightly.xml"

    var label: String {
        switch self {
        case .stable: return "Stable"
        case .nightly: return "Nightly"
        }
    }

    var detail: String {
        switch self {
        case .stable:
            return "Reviewed releases. Updates arrive only when a full release is published."
        case .nightly:
            return "Early access prereleases from the Nightly branch. Newer, but less tested."
        }
    }
}
