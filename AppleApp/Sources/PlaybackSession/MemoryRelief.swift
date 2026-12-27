import Darwin
import Foundation

/// Tidies up after a burst of work.
///
/// A page load or a track change leaves tens of megabytes of finished work in
/// the shared module's own heap, which it only collects when more work arrives.
/// The system allocator is asked too; recent systems return large blocks by
/// themselves and ignore it. Debounced: several bursts ending together cost
/// one pass.
enum MemoryRelief {
    private static let queue = DispatchQueue(label: "bitchord.memory-relief", qos: .utility)
    nonisolated(unsafe) private static var pending: DispatchWorkItem?
    nonisolated(unsafe) private static var later: DispatchWorkItem?
    nonisolated(unsafe) private static var last = Date.distantPast
    /// Debounce spacing between heap relief passes; short enough to reclaim
    /// model workspaces promptly after transitions without thrashing.
    private static let spacing: TimeInterval = 15

    /// Tidies the shared module's heap; set once at launch.
    nonisolated(unsafe) static var tidyShared: (@Sendable () -> Void)?

    static func soon(after seconds: Double = 3) {
        queue.async {
            pending?.cancel()
            let seconds = max(seconds, spacing - Date().timeIntervalSince(last))
            let work = DispatchWorkItem {
                last = Date()
                tidyShared?()
                _ = malloc_zone_pressure_relief(nil, 0)
            }
            pending = work
            queue.asyncAfter(deadline: .now() + seconds, execute: work)
            // Again once the analysis models have been let go, which they are
            // fifteen seconds after their last use.
            later?.cancel()
            let sweep = DispatchWorkItem { _ = malloc_zone_pressure_relief(nil, 0) }
            later = sweep
            queue.asyncAfter(deadline: .now() + seconds + 17, execute: sweep)
        }
    }
}

