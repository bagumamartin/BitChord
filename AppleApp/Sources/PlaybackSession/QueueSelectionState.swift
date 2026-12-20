import Foundation
import Observation

/// Multi-selection state for the queue, owned by the player rather than lazy
/// rows so scrolling never disposes the selection. Mirrors upstream's
/// `QueueSelectionState`: keys are stable entry identities, not positions, so
/// a reorder or removal elsewhere in the queue cannot silently retarget a
/// selected row.
@MainActor
@Observable
final class QueueSelectionState {
    /// Whether selection mode is active. When active, rows show checkboxes
    /// and tapping toggles selection instead of playing.
    private(set) var active = false
    /// True while a bulk action is in flight; blocks further toggles.
    var busy = false
    /// Monotonic counter bumped on every start/clear, so an async bulk action
    /// can tell whether the selection it started with is still the live one.
    private(set) var generation = 0

    private var keys: Set<String> = []

    func start() {
        generation &+= 1
        active = true
        busy = false
        keys = []
    }

    func isSelected(key: String) -> Bool {
        keys.contains(key)
    }

    func selectedKeys(in rows: [String]) -> [String] {
        rows.filter { keys.contains($0) }
    }

    func toggle(key: String) {
        if busy { return }
        if keys.contains(key) {
            keys.remove(key)
        } else {
            keys.insert(key)
        }
    }

    func selectAll(keys allKeys: [String]) {
        if busy { return }
        keys = Set(allKeys)
    }

    /// Drops selected keys that no longer exist in the queue, so a row removed
    /// by another path (a swipe, a track ending) cannot leave a phantom
    /// selection that a bulk action would try to act on.
    func retain(validKeys: Set<String>) {
        keys = keys.intersection(validKeys)
    }

    var selectedCount: Int { keys.count }

    func clear() {
        generation &+= 1
        active = false
        busy = false
        keys = []
    }
}

/// A stable identity for one queue row, used as the selection key. Two rows
/// can share a song id (a queue restored twice, an add replayed), so the key
/// includes the queue index — but the index is only the tiebreaker, never the
/// identity: the entry id leads.
struct QueueRowSelectionKey: Hashable, Sendable {
    let entryId: String
    let queueIndex: Int

    var stringValue: String { "\(entryId)#\(queueIndex)" }
}
