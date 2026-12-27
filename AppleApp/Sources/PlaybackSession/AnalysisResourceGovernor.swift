import Foundation
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import IOKit.ps
#endif

/// A snapshot of the live signals the analysis budget is computed from.
///
/// Pure data — no system APIs, no side effects — so the policy that turns a
/// snapshot into a budget is testable in isolation (see
/// `AppleApp/tests/AnalysisGovernor/`). The live governor collects this
/// snapshot from system APIs and playback state, then hands it to the policy.
struct AnalysisSignalSnapshot: Sendable {
    /// `ProcessInfo.isLowPowerModeEnabled`.
    var isLowPowerMode: Bool
    /// `ProcessInfo.thermalState`.
    var thermalState: ProcessInfo.ThermalState
    /// 0…1, or −1 when the platform does not expose a battery (macOS desktop).
    var batteryLevel: Float
    /// Whether external power is connected. Always true on macOS desktops
    /// without a battery.
    var isCharging: Bool
    /// Whether a video surface is actively playing picture alongside the audio.
    var isVideoActive: Bool
    /// Frames the playback buffer currently holds; low values mean the stream
    /// is under pressure and analysis should not compete for bandwidth/CPU.
    var bufferedFrames: UInt64
    /// Seconds until the next planned transition, or nil when no transition is
    /// planned. Drives urgency: work for an imminent transition is not
    /// speculative and keeps its budget under mild pressure.
    var secondsUntilNextTransition: Double?
    /// Whether the next track's analysis is already cached on disk.
    var isNextTrackAnalysed: Bool
    /// The user's chosen Automix tier as an upper-bound thread count (1/2/4).
    /// The governor may clamp below this, never above.
    var userThreadUpperBound: Int
    /// The app is not on screen (iOS), where the system limits its CPU.
    var isInBackground = false

    static let `default` = AnalysisSignalSnapshot(
        isLowPowerMode: false,
        thermalState: .nominal,
        batteryLevel: -1,
        isCharging: true,
        isVideoActive: false,
        bufferedFrames: .max,
        secondsUntilNextTransition: nil,
        isNextTrackAnalysed: false,
        userThreadUpperBound: 4
    )
}

/// The scheduling class an analysis job runs at.
enum AnalysisTaskPriority: Sendable, Equatable {
    case userInitiated
    case utility
    case background

    var taskPriority: TaskPriority {
        switch self {
        case .userInitiated: return .userInitiated
        case .utility: return .utility
        case .background: return .background
        }
    }

    var label: String {
        switch self {
        case .userInitiated: return "User-initiated"
        case .utility: return "Utility"
        case .background: return "Background"
        }
    }
}

/// The computed budget for analysis work, derived from a signal snapshot.
struct AnalysisBudget: Sendable, Equatable {
    /// How many analysis jobs may run concurrently in `MusicAnalysisQueue`.
    var maxConcurrentJobs: Int
    /// Inference thread count for the native analyzer (1, 2, or 4). Always
    /// clamped to the user's tier as an upper bound.
    var inferenceThreads: Int
    /// The task priority new analysis jobs are submitted at.
    var taskPriority: AnalysisTaskPriority
    /// Whether Core ML may use the Neural Engine / GPU for analysis.
    var allowCoreMLAccelerator: Bool
    /// How many queue items ahead of the current track speculative analysis
    /// may look. Zero holds work for a transition that is still far off.
    var allowSpeculativeLookahead: Int
    /// Whether inference rests between evaluations, to stay under the
    /// background CPU limit.
    var isPaced = false
    /// Human-readable reason for the current budget, for diagnostics.
    var reason: String

    /// One-line summary for the Audio Pipeline diagnostics sheet, e.g.
    /// `"Efficient · Low Power Mode · 1 thread"`.
    var summaryLine: String {
        let tier: String
        switch inferenceThreads {
        case 1: tier = String(localized: "Efficient")
        case 2: tier = String(localized: "Balanced")
        default: tier = String(localized: "Performance")
        }
        let threads = inferenceThreads == 1
            ? String(localized: "1 thread") : String(localized: "\(inferenceThreads) threads")
        return "\(tier) · \(reason) · \(threads)"
    }
}

/// Pure policy: snapshot in, budget out. No system APIs, no side effects.
///
/// The rules, in order of precedence:
///
/// 0. **In the background** (iOS) — the minimum budget, and paced: the system
///    kills an app that averages over 80% of a core for a minute, and a single
///    unpaced inference thread does.
/// 1. **Critical thermal or Low Power Mode** — speculative work stops
///    entirely, concurrent jobs drop to one, inference drops to a single
///    thread, the Core ML accelerator is off, and jobs run at `.background`.
///    Urgent work (an imminent, un-analysed transition) still runs, but at
///    the minimum budget.
/// 2. **Serious thermal** — speculative lookahead drops to zero, concurrency
///    halves, inference clamps to 2 threads, accelerator stays on for urgent
///    work only.
/// 3. **Fair thermal, or battery below 20% and not charging** — speculative
///    lookahead is limited to one item, concurrency is capped at two.
/// 4. **Video active or buffer under pressure** — analysis yields CPU and
///    bandwidth to playback: concurrency capped at two, priority drops to
///    `.utility`.
/// 5. **Urgent work** (next transition within 30 s and not yet analysed)
///    overrides mild pressure: priority rises to `.userInitiated`, concurrency
///    and lookahead are restored, and the accelerator is allowed even under
///    fair thermal.
/// 6. **Nominal** — full budget, bounded by the user's tier.
enum AnalysisResourcePolicy {
    /// Seconds before a planned transition at which work becomes urgent.
    static let urgencyThreshold: Double = 30
    /// Buffered-frame floor below which playback is considered under pressure.
    static let bufferPressureThreshold: UInt64 = 8192

    static func budget(for snapshot: AnalysisSignalSnapshot) -> AnalysisBudget {
        let userCap = max(1, min(4, snapshot.userThreadUpperBound))
        let thermal = snapshot.thermalState
        let lowPower = snapshot.isLowPowerMode
        let critical = thermal == .critical || lowPower
        let serious = thermal == .serious
        let fair = thermal == .fair
        let lowBattery = snapshot.batteryLevel >= 0 && snapshot.batteryLevel < 0.20 && !snapshot.isCharging
        let bufferPressure = snapshot.bufferedFrames < bufferPressureThreshold
        let videoActive = snapshot.isVideoActive

        // Urgency: the next transition is close and its analysis is not done.
        let urgent: Bool = {
            guard let seconds = snapshot.secondsUntilNextTransition,
                  seconds >= 0, seconds <= urgencyThreshold,
                  !snapshot.isNextTrackAnalysed
            else { return false }
            return true
        }()

        // --- Background: under the system's CPU limit, whatever else is true ---
        if snapshot.isInBackground {
            return AnalysisBudget(
                maxConcurrentJobs: 1,
                inferenceThreads: 1,
                taskPriority: urgent ? .utility : .background,
                allowCoreMLAccelerator: false,
                allowSpeculativeLookahead: 0,
                isPaced: true,
                reason: String(localized: "In the background")
            )
        }

        // --- Critical: Low Power Mode or critical thermal ---
        if critical {
            if urgent {
                return AnalysisBudget(
                    maxConcurrentJobs: 1,
                    inferenceThreads: 1,
                    taskPriority: .utility,
                    allowCoreMLAccelerator: false,
                    allowSpeculativeLookahead: 0,
                    reason: lowPower ? String(localized: "Low Power Mode") : String(localized: "Critical thermal")
                )
            }
            return AnalysisBudget(
                maxConcurrentJobs: 1,
                inferenceThreads: 1,
                taskPriority: .background,
                allowCoreMLAccelerator: false,
                allowSpeculativeLookahead: 0,
                reason: lowPower ? String(localized: "Low Power Mode") : String(localized: "Critical thermal")
            )
        }

        // --- Serious thermal ---
        if serious {
            if urgent {
                return AnalysisBudget(
                    maxConcurrentJobs: 2,
                    inferenceThreads: min(2, userCap),
                    taskPriority: .userInitiated,
                    allowCoreMLAccelerator: true,
                    allowSpeculativeLookahead: 0,
                    reason: String(localized: "Serious thermal") + " · " + String(localized: "urgent")
                )
            }
            return AnalysisBudget(
                maxConcurrentJobs: 1,
                inferenceThreads: 1,
                taskPriority: .utility,
                allowCoreMLAccelerator: false,
                allowSpeculativeLookahead: 0,
                reason: String(localized: "Serious thermal")
            )
        }

        // --- Fair thermal or low battery: mild pressure ---
        if fair || lowBattery {
            if urgent {
                return AnalysisBudget(
                    maxConcurrentJobs: 2,
                    inferenceThreads: min(2, userCap),
                    taskPriority: .userInitiated,
                    allowCoreMLAccelerator: true,
                    allowSpeculativeLookahead: 1,
                    reason: urgentReason(fair: fair, lowBattery: lowBattery) + " · " + String(localized: "urgent")
                )
            }
            return AnalysisBudget(
                maxConcurrentJobs: 2,
                inferenceThreads: min(2, userCap),
                taskPriority: .utility,
                allowCoreMLAccelerator: true,
                allowSpeculativeLookahead: 1,
                reason: urgentReason(fair: fair, lowBattery: lowBattery)
            )
        }

        // --- Playback pressure: video active or buffer low ---
        if videoActive || bufferPressure {
            if urgent {
                return AnalysisBudget(
                    maxConcurrentJobs: 2,
                    inferenceThreads: min(2, userCap),
                    taskPriority: .userInitiated,
                    allowCoreMLAccelerator: true,
                    allowSpeculativeLookahead: 1,
                    reason: playbackPressureReason(videoActive: videoActive, bufferPressure: bufferPressure) + " · " + String(localized: "urgent")
                )
            }
            return AnalysisBudget(
                maxConcurrentJobs: 2,
                inferenceThreads: min(2, userCap),
                taskPriority: .utility,
                allowCoreMLAccelerator: true,
                allowSpeculativeLookahead: 1,
                reason: playbackPressureReason(videoActive: videoActive, bufferPressure: bufferPressure)
            )
        }

        // --- Nominal: full budget, bounded by the user's tier ---
        if urgent {
            return AnalysisBudget(
                maxConcurrentJobs: 4,
                inferenceThreads: userCap,
                taskPriority: .userInitiated,
                allowCoreMLAccelerator: true,
                allowSpeculativeLookahead: 2,
                reason: String(localized: "Urgent transition")
            )
        }
        return AnalysisBudget(
            maxConcurrentJobs: 4,
            inferenceThreads: userCap,
            taskPriority: .utility,
            allowCoreMLAccelerator: true,
            allowSpeculativeLookahead: 2,
            reason: String(localized: "Nominal")
        )
    }

    private static func urgentReason(fair: Bool, lowBattery: Bool) -> String {
        if fair && lowBattery { return String(localized: "Fair thermal · low battery") }
        if fair { return String(localized: "Fair thermal") }
        return String(localized: "Low battery")
    }

    private static func playbackPressureReason(videoActive: Bool, bufferPressure: Bool) -> String {
        if videoActive && bufferPressure { return String(localized: "Video + buffer pressure") }
        if videoActive { return String(localized: "Video playing") }
        return String(localized: "Buffer pressure")
    }
}

/// User-facing battery efficiency mode.
enum BatterySaverMode: String, Sendable, Equatable {
    /// Activates automatically on Low Power Mode, warm thermal state, or low
    /// battery while unplugged.
    case auto = "AUTO"
    /// Always conserve battery and data.
    case on = "ON"
    /// Never throttle visuals/features for battery saving beyond system limits.
    case off = "OFF"

    static let key = "battery_saver_mode"

    static var current: BatterySaverMode {
        let raw = UserDefaults.standard.string(forKey: key) ?? "AUTO"
        return BatterySaverMode(rawValue: raw) ?? .auto
    }
}

/// Controls whether Automix may run uncached ML analysis while the app is in
/// the background on iOS.
enum BackgroundAnalysisMode: String, Sendable, Equatable {
    /// Default: use cached analyses or smooth equal-power crossfades in the
    /// background — zero background ML CPU spikes.
    case cachedOnly = "CACHED_ONLY"
    /// Allow safely paced Efficiency-core analysis while locked.
    case paced = "PACED"

    static let key = "background_automix_analysis"

    static var current: BackgroundAnalysisMode {
        let raw = UserDefaults.standard.string(forKey: key) ?? "CACHED_ONLY"
        return BackgroundAnalysisMode(rawValue: raw) ?? .cachedOnly
    }
}

/// Live governor: collects system signals, debounces changes, and publishes
/// the current `AnalysisBudget` for the analysis queue, the Core ML backend,
/// and the native inference-thread cap.
///
/// Signal sources:
/// - `ProcessInfo.isLowPowerModeEnabled` + `NSProcessInfoPowerStateDidChange`
/// - `ProcessInfo.thermalState` + `thermalStateDidChange`
/// - `UIDevice.batteryLevel` / `batteryState` on iOS; the internal battery's
///   IOKit power source on macOS, read once per re-evaluation
/// - Playback state (video active, buffer health, transition urgency) fed in
///   by `PlaybackController` via the `note…` methods
///
/// Changes are coalesced: the first one schedules a re-evaluation
/// `coalesceInterval` later and the rest join it. The deadline never moves.
/// It used to restart on every change, and playback feeds a changed buffer
/// level four times a second, so the budget was never recomputed mid-song.
final class AnalysisResourceGovernor: @unchecked Sendable {
    static let shared = AnalysisResourceGovernor()

    /// The longest a signal change waits before it is acted on.
    private static let coalesceInterval: TimeInterval = 2.0

    private let lock = NSLock()
    private var _budget: AnalysisBudget
    private var _snapshot: AnalysisSignalSnapshot

    /// The current budget. Thread-safe; read from any queue. Auto-starts
    /// signal observation on first access so the governor works without an
    /// explicit launch hook.
    var budget: AnalysisBudget {
        ensureStarted()
        lock.lock()
        defer { lock.unlock() }
        return _budget
    }

    /// The current signal snapshot, for diagnostics.
    var snapshot: AnalysisSignalSnapshot {
        ensureStarted()
        lock.lock()
        defer { lock.unlock() }
        return _snapshot
    }

    /// Whether Battery Saver is currently active given the user's mode and live
    /// thermal / power signals.
    var isBatterySaverActive: Bool {
        switch BatterySaverMode.current {
        case .on:
            return true
        case .off:
            return false
        case .auto:
            let snap = snapshot
            let lowBattery = snap.batteryLevel >= 0 && snap.batteryLevel < 0.20 && !snap.isCharging
            return snap.isLowPowerMode
                || snap.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                || lowBattery
        }
    }

    /// Whether uncached Automix ML analysis may run right now. In the
    /// background on iOS this defaults to cached-only (using disk-cached
    /// analyses or smooth crossfades) unless the user opts into paced
    /// background analysis and the device is not thermally/power-constrained.
    var allowsUncachedAnalysis: Bool {
        let snap = snapshot
        if snap.isInBackground {
            guard BackgroundAnalysisMode.current == .paced else { return false }
            guard !snap.isLowPowerMode,
                  snap.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
                  BatterySaverMode.current != .on else { return false }
            return true
        }
        if BatterySaverMode.current == .on {
            return false
        }
        return true
    }

    /// Starts signal observation on first access. Checks under the lock, then
    /// calls `start()` outside it to avoid re-entering the lock.
    private func ensureStarted() {
        lock.lock()
        let needsStart = !isStarted
        lock.unlock()
        if needsStart { start() }
    }

    private var thermalObserver: NSObjectProtocol?
    private var powerStateObserver: NSObjectProtocol?
    #if canImport(UIKit)
    private var batteryLevelObserver: NSObjectProtocol?
    private var batteryStateObserver: NSObjectProtocol?
    #endif
    /// Set while a re-evaluation is scheduled. Guarded by `lock`.
    private var reevaluationPending = false
    private let evaluationQueue = DispatchQueue(label: "bitchord.analysis-governor", qos: .utility)
    private var isStarted = false

    /// Playback-state inputs fed by `PlaybackController`. Guarded by `lock`.
    private var fedVideoActive = false
    private var fedBufferedFrames: UInt64 = .max
    private var fedSecondsUntilTransition: Double?
    private var fedIsNextTrackAnalysed = false
    private var fedUserThreadUpperBound = 4
    private var fedInBackground = false

    private init() {
        var snapshot = Self.collectSystemSnapshot(
            videoActive: false, bufferedFrames: .max,
            secondsUntilTransition: nil, isNextTrackAnalysed: false,
            userThreadUpperBound: 4
        )
        #if canImport(UIKit)
        // Initialize background state accurately even on widget/background launch
        // where no initial scenePhase transition fires.
        let startedInBackground: Bool
        if Thread.isMainThread {
            startedInBackground = MainActor.assumeIsolated {
                UIApplication.shared.applicationState == .background
            }
        } else {
            startedInBackground = false
        }
        self.fedInBackground = startedInBackground
        snapshot.isInBackground = startedInBackground
        #endif
        self._snapshot = snapshot
        self._budget = AnalysisResourcePolicy.budget(for: snapshot)
    }

    // MARK: - Lifecycle

    /// Starts observing system signals. Idempotent; call from app launch.
    func start() {
        lock.lock()
        guard !isStarted else { lock.unlock(); return }
        isStarted = true
        lock.unlock()

        let center = NotificationCenter.default
        thermalObserver = center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.scheduleReevaluation() }
        powerStateObserver = center.addObserver(
            forName: Notification.Name("NSProcessInfoPowerStateDidChange"),
            object: nil, queue: nil
        ) { [weak self] _ in self?.scheduleReevaluation() }

        #if canImport(UIKit)
        UIDevice.current.isBatteryMonitoringEnabled = true
        batteryLevelObserver = center.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.scheduleReevaluation() }
        batteryStateObserver = center.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.scheduleReevaluation() }
        #endif

        scheduleReevaluation()
    }

    /// Stops observing system signals.
    func stop() {
        lock.lock()
        guard isStarted else { lock.unlock(); return }
        isStarted = false
        lock.unlock()

        let center = NotificationCenter.default
        if let observer = thermalObserver { center.removeObserver(observer); thermalObserver = nil }
        if let observer = powerStateObserver { center.removeObserver(observer); powerStateObserver = nil }
        #if canImport(UIKit)
        if let observer = batteryLevelObserver { center.removeObserver(observer); batteryLevelObserver = nil }
        if let observer = batteryStateObserver { center.removeObserver(observer); batteryStateObserver = nil }
        #endif
    }

    // MARK: - Playback-state inputs (fed by PlaybackController)

    /// Whether a video surface is actively playing picture.
    func noteVideoActive(_ active: Bool) {
        lock.lock()
        let changed = fedVideoActive != active
        fedVideoActive = active
        lock.unlock()
        if changed { scheduleReevaluation() }
    }

    /// Current playback buffer health, in frames.
    /// Only triggers a re-evaluation when crossing the buffer-pressure
    /// threshold, avoiding unnecessary governor wakeups every 250 ms.
    func noteBufferHealth(bufferedFrames: UInt64) {
        let threshold = AnalysisResourcePolicy.bufferPressureThreshold
        lock.lock()
        let wasUnderPressure = fedBufferedFrames < threshold
        let nowUnderPressure = bufferedFrames < threshold
        fedBufferedFrames = bufferedFrames
        lock.unlock()
        if wasUnderPressure != nowUnderPressure { scheduleReevaluation() }
    }

    /// Urgency of the next planned transition.
    /// - Parameter secondsUntilTransition: seconds until the next planned
    ///   transition, or nil when no transition is planned.
    /// - Parameter isNextTrackAnalysed: whether the next track's analysis is
    ///   already cached.
    func noteTransitionUrgency(secondsUntilTransition: Double?, isNextTrackAnalysed: Bool) {
        lock.lock()
        let changed = fedSecondsUntilTransition != secondsUntilTransition
            || fedIsNextTrackAnalysed != isNextTrackAnalysed
        fedSecondsUntilTransition = secondsUntilTransition
        fedIsNextTrackAnalysed = isNextTrackAnalysed
        lock.unlock()
        if changed { scheduleReevaluation() }
    }

    /// The app left or returned to the screen. Acted on at once: the CPU limit
    /// starts counting straight away.
    func noteInBackground(_ inBackground: Bool) {
        lock.lock()
        let changed = fedInBackground != inBackground
        fedInBackground = inBackground
        lock.unlock()
        if changed { evaluationQueue.async { [weak self] in self?.reevaluate() } }
    }

    /// The user's Automix tier as an upper-bound thread count (1/2/4).
    func noteUserThreadUpperBound(_ threads: Int) {
        let clamped = max(1, min(4, threads))
        lock.lock()
        let changed = fedUserThreadUpperBound != clamped
        fedUserThreadUpperBound = clamped
        lock.unlock()
        if changed { scheduleReevaluation() }
    }

    // MARK: - Re-evaluation

    /// Schedules a re-evaluation unless one is already on its way.
    private func scheduleReevaluation() {
        lock.lock()
        let alreadyPending = reevaluationPending
        reevaluationPending = true
        lock.unlock()
        guard !alreadyPending else { return }
        evaluationQueue.asyncAfter(deadline: .now() + Self.coalesceInterval) { [weak self] in
            self?.reevaluate()
        }
    }

    /// Re-collects signals and recomputes the budget immediately.
    func reevaluate() {
        lock.lock()
        // Cleared before the inputs are read, so a change landing after this
        // point schedules its own pass.
        reevaluationPending = false
        let videoActive = fedVideoActive
        let bufferedFrames = fedBufferedFrames
        let secondsUntilTransition = fedSecondsUntilTransition
        let isNextTrackAnalysed = fedIsNextTrackAnalysed
        let userThreadUpperBound = fedUserThreadUpperBound
        let inBackground = fedInBackground
        lock.unlock()

        var snapshot = Self.collectSystemSnapshot(
            videoActive: videoActive,
            bufferedFrames: bufferedFrames,
            secondsUntilTransition: secondsUntilTransition,
            isNextTrackAnalysed: isNextTrackAnalysed,
            userThreadUpperBound: userThreadUpperBound
        )
        snapshot.isInBackground = inBackground
        let newBudget = AnalysisResourcePolicy.budget(for: snapshot)

        lock.lock()
        let changed = _budget != newBudget
        _snapshot = snapshot
        _budget = newBudget
        lock.unlock()

        if changed {
            onBudgetChange?(newBudget)
        }
    }

    /// Called on the evaluation queue when the budget changes. Set by the app
    /// to propagate the new inference-thread cap to the native engine.
    var onBudgetChange: ((AnalysisBudget) -> Void)?

    // MARK: - System signal collection

    private static func collectSystemSnapshot(
        videoActive: Bool,
        bufferedFrames: UInt64,
        secondsUntilTransition: Double?,
        isNextTrackAnalysed: Bool,
        userThreadUpperBound: Int
    ) -> AnalysisSignalSnapshot {
        let processInfo = ProcessInfo.processInfo
        #if canImport(UIKit)
        let device = UIDevice.current
        let batteryLevel = device.isBatteryMonitoringEnabled ? device.batteryLevel : -1
        let isCharging: Bool = {
            switch device.batteryState {
            case .charging, .full: return true
            case .unplugged: return false
            default: return true // .unknown — assume plugged in
            }
        }()
        #elseif os(macOS)
        let (batteryLevel, isCharging) = macBattery()
        #else
        let batteryLevel: Float = -1
        let isCharging = true
        #endif

        return AnalysisSignalSnapshot(
            isLowPowerMode: processInfo.isLowPowerModeEnabled,
            thermalState: processInfo.thermalState,
            batteryLevel: batteryLevel,
            isCharging: isCharging,
            isVideoActive: videoActive,
            bufferedFrames: bufferedFrames,
            secondsUntilNextTransition: secondsUntilTransition,
            isNextTrackAnalysed: isNextTrackAnalysed,
            userThreadUpperBound: userThreadUpperBound
        )
    }

    #if os(macOS)
    /// The internal battery's level and whether external power is connected.
    /// A Mac without one reports no battery, always powered.
    private static func macBattery() -> (level: Float, charging: Bool) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return (-1, true) }
        for source in sources {
            guard let details = IOPSGetPowerSourceDescription(info, source)?
                    .takeUnretainedValue() as? [String: Any],
                  details[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = details[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = details[kIOPSMaxCapacityKey] as? Int, maximum > 0
            else { continue }
            let powered = details[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            return (Float(current) / Float(maximum), powered)
        }
        return (-1, true)
    }
    #endif
}
