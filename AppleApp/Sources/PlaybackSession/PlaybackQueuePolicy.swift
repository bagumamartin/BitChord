import Foundation

/// Queue transformations share one boundary: played rows stay put, manual rows
/// keep their slots, and recommendations remain a separate tail.
enum PlaybackQueuePolicy {
    enum HeroState { case inactive, playing, paused }

    /// Upstream's three upcoming queue tiers. Context rows come from the active
    /// album/playlist; user rows were explicitly queued by the listener.
    enum QueueTier: Equatable, Sendable { case user, context, autoplay }

    static func tier(of entry: QueueEntry) -> QueueTier {
        if entry.fromAutoplay { return .autoplay }
        return entry.contextOrder == nil ? .user : .context
    }

    /// Classify every upcoming row independently, as upstream's `splitQueue`
    /// does. A recommendation early in the timeline must not capture later
    /// user or context rows into the AutoPlay section.
    static func upcomingIndices(_ queue: [QueueEntry], after index: Int, tier: QueueTier) -> [Int] {
        queue.indices.filter { position in
            position > index && PlaybackQueuePolicy.tier(of: queue[position]) == tier
        }
    }

    /// Source-only section titles, matching upstream's `queue_from_*` labels.
    static func sourceTitle(for tier: QueueTier, context: String? = nil) -> String {
        switch tier {
        case .user:
            return String(localized: "From Queue")
        case .autoplay:
            return String(localized: "From AutoPlay")
        case .context:
            let name = context?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? String(localized: "From Queue") : String(localized: "From \(name)")
        }
    }

    static let autoplayRefillThreshold = 3
    /// How many recommendations the tail is topped up to.
    static let autoplayTarget = 8
    /// Upcoming rows nothing automatic may move: the listener can see them.
    static let committedRows = 2
    /// Rows after the committed queue that can be reconsidered by AutoMix.
    static let sequencingWindowRows = 10

    static func shouldRefillAutoplay(upcomingCount: Int) -> Bool {
        upcomingCount < autoplayRefillThreshold
    }

    static func heroState(
        origin: String?, listID: String, hasQueue: Bool, stopped: Bool, playingOrBuffering: Bool
    ) -> HeroState {
        guard origin == listID, hasQueue, !stopped else { return .inactive }
        return playingOrBuffering ? .playing : .paused
    }

    static func listIndices(_ queue: [QueueEntry], after index: Int) -> [Int] {
        upcomingIndices(queue, after: index, tier: .context)
    }

    /// The visible lead-in is fixed; only a bounded list window after it rolls.
    static func rollingListWindow(_ queue: [QueueEntry], after index: Int) -> [Int] {
        listIndices(queue, after: index)
            .filter { $0 > index + committedRows }
            .prefix(sequencingWindowRows)
            .map { $0 }
    }

    static func autoplayIndices(_ queue: [QueueEntry], after index: Int) -> [Int] {
        upcomingIndices(queue, after: index, tier: .autoplay)
    }

    /// A Shuffle hero picks a seed without losing the earlier list tracks. Row
    /// selections keep their selected index and the existing played prefix.
    static func startingWith(_ queue: [QueueEntry], seed: Int) -> [QueueEntry] {
        guard queue.indices.contains(seed) else { return queue }
        return [queue[seed]] + queue.enumerated().filter { $0.offset != seed }.map(\.element)
    }

    static func orderList(
        _ queue: [QueueEntry], after index: Int, automix: Bool, shuffle: Bool, scores: [Double]
    ) -> [QueueEntry] {
        let positions = listIndices(queue, after: index)
        let ordered: [Int]
        if automix {
            ordered = ranked(positions, scores: scores)
        } else if shuffle {
            ordered = positions.shuffled()
        } else {
            ordered = positions.sorted { (queue[$0].contextOrder ?? 0) < (queue[$1].contextOrder ?? 0) }
        }
        return replacing(queue, at: positions, with: ordered.map { queue[$0] })
    }

    static func ranked(_ positions: [Int], scores: [Double]) -> [Int] {
        positions.sorted {
            let left = scores.indices.contains($0) ? scores[$0] : 0
            let right = scores.indices.contains($1) ? scores[$1] : 0
            return left == right ? $0 < $1 : left > right
        }
    }

    static func replacing(_ queue: [QueueEntry], at positions: [Int], with entries: [QueueEntry]) -> [QueueEntry] {
        var result = queue
        for (position, entry) in zip(positions, entries) { result[position] = entry }
        return result
    }

    /// Reorder one row among the visible positions of a single queue tier.
    /// `destination` is the row's final position in `positions`, not a raw
    /// timeline index. Other tiers keep their slots and every row keeps its
    /// tier metadata, including a context row's `contextOrder`.
    static func reordered(
        _ queue: [QueueEntry], from: Int, to destination: Int, within positions: [Int]
    ) -> [QueueEntry]? {
        guard queue.indices.contains(from),
              positions == positions.sorted(),
              Set(positions).count == positions.count,
              positions.allSatisfy({ queue.indices.contains($0) }),
              let fromPosition = positions.firstIndex(of: from),
              positions.indices.contains(destination),
              fromPosition != destination
        else { return nil }
        let rowTier = tier(of: queue[from])
        guard positions.allSatisfy({ tier(of: queue[$0]) == rowTier }) else { return nil }

        var entries = positions.map { queue[$0] }
        let entry = entries.remove(at: fromPosition)
        entries.insert(entry, at: destination)
        var result = queue
        for (position, entry) in zip(positions, entries) { result[position] = entry }
        return result
    }

    /// Room left in the recommendation tail before it reaches [autoplayTarget].
    static func fillRoom(_ queue: [QueueEntry], after index: Int) -> Int {
        autoplayTarget - autoplayIndices(queue, after: index).count
    }

    /// A fill's only effect on the queue: new entries appended. Nothing already
    /// queued is removed, moved or replaced, and nothing is queued twice.
    static func appendingFill(_ queue: [QueueEntry], extras: [QueueEntry]) -> [QueueEntry] {
        var known = Set(queue.map(\.id))
        return queue + extras.filter { known.insert($0.id).inserted }
    }

    static func score(transitionFit: Double?, affinity: Double, playedAt: Double?, now: Double) -> Double {
        let recent = (playedAt ?? 0) > now - 14 * 24 * 60 * 60 * 1000
        let novelty = playedAt == nil ? 1.0 : (recent ? 0.0 : 0.65)
        return (transitionFit ?? 0.5) * 0.60 + affinity * 0.25 + novelty * 0.15 - (recent ? 0.25 : 0)
    }
}

enum QueuePlaybackDeckScrollAction: Equatable {
    case hide, reveal
}

/// Direct-finger travel for the phone queue's lower deck. Reversing direction
/// starts a fresh 20 pt measurement, so a small counter-scroll reveals the deck
/// without first returning to the gesture's original start point.
struct QueuePlaybackDeckScrollTracker {
    static let slop = 20.0
    private var travel = 0.0
    private var previousTranslation = 0.0
    private var direction = 0

    mutating func reset() {
        travel = 0
        previousTranslation = 0
        direction = 0
    }

    mutating func update(translation: Double) -> QueuePlaybackDeckScrollAction? {
        let delta = translation - previousTranslation
        previousTranslation = translation
        guard delta != 0 else { return nil }
        let nextDirection = delta > 0 ? 1 : -1
        if direction != 0, direction != nextDirection { travel = 0 }
        direction = nextDirection
        travel += delta
        if travel <= -Self.slop {
            travel = 0
            direction = 0
            return .hide
        }
        if travel >= Self.slop {
            travel = 0
            direction = 0
            return .reveal
        }
        return nil
    }
}

enum QueuePlaybackDeckPolicy {
    static func isVisible(
        queueOpen: Bool,
        controlsOpen: Bool,
        selectionActive: Bool,
        collapsible: Bool
    ) -> Bool {
        guard queueOpen, collapsible else { return true }
        return controlsOpen && !selectionActive
    }
}

/// Derived sorting does not change this context. A user queue edit, selection,
/// repeat policy or account change invalidates a recommendation response.
struct AutoplayRefreshState {
    struct Context: Equatable {
        let source: String
        let index: Int
        let playbackGeneration: UInt64
        let queueEditRevision: UInt64
        let sessionGeneration: Int64
    }
    struct Request: Equatable {
        let context: Context
        let serial: UInt64
    }
    private var latest: Request?
    private var serial: UInt64 = 0

    mutating func begin(_ context: Context, force: Bool = false) -> Request? {
        guard force || latest?.context != context else { return nil }
        serial &+= 1
        let request = Request(context: context, serial: serial)
        latest = request
        return request
    }

    func accepts(_ request: Request, current: Context) -> Bool {
        latest == request && request.context == current
    }

    /// A reply that landed while the context moved — usually the first song of a
    /// session, whose load is still settling when the recommendations arrive —
    /// is asked for again, but only while it is still the newest request and at
    /// most `maxRetries` times. Without this, a session started from one song
    /// never filled: nothing else asks until the queue is already empty.
    static let maxRetries = 3
    private var retries = 0

    mutating func shouldRetry(_ request: Request) -> Bool {
        guard latest == request, retries < Self.maxRetries else { return false }
        retries += 1
        return true
    }

    /// A fill landed, so the next miss starts a fresh retry budget.
    mutating func noteFilled() {
        retries = 0
    }

    mutating func invalidate() {
        serial &+= 1
        latest = nil
        retries = 0
    }
}
