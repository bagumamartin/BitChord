import Foundation
import BitChordShared
#if os(iOS)
import UIKit
#endif

// Adaptive analysis resource scheduling: wires the AnalysisResourceGovernor
// into the playback controller. The governor observes system signals (thermal,
// Low Power Mode, battery) itself; this extension feeds it the playback-side
// signals (video active, buffer health, transition urgency) and propagates
// budget changes to the native engine's inference-thread cap.
//
extension PlaybackController {

    /// Starts the analysis resource governor and wires budget changes through
    /// to the native engine's inference-thread cap. Call once from the app's
    /// launch task. The governor also auto-starts on first `budget` access, so
    /// this is only needed to set up the engine-cap propagation callback.
    func startAnalysisGovernor() {
        let governor = AnalysisResourceGovernor.shared
        governor.noteUserThreadUpperBound(automixInferenceThreads)
        governor.onBudgetChange = { [weak self] budget in
            guard let self else { return }
            // Clamp the native inference thread count to the governor's budget.
            // The user's tier remains an upper bound on the native side
            // (enforced in native-core: min(cap, tier.inference_threads())).
            Task { @MainActor in
                self.engine.setAutomixThreadCap(threads: UInt32(budget.inferenceThreads))
                self.engine.setAnalysisPaced(paced: budget.isPaced)
            }
        }
        governor.start()
        // Push the initial budget to the engine immediately.
        engine.setAutomixThreadCap(threads: UInt32(governor.budget.inferenceThreads))
    }

    /// Feeds the current playback state to the analysis governor. Called from
    /// the position timer (every 0.25 s); the governor coalesces re-evaluation
    /// so frequent feeds collapse into one recomputation.
    func feedAnalysisGovernor() {
        let governor = AnalysisResourceGovernor.shared
        resumeLyricsAfterBatterySaver()

        // Video active: the current entry is a video and the session's video
        // toggle is on. Conservative — a false negative just means the governor
        // does not see the video pressure signal for this tick.
        let videoActive = current?.isVideo == true
            && PlatformSettings.shared.getBoolean(key: "show_music_videos", default: false)
        governor.noteVideoActive(videoActive)

        // Buffer health from the engine's output health snapshot.
        governor.noteBufferHealth(bufferedFrames: outputHealth.bufferedFrames)

        // Transition urgency: seconds until the next planned transition, and
        // whether it has already been analysed.
        let secondsUntil: Double?
        if let plan = pendingAutomixPlan, duration > 0 {
            let cue = plan.cueSeconds > 0 ? plan.cueSeconds : duration
            secondsUntil = max(0, cue - position)
        } else {
            secondsUntil = nil
        }
        // The safety overlap is queued before anything is analysed. Once the
        // plan in hand is any other, both files behind it have been read.
        let nextAnalysed = pendingAutomixPlan.map { !$0.reason.hasPrefix("safety:") } ?? false
        governor.noteTransitionUrgency(
            secondsUntilTransition: secondsUntil,
            isNextTrackAnalysed: nextAnalysed
        )
    }

    /// Whether analysis that is not needed yet should wait: the device is hot
    /// or in Low Power Mode, and has cooler minutes to do it in. Not when
    /// Battery Saver was turned off by hand, short of a device about to shut
    /// down from heat.
    nonisolated static var holdsEarlyAnalysis: Bool {
        let governor = AnalysisResourceGovernor.shared
        guard governor.budget.allowSpeculativeLookahead == 0 else { return false }
        let now = governor.snapshot
        return BatterySaverMode.current != .off || now.isInBackground || now.thermalState == .critical
    }

    /// One-line summary of the current analysis budget for the diagnostics
    /// sheet, e.g. "Efficient · Low Power Mode · 1 thread".
    var analysisBudgetSummary: String {
        AnalysisResourceGovernor.shared.budget.summaryLine
    }
}
