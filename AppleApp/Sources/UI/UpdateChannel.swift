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
    /// into the app applies. Intel Macs run a separate app with feeds of its
    /// own, so neither kind of Mac is offered the other's. All feeds are signed
    /// with the same EdDSA key.
    var macFeedURL: String? {
        let folder = "https://raw.githubusercontent.com/bagumamartin/BitChord/main/"
        #if arch(x86_64)
        return folder + (self == .nightly ? "appcast-nightly-intel.xml" : "appcast-intel.xml")
        #else
        return self == .nightly ? folder + "appcast-nightly.xml" : nil
        #endif
    }

    /// The page that installs this channel on an iPhone or iPad.
    var installPage: String {
        "https://bagumamartin.github.io/BitChord/" + (self == .nightly ? "nightly/" : "")
    }

    /// What a signing app subscribes to. It never offers the other channel's
    /// builds, except that Nightly's offers a stable release that is newer.
    var source: String { installPage + "source.json" }

    var label: String {
        switch self {
        case .stable: return String(localized: "Stable")
        case .nightly: return String(localized: "Nightly")
        }
    }

    var detail: String {
        switch self {
        case .stable:
            return String(localized: "Finished releases only.")
        case .nightly:
            return String(localized: "New features early, with less testing.")
        }
    }
}
