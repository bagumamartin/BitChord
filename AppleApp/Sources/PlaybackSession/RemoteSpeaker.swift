/// Another device playing this device's queue. The queue and its commands stay
/// here, the engine is stopped, and the other device owns the clock.
@MainActor
protocol RemoteSpeaker: AnyObject {
    var speakerName: String { get }
    /// Whether what it plays is reported from here: to history, scrobblers and
    /// Replay. Another BitChord reports its own.
    var reportsHere: Bool { get }
    /// Where it is in the track, in seconds.
    var position: Double? { get }
    func load(_ entry: QueueEntry, at position: Double, autoplay: Bool)
    func togglePlayPause()
    func pause()
    func seek(to seconds: Double)
    func setVolume(_ level: Double)
}

extension CastManager: RemoteSpeaker {
    var speakerName: String { device?.name ?? "" }
    var reportsHere: Bool { true }
}

extension PlaybackController {
    /// The device playing in place of this one, or nil while this one plays.
    var remoteSpeaker: (any RemoteSpeaker)? {
        if CastManager.shared.isCasting { return CastManager.shared }
        return ConnectManager.shared.isControllingRemote ? ConnectManager.shared : nil
    }
}
