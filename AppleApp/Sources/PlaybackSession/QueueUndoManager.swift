import Foundation
import Observation

/// A single undoable queue edit. Captures enough state to restore the queue
/// to exactly what it was before a removal, without touching the decoder or
/// playback position of the current track (unless the current track itself
/// was removed).
struct QueueUndoEdit: Sendable {
    /// Unique token the UI passes back to `undoQueueEdit(token:)`.
    let token: String
    /// The queue as it was before the edit.
    let beforeQueue: [QueueEntry]
    /// The playing index before the edit.
    let beforePlayingIndex: Int
    /// The playback position before the edit, restored only when the current
    /// track was among the removed rows.
    let beforePosition: Double
    /// Whether the currently-playing track was removed by this edit.
    let removedCurrent: Bool
    /// The queue as it stands after the edit; the undo is only valid while
    /// the live queue still matches this (no further edits have happened).
    let afterQueue: [QueueEntry]
    /// The playing index after the edit.
    let afterPlayingIndex: Int
    /// Wall-clock expiry; upstream uses ~4.5 s for the snackbar window.
    let expiresAt: Date
    /// Human-readable description, e.g. "Removed 3 songs".
    let message: String
    /// The edit also stopped the list behind the queue; undoing lets it roll on.
    var stoppedContext = false
}

/// Process-local, latest-only undo state for queue removals. Mirrors
/// upstream's `QueueScreenUndo` + the `QueueUndoEdit` held by
/// `PlaybackService`: one edit at a time, invalidated by any further queue
/// mutation, route change, or the passage of time.
@MainActor
@Observable
final class QueueUndoManager {
    /// The notice currently shown to the user, if any.
    private(set) var notice: QueueUndoNotice?
    /// The pending edit, if still valid.
    private(set) var pendingEdit: QueueUndoEdit?

    private var expiryTask: Task<Void, Never>?

    /// How long the undo stays offerable. Upstream uses 4.5 s.
    static let undoWindow: TimeInterval = 4.5
    /// Longer for a cleared queue: it goes on one press, without asking.
    static let clearUndoWindow: TimeInterval = 8

    struct QueueUndoNotice: Sendable, Equatable {
        let token: String
        let message: String
    }

    /// Records an edit and publishes the notice. Any prior edit is dropped.
    func record(_ edit: QueueUndoEdit) {
        invalidate()
        pendingEdit = edit
        notice = QueueUndoNotice(token: edit.token, message: edit.message)
        expiryTask = Task { [weak self] in
            let remaining = edit.expiresAt.timeIntervalSinceNow
            guard remaining > 0 else { return }
            try? await Task.sleep(for: .seconds(remaining))
            guard let self, self.pendingEdit?.token == edit.token else { return }
            self.invalidate()
        }
    }

    /// Attempts to consume the pending edit for `token`. Returns the edit if
    /// it is still valid (not expired, queue unchanged since), nil otherwise.
    func consume(token: String, currentQueue: [QueueEntry], currentPlayingIndex: Int) -> QueueUndoEdit? {
        guard let edit = pendingEdit, edit.token == token else { return nil }
        guard Date() < edit.expiresAt else {
            invalidate()
            return nil
        }
        // The queue must still be exactly what the edit left behind; any
        // further mutation invalidates the inverse.
        guard currentQueue == edit.afterQueue, currentPlayingIndex == edit.afterPlayingIndex else {
            invalidate()
            return nil
        }
        invalidate()
        return edit
    }

    /// Drops the pending edit and clears the notice. Called on any queue
    /// mutation that is not itself the undo.
    func invalidate() {
        expiryTask?.cancel()
        expiryTask = nil
        pendingEdit = nil
        notice = nil
    }
}
