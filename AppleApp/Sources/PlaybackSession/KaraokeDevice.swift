import Foundation

/// Whether this device can run Karaoke: the stem separator works a ~7.8 s
/// segment of a song ahead of the playhead and has to stay ahead of playback.
/// Port of upstream `KaraokeDevice`, with Apple thresholds.
///
/// Two steps. A device short of memory is turned away at once ([mayRun]),
/// before its user downloads a model it cannot use: iOS devices need at least
/// 5.5 GB of physical memory (Android's 7 GB threshold is its own), and Macs
/// are not memory-gated. Any other device is timed on the first few windows
/// the engine prepares ([record]): one that prepares song faster than
/// [minSpeed] times real time passes; a slower one is told Karaoke needs a
/// faster device and its model is deleted. The verdict is kept per app build
/// and model name, since either may run the model faster.
///
/// Every Mac this app runs on is fast enough when idle, so a slow reading
/// there means it was busy: Karaoke turns off, but may be tried again.
@MainActor
final class KaraokeDevice {
    enum Verdict: Int {
        case unknown
        case capable
        case tooSlow
    }

    static let shared = KaraokeDevice()

    /// How much faster than playback Karaoke has to prepare song on its
    /// first, cool windows. Minutes of it heat a device up, and it has to stay
    /// above 1x through that, so these have to manage nearly twice
    /// playback.
    static let minSpeed = 1.8

    private(set) var verdict: Verdict = .unknown
    private(set) var mayRun = false

    /// Karaoke is out of reach here: too little memory, or timed too slow.
    var unsupported: Bool { !mayRun || verdict == .tooSlow }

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

    /// The speed measured over the first windows (audio seconds per compute
    /// second). Settles the verdict the first time; returns it.
    @discardableResult
    func record(speed: Double) -> Verdict {
        if verdict != .unknown { return verdict }
        #if os(macOS)
        if speed < Self.minSpeed { return .tooSlow }
        #endif
        verdict = speed >= Self.minSpeed ? .capable : .tooSlow
        defaults.set(verdict.rawValue, forKey: Self.keyVerdict)
        defaults.set(Self.appBuild, forKey: Self.keyBuild)
        defaults.set(AutomixModelStore.ModelSpec.stems.fileName, forKey: Self.keyModel)
        return verdict
    }
}
