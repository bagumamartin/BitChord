import Foundation

/// One accelerator analysis at a time, shared by overlapping requests for the
/// same file. Obsolete consumers release their interest instead of multiplying
/// expensive sessions. The last cancelled consumer cancels the work as well.
///
/// Concurrency and task priority come from `AnalysisResourceGovernor`, which
/// adapts the budget to thermal state, Low Power Mode, battery, and playback
/// pressure. Running jobs are never killed. Work for a transition that is
/// still far off is held by its caller while the governor pauses lookahead
/// (`PlaybackController.holdsEarlyAnalysis`), so it is delayed, not refused.
actor MusicAnalysisQueue {
    static let shared = MusicAnalysisQueue()
    private struct Flight {
        let id: UUID
        let task: Task<Bool, Never>
        var waiters: Set<UUID>
    }
    private var flights: [String: Flight] = [:]
    private var tail: Task<Void, Never>?
    var pendingCount: Int { flights.values.reduce(0) { $0 + $1.waiters.count } }

    func perform(key: String, operation: @escaping @Sendable () async -> Bool) async -> Bool {
        guard !Task.isCancelled else { return false }
        let budget = AnalysisResourceGovernor.shared.budget
        let waiter = UUID()
        let flight: Flight
        if var existing = flights[key] {
            existing.waiters.insert(waiter); flights[key] = existing
            flight = existing
        } else {
            // The governor's concurrency cap replaces the old hardcoded four:
            // two tracks per pair, with room for one replacement pair, scaled
            // down under thermal or power pressure.
            guard flights.count < budget.maxConcurrentJobs else { return false }
            let previous = tail
            let priority = budget.taskPriority.taskPriority
            let task = Task(priority: priority) {
                await previous?.value
                guard !Task.isCancelled else { return false }
                PerformanceSignposts.begin("AnalysisJob", key: key)
                defer { PerformanceSignposts.end("AnalysisJob", key: key) }
                return await operation()
            }
            flight = Flight(id: UUID(), task: task, waiters: [waiter])
            flights[key] = flight
            tail = Task { _ = await task.value }
        }
        return await withTaskCancellationHandler {
            let result = await flight.task.value
            release(key: key, id: flight.id, waiter: waiter, cancelled: false)
            return result && !Task.isCancelled
        } onCancel: {
            Task { await self.release(key: key, id: flight.id, waiter: waiter, cancelled: true) }
        }
    }

    private func release(key: String, id: UUID, waiter: UUID, cancelled: Bool) {
        guard var flight = flights[key], flight.id == id else { return }
        flight.waiters.remove(waiter)
        if flight.waiters.isEmpty {
            if cancelled { flight.task.cancel() }
            flights[key] = nil
        } else { flights[key] = flight }
    }

    func cancelAll() {
        flights.values.forEach { $0.task.cancel() }
        flights.removeAll()
        // Keep the tail barrier until the cancelled active session has
        // actually stopped; a new foreground request must not overlap it.
    }
}

/// Turns for the app's heavy, CPU-bound analyses: the transition planner,
/// Music Understanding, and version alignment (the video map and recording
/// identity checks).
///
/// Each is fine on its own. A track change used to start them together, and
/// side by side they put the process past a whole core for seconds at a time,
/// the burst a listener sees in Activity Monitor. None of them is waited on by
/// sound: a transition already has its safety overlap queued, and a video map
/// is built ahead of the toggle. Taking turns makes them a little later and
/// keeps the machine quiet. First come, first served; a job is never nested in
/// another, so a turn cannot wait on itself. A job that hangs loses its turn, or
/// nothing would be analysed again until the app is relaunched.
actor AnalysisTurns {
    static let shared = AnalysisTurns()
    /// The job that has the turn, and since when.
    private var holder: (id: UUID, since: Date)?
    private var waiting: [(id: UUID, turn: CheckedContinuation<Bool, Never>)] = []
    private var watch: Task<Void, Never>?
    /// Far longer than any analysis takes, a paced one in the background included.
    private static let longestTurn = 120.0
    /// Jobs somebody is watching a screen for, that have not asked yet.
    private var hurried: Set<UUID> = []

    /// True when the job holds the turn and has to give it back.
    private func acquire(_ id: UUID) async -> Bool {
        let isHurried = hurried.remove(id) != nil
        guard holder != nil else { holder = (id, Date()); return true }
        return await withCheckedContinuation { continuation in
            // Hurried (user-facing) jobs jump to the front of the queue so they
            // start the moment the single active turn finishes, instead of
            // running in parallel and stacking 200%+ CPU / 1 GB+ ML buffers.
            if isHurried {
                waiting.insert((id, continuation), at: 0)
            } else {
                waiting.append((id, continuation))
            }
            keepWatch()
        }
    }

    private func release() {
        guard !waiting.isEmpty else { holder = nil; return }
        let next = waiting.removeFirst()
        holder = (next.id, Date())
        next.turn.resume(returning: true)
    }

    /// Runs only while somebody waits.
    private func keepWatch() {
        guard watch == nil else { return }
        watch = Task {
            while !waiting.isEmpty {
                try? await Task.sleep(for: .seconds(5))
                guard let holder, !waiting.isEmpty, Date().timeIntervalSince(holder.since) > Self.longestTurn else { continue }
                NSLog("[BitChord] an analysis held its turn for over %.0f s; going on without it", Self.longestTurn)
                release()
            }
            watch = nil
        }
    }

    private func finished(_ id: UUID, held: Bool) {
        hurried.remove(id)
        // Not when the turn was taken away meanwhile.
        if held, holder?.id == id { release() }
    }

    /// Prioritizes a user-facing job to the front of the turn queue so it runs
    /// immediately next without overlapping the active heavy ML/CPU job.
    func hurry(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            let item = waiting.remove(at: index)
            waiting.insert(item, at: 0)
        } else {
            // A job given up before it asked leaves its name behind.
            if hurried.count > 32 { hurried.removeAll() }
            hurried.insert(id)
        }
    }

    /// Runs `job` once no other heavy analysis is running.
    static func take<T: Sendable>(id: UUID = UUID(), _ job: @Sendable () async throws -> T) async rethrows -> T {
        let held = await shared.acquire(id)
        do {
            let value = try await job()
            await shared.finished(id, held: held)
            return value
        } catch {
            await shared.finished(id, held: held)
            throw error
        }
    }
}
