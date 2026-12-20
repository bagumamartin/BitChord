import Foundation
#if canImport(UIKit)
import UIKit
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
    /// Whether the network path is metered (cellular / constrained).
    var isNetworkMetered: Bool
    /// Whether the network path is up at all.
    var isNetworkConnected: Bool
    /// Seconds until the next planned transition, or nil when no transition is
    /// planned. Drives urgency: work for an imminent transition is not
    /// speculative and keeps its budget under mild pressure.
    var secondsUntilNextTransition: Double?
    /// Whether the next track's analysis is already cached on disk.
    var isNextTrackAnalysed: Bool
    /// The user's chosen Automix tier as an upper-bound thread count (1/2/4).
    /// The governor may clamp below this, never above.
    var userThreadUpperBound: Int

    static let `default` = AnalysisSignalSnapshot(
        isLowPowerMode: false,
        thermalState: .nominal,
        batteryLevel: -1,
        isCharging: true,
        isVideoActive: false,
        bufferedFrames: .max,
        isNetworkMetered: false,
        isNetworkConnected: true,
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
    /// may look. Zero pauses speculative work entirely.
    var allowSpeculativeLookahead: Int
    /// Human-readable reason for the current budget, for diagnostics.
    var reason: String

    /// One-line summary for the Audio Pipeline diagnostics sheet, e.g.
    /// `"Efficient · Low Power Mode · 1 thread"`.
    var summaryLine: String {
        let tier: String
        switch inferenceThreads {
        case 1: tier = "Efficient"
        case 2: tier = "Balanced"
        default: tier = "Performance"
        }
        let threads = inferenceThreads == 1 ? "1 thread" : "\(inferenceThreads) threads"
        return "\(tier) · \(reason) · \(threads)"
    }
}

/// Pure policy: snapshot in, budget out. No system APIs, no side effects.
///
/// The rules, in order of precedence:
///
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

        // --- Critical: Low Power Mode or critical thermal ---
        if critical {
            if urgent {
                return AnalysisBudget(
                    maxConcurrentJobs: 1,
                    inferenceThreads: 1,
                    taskPriority: .utility,
                    allowCoreMLAccelerator: false,
                    allowSpeculativeLookahead: 0,
                    reason: lowPower ? "Low Power Mode" : "Critical thermal"
                )
            }
            return AnalysisBudget(
                maxConcurrentJobs: 1,
                inferenceThreads: 1,
                taskPriority: .background,
                allowCoreMLAccelerator: false,
                allowSpeculativeLookahead: 0,
                reason: lowPower ? "Low Power Mode" : "Critical thermal"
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
                    reason: "Serious thermal · urgent"
                )
            }
            return AnalysisBudget(
                maxConcurrentJobs: 1,
                inferenceThreads: 1,
                taskPriority: .utility,
                allowCoreMLAccelerator: false,
                allowSpeculativeLookahead: 0,
                reason: "Serious thermal"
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
                    reason: urgentReason(fair: fair, lowBattery: lowBattery) + " · urgent"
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
        if videoActive || bufferPressure || snapshot.isNetworkMetered && !snapshot.isNetworkConnected {
            if urgent {
                return AnalysisBudget(
                    maxConcurrentJobs: 2,
                    inferenceThreads: min(2, userCap),
                    taskPriority: .userInitiated,
                    allowCoreMLAccelerator: true,
                    allowSpeculativeLookahead: 1,
                    reason: playbackPressureReason(videoActive: videoActive, bufferPressure: bufferPressure) + " · urgent"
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
                reason: "Urgent transition"
            )
        }
        return AnalysisBudget(
            maxConcurrentJobs: 4,
            inferenceThreads: userCap,
            taskPriority: .utility,
            allowCoreMLAccelerator: true,
            allowSpeculativeLookahead: 2,
            reason: "Nominal"
        )
    }

    private static func urgentReason(fair: Bool, lowBattery: Bool) -> String {
        if fair && lowBattery { return "Fair thermal · low battery" }
        if fair { return "Fair thermal" }
        return "Low battery"
    }

    private static func playbackPressureReason(videoActive: Bool, bufferPressure: Bool) -> String {
        if videoActive && bufferPressure { return "Video + buffer pressure" }
        if videoActive { return "Video playing" }
        return "Buffer pressure"
    }
}

/// Live governor: collects system signals, debounces changes, and publishes
/// the current `AnalysisBudget` for the analysis queue, the Core ML backend,
/// and the native inference-thread cap.
///
/// Signal sources:
/// - `ProcessInfo.isLowPowerModeEnabled` + `NSProcessInfoPowerStateDidChange`
/// - `ProcessInfo.thermalState` + `thermalStateDidChange`
/// - `UIDevice.batteryLevel` / `batteryState` on iOS; treated as charging on
///   macOS (desktops have no battery; laptops are usually plugged in when
///   doing heavy work, and IOKit power-source polling is avoided here)
/// - Playback state (video active, buffer health, transition urgency) fed in
///   by `PlaybackController` via the `note…` methods
///
/// Changes are debounced by `debounceInterval` so a flurry of thermal or
/// battery notifications collapses into one re-evaluation.
final class AnalysisResourceGovernor: @unchecked Sendable {
    static let shared = AnalysisResourceGovernor()

    /// How long to wait after the last signal change before re-evaluating.
    private static let debounceInterval: TimeInterval = 2.0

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
    private var debounceWorkItem: DispatchWorkItem?
    private let debounceQueue = DispatchQueue(label: "bitchord.analysis-governor", qos: .utility)
    private var isStarted = false

    /// Playback-state inputs fed by `PlaybackController`. Guarded by `lock`.
    private var fedVideoActive = false
    private var fedBufferedFrames: UInt64 = .max
    private var fedSecondsUntilTransition: Double?
    private var fedIsNextTrackAnalysed = false
    private var fedUserThreadUpperBound = 4

    private init() {
        let snapshot = Self.collectSystemSnapshot(
            videoActive: false, bufferedFrames: .max,
            secondsUntilTransition: nil, isNextTrackAnalysed: false,
            userThreadUpperBound: 4
        )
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
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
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
    func noteBufferHealth(bufferedFrames: UInt64) {
        lock.lock()
        let changed = fedBufferedFrames != bufferedFrames
        fedBufferedFrames = bufferedFrames
        lock.unlock()
        if changed { scheduleReevaluation() }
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

    /// Schedules a debounced re-evaluation of the budget.
    private func scheduleReevaluation() {
        debounceQueue.async { [weak self] in
            guard let self else { return }
            self.debounceWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.reevaluate() }
            self.debounceWorkItem = work
            self.debounceQueue.asyncAfter(deadline: .now() + Self.debounceInterval, execute: work)
        }
    }

    /// Re-collects signals and recomputes the budget immediately.
    func reevaluate() {
        lock.lock()
        let videoActive = fedVideoActive
        let bufferedFrames = fedBufferedFrames
        let secondsUntilTransition = fedSecondsUntilTransition
        let isNextTrackAnalysed = fedIsNextTrackAnalysed
        let userThreadUpperBound = fedUserThreadUpperBound
        lock.unlock()

        let snapshot = Self.collectSystemSnapshot(
            videoActive: videoActive,
            bufferedFrames: bufferedFrames,
            secondsUntilTransition: secondsUntilTransition,
            isNextTrackAnalysed: isNextTrackAnalysed,
            userThreadUpperBound: userThreadUpperBound
        )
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

    /// Called on the debounce queue when the budget changes. Set by the app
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
        #else
        // macOS: desktops have no battery; laptops are treated as plugged in
        // rather than polling IOKit on every evaluation.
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
            isNetworkMetered: false, // fed separately if needed
            isNetworkConnected: true,
            secondsUntilNextTransition: secondsUntilTransition,
            isNextTrackAnalysed: isNextTrackAnalysed,
            userThreadUpperBound: userThreadUpperBound
        )
    }
}
