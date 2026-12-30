import Foundation
import Observation

/// How this device runs Karaoke: the stem separator works a ~7.8 s segment of
/// a song ahead of the playhead and has to stay ahead of playback. A device
/// that can't gets Automix's vocal model instead, which finds only the voice
/// but costs far less. Port of upstream `KaraokeDevice`, with Apple thresholds.
///
/// Two steps. A device short of memory never tries the stems ([mayRun]),
/// before its user downloads a model it cannot use: iOS devices need at least
/// 5.5 GB of physical memory (Android's 7 GB threshold is its own), and Macs
/// are not memory-gated. Any other device is timed on the first few windows
/// the engine prepares ([record]): one that prepares song faster than
/// [minSpeed] times real time keeps the stems; a slower one has that model
/// deleted and goes on with the vocals. The verdict is kept per app build
/// and model name, since either may run the model faster.
///
/// A Mac timed too slow may only have been busy: it goes on with the vocals,
/// and tries the stems again the next time Karaoke is switched on.
@MainActor
@Observable
final class KaraokeDevice {
    enum Verdict: Int {
        case unknown
        case capable
        case tooSlow
    }

    /// What Karaoke runs on: the four stems, or the vocals alone.
    enum Engine {
        case stems
        case vocals

        var model: AutomixModelStore.ModelID { self == .stems ? .stems : .vocals }
    }

    static let shared = KaraokeDevice()

    /// How much faster than playback Karaoke has to prepare song on its
    /// first, cool windows. Minutes of it heat a device up, and it has to stay
    /// above 1x through that, so these have to manage nearly twice
    /// playback.
    static let minSpeed = 1.8

    private(set) var verdict: Verdict = .unknown
    private(set) var mayRun = false

    /// This Mac fell short while Karaoke was on, which says nothing about later.
    private var busy = false

    var engine: Engine { mayRun && verdict != .tooSlow && !busy ? .stems : .vocals }

    private let defaults = UserDefaults.standard
    private static let keyVerdict = "karaoke_device_verdict"
    private static let keyBuild = "karaoke_device_build"
    private static let keyModel = "karaoke_device_model"

    private static var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    }

    func install() {
        #if os(iOS)
        mayRun = ProcessInfo.processInfo.physicalMemory >= 5_500_000_000
        #else
        mayRun = true
        #endif
        // Timed again when the app or the model changes: either may run faster.
        if (defaults.string(forKey: Self.keyBuild) ?? "") == Self.appBuild,
           (defaults.string(forKey: Self.keyModel) ?? "") == AutomixModelStore.ModelSpec.stems.fileName {
            verdict = Verdict(rawValue: defaults.integer(forKey: Self.keyVerdict)) ?? .unknown
        } else {
            verdict = .unknown
        }
    }

    /// Karaoke is being switched on: a Mac that was busy gets another try.
    func startAgain() { busy = false }

    /// The speed measured over the first windows (audio seconds per compute
    /// second). Settles the verdict the first time; returns it.
    @discardableResult
    func record(speed: Double) -> Verdict {
        if verdict != .unknown { return verdict }
        #if os(macOS)
        if speed < Self.minSpeed {
            busy = true
            return .tooSlow
        }
        #endif
        verdict = speed >= Self.minSpeed ? .capable : .tooSlow
        defaults.set(verdict.rawValue, forKey: Self.keyVerdict)
        defaults.set(Self.appBuild, forKey: Self.keyBuild)
        defaults.set(AutomixModelStore.ModelSpec.stems.fileName, forKey: Self.keyModel)
        return verdict
    }
}
