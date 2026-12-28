import Foundation

/// Work that is given up when it takes too long, whether or not it notices.
///
/// A task group waits for all of its children, so a job that hangs, one of
/// Apple's analysis sessions say, hangs whoever set it a limit in one. Here the
/// caller goes on and the job is left to itself.
enum Deadline {
    /// The job's answer, or nil when `seconds` were over first or the caller was
    /// cancelled.
    static func run<T: Sendable>(_ seconds: Double, _ job: @escaping @Sendable () async -> T) async -> T? {
        let answer = Answer<T>()
        let work = Task { await answer.give(await job()) }
        let clock = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { await answer.give(nil) }
        }
        let value = await withTaskCancellationHandler {
            await answer.value()
        } onCancel: {
            Task { await answer.give(nil) }
        }
        clock.cancel()
        if value == nil { work.cancel() }
        return value
    }

    private actor Answer<T: Sendable> {
        private var given: T??
        private var waiting: CheckedContinuation<T?, Never>?

        func give(_ value: T?) {
            guard given == nil else { return }
            given = .some(value)
            waiting?.resume(returning: value)
            waiting = nil
        }

        func value() async -> T? {
            if let given { return given }
            return await withCheckedContinuation { waiting = $0 }
        }
    }
}
