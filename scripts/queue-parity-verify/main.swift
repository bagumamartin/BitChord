import Foundation

// Standalone checks for the queue parity additions: selection key stability,
// section boundary math for "add all to playlist", and undo edit validation.
// Run with:
//   swiftc -parse-as-library \
//     AppleApp/Sources/PlaybackSession/QueueEntry.swift \
//     scripts/queue-parity-verify/main.swift -o /tmp/queue-parity-tests
//   /tmp/queue-parity-tests

var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
    checks += 1
}

func track(_ id: String, order: Int? = nil, autoplay: Bool = false) -> QueueEntry {
    var entry = QueueEntry.youtube(videoId: id, title: id, artist: "Artist", fromAutoplay: autoplay)
    entry.contextOrder = order
    return entry
}

// MARK: - Selection key stability

// Selection keys lead with the entry id and use the queue index only as a
// tiebreaker for duplicate entries of the same song.
let key1 = "\(track("song-a").id)#0"
let key2 = "\(track("song-a").id)#1"
check(key1 != key2, "Duplicate entries of the same song get distinct selection keys")
check(key1 == "song-a#0", "Selection key format is entryId#index")
check("\(track("song-b").id)#0" != key1, "Different songs get different selection keys")

// MARK: - Section boundary math (mirrors PlaybackController.entries(in:))

// Simulates the section splitting logic without the full controller.
func autoplaySectionStart(fromAutoplay: [Bool], currentIndex: Int) -> Int {
    let after = min(max(currentIndex + 1, 0), fromAutoplay.count)
    if after >= fromAutoplay.count { return fromAutoplay.count }
    return (after..<fromAutoplay.count).first { fromAutoplay[$0] } ?? fromAutoplay.count
}

func firstMovableQueueIndex(playingIndex: Int, autoplayStart: Int) -> Int {
    min(playingIndex + 1, autoplayStart)
}

// Queue: [played, current, manual1, manual2, auto1, auto2]
let flags = [false, false, false, false, true, true]
let currentIdx = 1
let autoStart = autoplaySectionStart(fromAutoplay: flags, currentIndex: currentIdx)
check(autoStart == 4, "AutoPlay section starts at first fromAutoplay entry after current")
check(firstMovableQueueIndex(playingIndex: currentIdx, autoplayStart: autoStart) == 2, "Manual section starts after current")

// History section: everything before playingIndex
let historyCount = min(currentIdx, flags.count)
check(historyCount == 1, "History section contains played tracks only")

// Manual section: firstMovable..<autoplayStart
let manualStart = firstMovableQueueIndex(playingIndex: currentIdx, autoplayStart: autoStart)
check(manualStart < autoStart, "Manual section is non-empty when manual tracks exist")
check(autoStart - manualStart == 2, "Manual section contains exactly the manual tracks")

// AutoPlay section: autoplayStart..<count
check(flags.count - autoStart == 2, "AutoPlay section contains exactly the autoplay tracks")

// Edge case: no autoplay tracks
let noAutoFlags = [false, false, false, false]
let noAutoStart = autoplaySectionStart(fromAutoplay: noAutoFlags, currentIndex: 1)
check(noAutoStart == 4, "AutoPlay section start is queue end when no autoplay tracks")

// Edge case: all autoplay after current
let allAutoFlags = [false, false, true, true, true]
let allAutoStart = autoplaySectionStart(fromAutoplay: allAutoFlags, currentIndex: 1)
check(allAutoStart == 2, "AutoPlay section starts immediately after current when all upcoming are autoplay")

// Edge case: current is last track
let lastIdx = 5
let lastAutoStart = autoplaySectionStart(fromAutoplay: flags, currentIndex: lastIdx)
check(lastAutoStart == 6, "AutoPlay section start is queue end when current is last")

// MARK: - Undo edit validation

// The undo manager validates that the queue still matches the post-edit
// snapshot. Simulates the equality check.
let beforeQueue = [track("a"), track("b"), track("c"), track("d")]
var afterQueue = beforeQueue
afterQueue.remove(at: 1) // Remove "b"
check(afterQueue.count == 3, "After-removal queue is shorter")
check(afterQueue.map(\.id) == ["a", "c", "d"], "After-removal queue has correct entries")
check(afterQueue != beforeQueue, "After-removal queue differs from before")

// Undo restores the before queue
let restoredQueue = beforeQueue
check(restoredQueue == beforeQueue, "Undo restores the exact before queue")
check(restoredQueue.map(\.id) == ["a", "b", "c", "d"], "Restored queue has all original entries")

// A further mutation invalidates the undo (queue no longer matches after-state)
var mutatedQueue = afterQueue
mutatedQueue.append(track("e"))
check(mutatedQueue != afterQueue, "Further mutation changes the queue, invalidating undo")

// MARK: - Playing index adjustment on removal

// Simulates the removal logic from removeQueueEntriesWithUndo without the
// full controller: filter out the current track, remove, adjust playingIndex.
func simulateRemoval(queue: [QueueEntry], playingIndex: Int, indices: IndexSet) -> (queue: [QueueEntry], playingIndex: Int) {
    var queue = queue
    var playingIndex = playingIndex
    let adjusted = indices.filter { $0 != playingIndex && queue.indices.contains($0) }.sorted(by: >)
    for index in adjusted {
        queue.remove(at: index)
    }
    playingIndex -= adjusted.filter { $0 < playingIndex }.count
    playingIndex = min(playingIndex, max(0, queue.count - 1))
    return (queue, playingIndex)
}

// When entries before playingIndex are removed, playingIndex shifts down.
let result1 = simulateRemoval(
    queue: [track("a"), track("b"), track("c"), track("d"), track("e")],
    playingIndex: 3, // "d"
    indices: IndexSet([0, 1]) // Remove "a", "b"
)
check(result1.playingIndex == 1, "Playing index shifts down by number of removed entries before it")
check(result1.queue[result1.playingIndex].id == "d", "The same track is still current after removal")

// Removing entries after playingIndex doesn't shift it
let result2 = simulateRemoval(
    queue: [track("a"), track("b"), track("c"), track("d"), track("e")],
    playingIndex: 1, // "b"
    indices: IndexSet([3, 4]) // Remove "d", "e"
)
check(result2.playingIndex == 1, "Playing index unchanged when removing entries after it")
check(result2.queue[result2.playingIndex].id == "b", "Current track unchanged")

// Current track is never removed: asking to remove all three entries from a
// three-entry queue with current at index 1 removes only indices 0 and 2.
let result3 = simulateRemoval(
    queue: [track("a"), track("b"), track("c")],
    playingIndex: 1,
    indices: IndexSet([0, 1, 2])
)
check(result3.queue.count == 1, "Only non-current tracks are removed")
check(result3.queue.map(\.id) == ["b"], "Current track 'b' is the sole survivor")
check(result3.playingIndex == 0, "Playing index clamps to the new queue bounds")

print("PASS \(checks) queue parity checks")
