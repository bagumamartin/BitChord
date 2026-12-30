import Foundation

/// What the device holding the remote knows of the one that plays: its last
/// report, and what it was asked for since and has not answered yet.
struct ConnectRemote {
    enum Phase { case loading, playing, paused, ended }

    /// How long a report may still be about the time before a command.
    static let seekGrace = 2.0
    /// How long a track may take to start there before its reports are
    /// believed again, whatever they say.
    static let loadGrace = 12.0

    private(set) var state: ConnectState?
    private(set) var wantsPlay = false
    /// The track asked for, until a report names it.
    private(set) var awaiting: String?
    private var stateAt = 0.0
    private var askedAt = -Double.infinity
    private var askedPosition = 0.0
    private var playAskedAt = -Double.infinity
    /// The queue it has from here, as ids.
    private(set) var sent: [String] = []

    // MARK: Asking

    mutating func asked(for id: String, at position: Double, play: Bool, now: Double) {
        awaiting = id
        wantsPlay = play
        playAskedAt = now
        askedPosition = position
        askedAt = now
    }

    mutating func askedToPlay(_ play: Bool, now: Double) {
        // The clock stands at once, not when the answer comes.
        if !play, awaiting == nil { askedPosition = position(now: now); askedAt = now }
        wantsPlay = play
        playAskedAt = now
    }

    mutating func askedToSeek(to position: Double, now: Double) {
        askedPosition = position
        askedAt = now
    }

    mutating func sent(_ ids: [String]) { sent = ids }

    // MARK: Hearing

    /// Takes a report. False for one still about the track before the one asked
    /// for, which says nothing about now.
    mutating func heard(_ report: ConnectState, now: Double) -> Bool {
        if let awaiting {
            guard report.track?.id == awaiting || now - askedAt > Self.loadGrace else { return false }
            self.awaiting = nil
            askedAt = -.infinity
        }
        state = report
        stateAt = now
        if now - playAskedAt > Self.seekGrace || report.playing == wantsPlay { wantsPlay = report.active && report.playing }
        // A seek is answered by the first report near it.
        if abs(Double(report.positionMs) / 1000 - askedPosition) < 3 { askedAt = -.infinity }
        return true
    }

    // MARK: Reading

    func position(now: Double) -> Double {
        if awaiting != nil || now - askedAt < Self.seekGrace { return askedPosition }
        guard let state else { return askedPosition }
        var at = Double(state.positionMs) / 1000
        if state.playing, wantsPlay, state.buffering != true { at += max(0, now - stateAt) * (state.rate ?? 1) }
        return state.durationMs > 0 ? min(at, Double(state.durationMs) / 1000) : at
    }

    var duration: Double { awaiting == nil ? Double(state?.durationMs ?? 0) / 1000 : 0 }

    var phase: Phase {
        if awaiting != nil { return wantsPlay ? .loading : .paused }
        guard let state, state.active else { return .paused }
        if state.ended == true { return .ended }
        if !wantsPlay { return .paused }
        return state.buffering == true || !state.playing ? .loading : .playing
    }

    /// Whether what comes next there is really something else. A longer or
    /// shorter window of the same queue is not.
    static func upcomingChanged(theirs: [String], ours: [String]) -> Bool {
        let both = min(theirs.count, ours.count)
        if theirs.prefix(both) != ours.prefix(both) { return true }
        return theirs.count > ours.count ? ours.count < ConnectProtocol.queueAhead - 1 : false
    }
}
