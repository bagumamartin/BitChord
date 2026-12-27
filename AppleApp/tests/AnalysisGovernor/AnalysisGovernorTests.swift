import Foundation

/// Standalone executable checks for the adaptive analysis resource governor,
/// so the repository's Swift project does not need a separate XCTest target
/// just to exercise the pure budget policy. Run with:
///
///   swiftc -parse-as-library \
///     AppleApp/Sources/PlaybackSession/AnalysisResourceGovernor.swift \
///     AppleApp/tests/AnalysisGovernor/AnalysisGovernorTests.swift \
///     -o /tmp/analysis-governor-tests
///   /tmp/analysis-governor-tests
///
/// or simply `bash scripts/check-analysis-governor.sh`.
@main
enum AnalysisGovernorTests {
    static func main() throws {
        try testNominalFullBudget()
        try testLowPowerModePausesSpeculative()
        try testCriticalThermalPausesSpeculative()
        try testSeriousThermalReducesBudget()
        try testFairThermalMildPressure()
        try testLowBatteryMildPressure()
        try testUrgentOverridesMildPressure()
        try testUrgentDoesNotOverrideCritical()
        try testVideoActiveReducesBudget()
        try testBufferPressureReducesBudget()
        try testUserTierUpperBoundRespected()
        try testSummaryLine()
        try testNextTrackAnalysedNotUrgent()
        try testBackgroundIsPaced()
        try testBatterySaverAndBackgroundModes()
        try testAdaptsDuringPlayback()
        print("analysis governor tests passed")
    }

    // MARK: - Helpers

    private static func snapshot(
        isLowPowerMode: Bool = false,
        thermalState: ProcessInfo.ThermalState = .nominal,
        batteryLevel: Float = -1,
        isCharging: Bool = true,
        isVideoActive: Bool = false,
        bufferedFrames: UInt64 = .max,
        secondsUntilNextTransition: Double? = nil,
        isNextTrackAnalysed: Bool = false,
        userThreadUpperBound: Int = 4
    ) -> AnalysisSignalSnapshot {
        AnalysisSignalSnapshot(
            isLowPowerMode: isLowPowerMode,
            thermalState: thermalState,
            batteryLevel: batteryLevel,
            isCharging: isCharging,
            isVideoActive: isVideoActive,
            bufferedFrames: bufferedFrames,
            secondsUntilNextTransition: secondsUntilNextTransition,
            isNextTrackAnalysed: isNextTrackAnalysed,
            userThreadUpperBound: userThreadUpperBound
        )
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw GovernorCheckFailure.failed(message) }
    }

    // MARK: - Tests

    /// Nominal signals, no urgency: full budget bounded by the user's tier.
    private static func testNominalFullBudget() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot())
        try expect(budget.maxConcurrentJobs == 4, "nominal allows 4 concurrent jobs")
        try expect(budget.inferenceThreads == 4, "nominal allows 4 threads at PERFORMANCE cap")
        try expect(budget.taskPriority == .utility, "nominal non-urgent runs at .utility")
        try expect(budget.allowCoreMLAccelerator, "nominal allows the accelerator")
        try expect(budget.allowSpeculativeLookahead == 2, "nominal allows 2-item lookahead")
        try expect(budget.reason == "Nominal", "nominal reason")
    }

    /// Low Power Mode: speculative work stops, everything drops to minimum.
    private static func testLowPowerModePausesSpeculative() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(isLowPowerMode: true))
        try expect(budget.maxConcurrentJobs == 1, "LPM allows only 1 concurrent job")
        try expect(budget.inferenceThreads == 1, "LPM clamps to 1 thread")
        try expect(budget.taskPriority == .background, "LPM non-urgent runs at .background")
        try expect(!budget.allowCoreMLAccelerator, "LPM disables the accelerator")
        try expect(budget.allowSpeculativeLookahead == 0, "LPM pauses speculative work")
        try expect(budget.reason == "Low Power Mode", "LPM reason")
    }

    /// Critical thermal: same as Low Power Mode.
    private static func testCriticalThermalPausesSpeculative() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(thermalState: .critical))
        try expect(budget.maxConcurrentJobs == 1, "critical thermal allows only 1 job")
        try expect(budget.inferenceThreads == 1, "critical thermal clamps to 1 thread")
        try expect(!budget.allowCoreMLAccelerator, "critical thermal disables accelerator")
        try expect(budget.allowSpeculativeLookahead == 0, "critical thermal pauses speculative")
        try expect(budget.reason == "Critical thermal", "critical thermal reason")
    }

    /// Serious thermal, non-urgent: reduced budget, no speculative work.
    private static func testSeriousThermalReducesBudget() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(thermalState: .serious))
        try expect(budget.maxConcurrentJobs == 1, "serious thermal allows only 1 job")
        try expect(budget.inferenceThreads == 1, "serious thermal clamps to 1 thread")
        try expect(!budget.allowCoreMLAccelerator, "serious thermal disables accelerator")
        try expect(budget.allowSpeculativeLookahead == 0, "serious thermal pauses speculative")
    }

    /// Fair thermal: mild pressure — reduced concurrency, limited lookahead.
    private static func testFairThermalMildPressure() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(thermalState: .fair))
        try expect(budget.maxConcurrentJobs == 2, "fair thermal caps at 2 jobs")
        try expect(budget.inferenceThreads == 2, "fair thermal clamps to 2 threads")
        try expect(budget.allowSpeculativeLookahead == 1, "fair thermal allows 1-item lookahead")
        try expect(budget.allowCoreMLAccelerator, "fair thermal keeps accelerator")
    }

    /// Low battery (below 20%, not charging): mild pressure like fair thermal.
    private static func testLowBatteryMildPressure() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(batteryLevel: 0.15, isCharging: false))
        try expect(budget.maxConcurrentJobs == 2, "low battery caps at 2 jobs")
        try expect(budget.inferenceThreads == 2, "low battery clamps to 2 threads")
        try expect(budget.reason == "Low battery", "low battery reason")
    }

    /// Charging at the same battery level: no pressure.
    private static func testChargingBatteryNoPressure() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(batteryLevel: 0.15, isCharging: true))
        try expect(budget.maxConcurrentJobs == 4, "charging battery is not pressure")
        try expect(budget.reason == "Nominal", "charging battery reads nominal")
    }

    /// Urgent work (transition within 30s, not analysed) under fair thermal:
    /// priority rises, accelerator stays on.
    private static func testUrgentOverridesMildPressure() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(
            thermalState: .fair,
            secondsUntilNextTransition: 10,
            isNextTrackAnalysed: false
        ))
        try expect(budget.taskPriority == .userInitiated, "urgent work rises to .userInitiated")
        try expect(budget.allowCoreMLAccelerator, "urgent work keeps accelerator under fair thermal")
        try expect(budget.reason.contains("urgent"), "urgent reason suffix")
    }

    /// Urgent work under critical thermal / LPM: still minimal budget.
    private static func testUrgentDoesNotOverrideCritical() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(
            isLowPowerMode: true,
            secondsUntilNextTransition: 5,
            isNextTrackAnalysed: false
        ))
        try expect(budget.inferenceThreads == 1, "urgent under LPM still 1 thread")
        try expect(!budget.allowCoreMLAccelerator, "urgent under LPM still no accelerator")
        try expect(budget.allowSpeculativeLookahead == 0, "urgent under LPM still no speculative")
        // Urgent under LPM runs at .utility (not .background), because the
        // transition is imminent and the work is not speculative.
        try expect(budget.taskPriority == .utility, "urgent under LPM runs at .utility")
    }

    /// Video playback active: analysis yields CPU to playback.
    private static func testVideoActiveReducesBudget() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(isVideoActive: true))
        try expect(budget.maxConcurrentJobs == 2, "video active caps at 2 jobs")
        try expect(budget.inferenceThreads == 2, "video active clamps to 2 threads")
        try expect(budget.reason == "Video playing", "video active reason")
    }

    /// Buffer under pressure: analysis yields to playback.
    private static func testBufferPressureReducesBudget() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(bufferedFrames: 1024))
        try expect(budget.maxConcurrentJobs == 2, "buffer pressure caps at 2 jobs")
        try expect(budget.reason == "Buffer pressure", "buffer pressure reason")
    }

    /// The user's tier is an upper bound: EFFICIENT (1 thread) cannot be
    /// raised by the governor even when nominal.
    private static func testUserTierUpperBoundRespected() throws {
        let efficient = AnalysisResourcePolicy.budget(for: snapshot(userThreadUpperBound: 1))
        try expect(efficient.inferenceThreads == 1, "EFFICIENT cap holds at nominal")

        let balanced = AnalysisResourcePolicy.budget(for: snapshot(userThreadUpperBound: 2))
        try expect(balanced.inferenceThreads == 2, "BALANCED cap holds at nominal")

        // Under fair thermal, even PERFORMANCE is clamped to 2.
        let perfFair = AnalysisResourcePolicy.budget(for: snapshot(
            thermalState: .fair,
            userThreadUpperBound: 4
        ))
        try expect(perfFair.inferenceThreads == 2, "fair thermal clamps PERFORMANCE to 2")

        // Under serious thermal, even PERFORMANCE is clamped to 1.
        let perfSerious = AnalysisResourcePolicy.budget(for: snapshot(
            thermalState: .serious,
            userThreadUpperBound: 4
        ))
        try expect(perfSerious.inferenceThreads == 1, "serious thermal clamps PERFORMANCE to 1")
    }

    /// The diagnostics summary line format.
    private static func testSummaryLine() throws {
        let nominal = AnalysisResourcePolicy.budget(for: snapshot())
        try expect(
            nominal.summaryLine == "Performance · Nominal · 4 threads",
            "nominal summary line, got: \(nominal.summaryLine)"
        )

        let lpm = AnalysisResourcePolicy.budget(for: snapshot(isLowPowerMode: true))
        try expect(
            lpm.summaryLine == "Efficient · Low Power Mode · 1 thread",
            "LPM summary line, got: \(lpm.summaryLine)"
        )

        let fair = AnalysisResourcePolicy.budget(for: snapshot(thermalState: .fair))
        try expect(
            fair.summaryLine == "Balanced · Fair thermal · 2 threads",
            "fair thermal summary line, got: \(fair.summaryLine)"
        )
    }

    /// When the next track is already analysed, the work is not urgent even
    /// if the transition is imminent.
    private static func testNextTrackAnalysedNotUrgent() throws {
        let budget = AnalysisResourcePolicy.budget(for: snapshot(
            thermalState: .fair,
            secondsUntilNextTransition: 5,
            isNextTrackAnalysed: true
        ))
        try expect(budget.taskPriority == .utility, "analysed next track is not urgent")
        try expect(!budget.reason.contains("urgent"), "no urgent suffix when analysed")
    }

    /// iOS kills an app over its background CPU limit, so nothing, urgency
    /// included, lifts the budget there.
    private static func testBackgroundIsPaced() throws {
        for seconds in [nil, 5.0] {
            var signals = snapshot(secondsUntilNextTransition: seconds)
            signals.isInBackground = true
            let budget = AnalysisResourcePolicy.budget(for: signals)
            try expect(budget.isPaced && budget.inferenceThreads == 1 && budget.maxConcurrentJobs == 1,
                       "background is one paced thread, got: \(budget.summaryLine)")
        }
        try expect(!AnalysisResourcePolicy.budget(for: snapshot()).isPaced, "the foreground is not paced")
    }

    /// Battery Saver and Background Analysis user preferences gate uncached
    /// background analysis cleanly without breaking foreground defaults.
    private static func testBatterySaverAndBackgroundModes() throws {
        let defaults = UserDefaults.standard
        let oldSaver = defaults.string(forKey: BatterySaverMode.key)
        let oldBg = defaults.string(forKey: BackgroundAnalysisMode.key)
        defer {
            if let oldSaver { defaults.set(oldSaver, forKey: BatterySaverMode.key) }
            else { defaults.removeObject(forKey: BatterySaverMode.key) }
            if let oldBg { defaults.set(oldBg, forKey: BackgroundAnalysisMode.key) }
            else { defaults.removeObject(forKey: BackgroundAnalysisMode.key) }
        }
        defaults.set(BatterySaverMode.on.rawValue, forKey: BatterySaverMode.key)
        try expect(AnalysisResourceGovernor.shared.isBatterySaverActive, "Battery Saver On must be active")
        try expect(!AnalysisResourceGovernor.shared.allowsUncachedAnalysis, "Battery Saver On defers uncached analysis")
        defaults.set(BatterySaverMode.off.rawValue, forKey: BatterySaverMode.key)
        try expect(!AnalysisResourceGovernor.shared.isBatterySaverActive, "Battery Saver Off must not be active")
        defaults.set(BackgroundAnalysisMode.cachedOnly.rawValue, forKey: BackgroundAnalysisMode.key)
        AnalysisResourceGovernor.shared.noteInBackground(true)
        AnalysisResourceGovernor.shared.reevaluate()
        try expect(!AnalysisResourceGovernor.shared.allowsUncachedAnalysis, "Cached Only blocks uncached background analysis")
        defaults.set(BackgroundAnalysisMode.paced.rawValue, forKey: BackgroundAnalysisMode.key)
        try expect(AnalysisResourceGovernor.shared.allowsUncachedAnalysis, "Paced allows uncached background analysis when thermal/power allows")
        AnalysisResourceGovernor.shared.noteInBackground(false)
        AnalysisResourceGovernor.shared.reevaluate()
    }

    /// The live governor under what playback really does: a buffer level that
    /// changes on every 0.25 s tick. The budget has to move while those ticks
    /// keep coming, not once they stop.
    private static func testAdaptsDuringPlayback() throws {
        let governor = AnalysisResourceGovernor.shared
        governor.start()
        governor.noteVideoActive(true)
        for tick in 0..<14 {
            governor.noteBufferHealth(bufferedFrames: 40_000 + UInt64(tick))
            Thread.sleep(forTimeInterval: 0.25)
        }
        try expect(governor.snapshot.isVideoActive, "a signal change is picked up while ticks keep arriving")
        try expect(governor.budget.inferenceThreads <= 2, "video lowers the budget mid-song, got: \(governor.budget.summaryLine)")

        // A tier changed in Settings reaches the running governor.
        governor.noteVideoActive(false)
        governor.noteUserThreadUpperBound(1)
        Thread.sleep(forTimeInterval: 2.5)
        try expect(governor.budget.inferenceThreads == 1, "the user's tier caps a running governor")
        governor.stop()
    }
}

private enum GovernorCheckFailure: Error {
    case failed(String)
}
