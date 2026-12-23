import Foundation

/// The CASTV2 conversation with one receiver: launch its media app, load
/// tracks, follow what it says it is doing.
///
/// No network and no UI here. It talks through `CastSessionTransport`, which
/// `CastConnection` implements and the checks fake. Everything runs on one
/// thread, the main one in the app: `CastConnection` delivers there.
protocol CastSessionTransport: AnyObject {
    func send(_ message: CastMessage)
    func close()
    var onMessage: ((CastMessage) -> Void)? { get set }
    var onClose: ((Error?) -> Void)? { get set }
}

final class CastSession {
    enum Event {
        /// The media app is up and takes tracks.
        case ready
        /// Play state, position, duration or volume moved.
        case status
        /// The loaded track played to its end. Once per track.
        case finished
        /// The receiver would not or could not play the loaded track.
        case trackFailed
        /// The session is over: the receiver refused it, was handed to
        /// somebody else, or the connection went.
        case closed(Error?)
    }

    enum PlayState { case loading, playing, paused, ended }

    /// Names this sender to the receiver, which routes answers by it. The
    /// connection's heartbeat has to use the same one.
    let sourceId: String
    var onEvent: ((Event) -> Void)?

    private(set) var isReady = false
    private(set) var playState: PlayState = .ended
    private(set) var durationSeconds: Double = 0
    /// The receiver's own volume, 0...1.
    private(set) var volume: Float = 1

    private var transport: CastSessionTransport?
    private var transportId: String?
    private var appSessionId: String?
    private var mediaSessionId: Int?
    private var nextRequestId = 1
    /// The LOAD nothing has answered yet. Until it is, a status is about the
    /// track before.
    private var pendingLoad: Int?
    /// The media session a pending load replaces.
    private var replacedMediaSession: Int?
    /// The media session whose end has been reported, so that asking for the
    /// status again does not end it twice.
    private var endedMediaSession: Int?

    /// Where the receiver was, and when it said so.
    private var reportedPosition: Double = 0
    private var reportedAt = Date.distantPast
    /// A seek is answered a moment after it is asked; until then the
    /// receiver's clock still reads the old place.
    private var pendingSeek: (request: Int, until: Date)?
    private static let seekGrace: TimeInterval = 3

    init(sourceId: String) { self.sourceId = sourceId }

    /// The playhead now, carried on from the last report while it plays.
    var position: Double {
        guard playState == .playing else { return reportedPosition }
        let now = reportedPosition + Date().timeIntervalSince(reportedAt)
        return durationSeconds > 0 ? min(now, durationSeconds) : now
    }

    // MARK: Commands

    func open(over transport: CastSessionTransport) {
        self.transport = transport
        transport.onMessage = { [weak self] in self?.receive($0) }
        transport.onClose = { [weak self] in self?.end($0) }
        connect(to: CastDestination.receiver)
        toReceiver(CastReceiverPayload(type: "LAUNCH", requestId: request(),
                                       appId: castDefaultMediaReceiverAppId, volume: nil, status: nil))
    }

    /// Ends the session and stops the receiver's app, so the TV is not left on
    /// a casting screen with nothing driving it. Reports nothing: the caller
    /// is the one who ended it.
    func close() {
        guard let transport else { return }
        onEvent = nil
        if let appSessionId {
            var stop = CastReceiverPayload(type: "STOP", requestId: request(), appId: nil, volume: nil, status: nil)
            stop.sessionId = appSessionId
            toReceiver(stop)
        }
        if let transportId { send(CastConnectionPayload(type: "CLOSE", reason: nil), CastNamespace.connection, transportId) }
        send(CastConnectionPayload(type: "CLOSE", reason: nil), CastNamespace.connection, CastDestination.receiver)
        self.transport = nil
        isReady = false
        transport.close()
    }

    func load(url: String, contentType: String, live: Bool, title: String, artist: String?, album: String?,
              artwork: String?, duration: Double?, at position: Double, autoplay: Bool) {
        guard let transportId else { return }
        let id = request()
        pendingLoad = id
        replacedMediaSession = mediaSessionId
        pendingSeek = nil
        playState = .loading
        reportedPosition = position
        durationSeconds = duration ?? 0
        var load = CastMediaPayload(
            type: "LOAD", requestId: id, mediaSessionId: nil,
            media: CastMediaInfo(
                contentId: url, contentType: contentType, streamType: live ? "LIVE" : "BUFFERED",
                metadata: CastMediaMetadata(metadataType: 3, title: title, artist: artist, albumName: album,
                                            images: artwork.map { [CastImage(url: $0)] }),
                duration: duration),
            autoplay: autoplay, currentTime: position, status: nil, volume: nil)
        load.sessionId = appSessionId
        send(load, CastNamespace.media, transportId)
    }

    func play() { media("PLAY") }
    func pause() { media("PAUSE") }
    func refresh() { media("GET_STATUS") }

    func seek(to seconds: Double) {
        reportedPosition = seconds
        reportedAt = Date()
        let id = media("SEEK", at: seconds)
        pendingSeek = id.map { ($0, Date().addingTimeInterval(Self.seekGrace)) }
    }

    func setVolume(_ level: Float) {
        volume = min(max(level, 0), 1)
        toReceiver(CastReceiverPayload(type: "SET_VOLUME", requestId: request(), appId: nil,
                                       volume: CastVolume(level: volume, muted: nil), status: nil))
    }

    // MARK: Answers

    private func receive(_ message: CastMessage) {
        switch message.namespace {
        case CastNamespace.connection:
            let closed = CastJSON.decode(CastConnectionPayload.self, from: message.payloadUtf8)?.type == "CLOSE"
            if closed, message.sourceId == transportId || message.sourceId == CastDestination.receiver { end(nil) }
        case CastNamespace.receiver:
            guard let payload = CastJSON.decode(CastReceiverPayload.self, from: message.payloadUtf8) else { return }
            if payload.type == "LAUNCH_ERROR" { end(CastConnectionError.refused) }
            if payload.type == "RECEIVER_STATUS", let status = payload.status { receiverMoved(status) }
        case CastNamespace.media:
            guard let payload = CastJSON.decode(CastMediaPayload.self, from: message.payloadUtf8) else { return }
            mediaMoved(payload)
        default:
            break
        }
    }

    private func receiverMoved(_ status: CastReceiverStatus) {
        if let level = status.volume?.level { volume = level }
        let app = status.applications?.first { $0.appId == castDefaultMediaReceiverAppId }
        guard let app, let id = app.transportId else {
            // Before the launch lands this is the receiver describing what it
            // was showing. After it, the app is gone: somebody took the
            // receiver over, or stopped it from its own remote.
            if isReady { end(nil) } else { onEvent?(.status) }
            return
        }
        if isReady, id != transportId { end(nil); return }
        appSessionId = app.sessionId
        guard !isReady else { onEvent?(.status); return }
        transportId = id
        isReady = true
        connect(to: id)
        onEvent?(.ready)
    }

    private func mediaMoved(_ payload: CastMediaPayload) {
        switch payload.type {
        case "LOAD_FAILED", "LOAD_CANCELLED", "INVALID_REQUEST", "INVALID_PLAYER_STATE":
            // Only the load on its way matters. A seek or pause that arrived
            // between two tracks is refused too, and means nothing.
            guard let pendingLoad, payload.requestId == pendingLoad, payload.type != "LOAD_CANCELLED" else { return }
            self.pendingLoad = nil
            playState = .ended
            onEvent?(.trackFailed)
        case "MEDIA_STATUS":
            guard let status = payload.status?.first, let id = status.mediaSessionId else { return }
            if pendingLoad != nil {
                // Each load gets a media session of its own; the ones before it
                // still report that they were cut short.
                let cutShort = [CastIdleReason.interrupted, CastIdleReason.cancelled].contains(status.idleReason)
                guard id != replacedMediaSession, !cutShort else { return }
                pendingLoad = nil
            } else if let current = mediaSessionId, id < current {
                return
            }
            mediaSessionId = id
            apply(status, answering: payload.requestId)
        default:
            break
        }
    }

    private func apply(_ status: CastMediaStatus, answering id: Int?) {
        if let duration = status.media?.duration, duration > 0 { durationSeconds = duration }
        if let seek = pendingSeek, id == seek.request || Date() > seek.until { pendingSeek = nil }
        if pendingSeek == nil {
            // Before the state changes, so a status without a position holds
            // the playhead where it had got to.
            reportedPosition = status.currentTime ?? position
            reportedAt = Date()
        }
        switch status.playerState {
        case CastPlayerState.playing: playState = .playing
        case CastPlayerState.paused: playState = .paused
        case CastPlayerState.idle:
            guard let reason = status.idleReason else { playState = .loading; break }
            playState = .ended
            guard endedMediaSession != mediaSessionId else { return }
            endedMediaSession = mediaSessionId
            // A stop or an interruption is not a natural end: the queue stays.
            if reason == CastIdleReason.finished { onEvent?(.finished); return }
            if reason == CastIdleReason.error { onEvent?(.trackFailed); return }
        default: playState = .loading
        }
        onEvent?(.status)
    }

    private func end(_ error: Error?) {
        guard let transport else { return }
        self.transport = nil
        isReady = false
        transport.close()
        onEvent?(.closed(error))
    }

    // MARK: Sending

    private func request() -> Int {
        defer { nextRequestId += 1 }
        return nextRequestId
    }

    private func connect(to destination: String) {
        send(CastConnectionPayload(type: "CONNECT", reason: nil), CastNamespace.connection, destination)
    }

    private func toReceiver(_ payload: CastReceiverPayload) {
        send(payload, CastNamespace.receiver, CastDestination.receiver)
    }

    @discardableResult
    private func media(_ type: String, at seconds: Double? = nil) -> Int? {
        guard let transportId, let mediaSessionId, pendingLoad == nil else { return nil }
        let id = request()
        send(CastMediaPayload(type: type, requestId: id, mediaSessionId: mediaSessionId, media: nil, autoplay: nil,
                              currentTime: seconds, status: nil, volume: nil),
             CastNamespace.media, transportId)
        return id
    }

    private func send<T: Encodable>(_ payload: T, _ namespace: String, _ destination: String) {
        transport?.send(CastMessage(sourceId: sourceId, destinationId: destination, namespace: namespace,
                                    payloadType: .string, payloadUtf8: CastJSON.encode(payload)))
    }
}
