import AVFoundation
import Foundation
import Network
import Observation

/// Plays this device's queue on a Cast receiver.
///
/// The queue stays here: every row, reorder and autoplay refill reads the
/// player as before, and its engine is stopped while the receiver is the
/// speaker. The receiver owns the clock: position, duration and play state are
/// read from it into the player, so the app, the lock screen and the widget
/// show what is actually sounding. Choosing another track loads it there, and
/// a track ending there moves the queue on.
///
/// The player's half is `PlaybackController+Cast.swift`.
@MainActor
@Observable
final class CastManager {
    static let shared = CastManager()

    private(set) var devices: [CastDevice] = []
    /// The receiver being connected to, or playing.
    private(set) var device: CastDevice?
    private(set) var isCasting = false
    var error: String?
    var isConnecting: Bool { device != nil && !isCasting }

    @ObservationIgnored private weak var controller: PlaybackController?
    @ObservationIgnored private var browser: CastBrowser?
    @ObservationIgnored private var connection: CastConnection?
    @ObservationIgnored private var session: CastSession?
    @ObservationIgnored private var server: CastHTTPServer?
    @ObservationIgnored private var serverPort: UInt16 = 0
    @ObservationIgnored private var connectTimeout: Task<Void, Never>?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var ticks = 0
    /// The next track, resolved ahead so that it starts without the wait.
    @ObservationIgnored private var upcoming: (id: String, task: Task<Source, Error>)?
    /// Files made for the receiver: the one it plays and the one before it.
    @ObservationIgnored private var copies: [URL] = []
    /// Pause was asked for before the track had reached the receiver.
    @ObservationIgnored private var pauseWhenLoaded = false
    /// Set while the receiver's volume is written into the player's.
    @ObservationIgnored private var followingVolume = false
    /// What this device plays at, put back when the music returns to it.
    @ObservationIgnored private var localVolume: Double = 1
    @ObservationIgnored private let keepAlive = CastKeepAlive()

    private init() {}

    func attach(controller: PlaybackController) { self.controller = controller }

    /// Where the receiver is in the track; nil when nothing is casting.
    var position: Double? { isCasting ? session?.position : nil }

    // MARK: Finding receivers

    /// Look for receivers for as long as somebody is looking at the list.
    func startBrowsing() {
        guard browser == nil else { return }
        let browser = CastBrowser()
        browser.onDevicesChanged = { [weak self] found in
            Task { @MainActor in if self?.browser != nil { self?.devices = found } }
        }
        browser.start()
        self.browser = browser
    }

    func stopBrowsing() {
        browser?.stop()
        browser = nil
    }

    // MARK: Connecting

    func connect(to device: CastDevice) {
        if self.device != nil { disconnect(resumeHere: false) }
        error = nil
        self.device = device
        let id = "sender-" + UUID().uuidString.prefix(8)
        let connection = CastConnection(to: device.endpoint, sourceId: id)
        let session = CastSession(sourceId: id)
        session.onEvent = { [weak self, weak session] event in
            MainActor.assumeIsolated {
                guard let self, let session, session === self.session else { return }
                self.handle(event)
            }
        }
        self.connection = connection
        self.session = session
        connection.start()
        session.open(over: connection)
        connectTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            self?.handle(.closed(CastConnectionError.timedOut))
        }
    }

    /// Bring the music back. `resumeHere` is the listener choosing this
    /// device, which plays on from where the receiver was; a receiver that
    /// went away by itself leaves the player paused there instead.
    func disconnect(resumeHere: Bool) {
        let at = position ?? 0
        let playing = session?.playState == .playing || session?.playState == .loading
        let wasCasting = isCasting
        tearDown()
        guard wasCasting, let controller else { return }
        setVolume(localVolume, on: controller)
        controller.returnFromReceiver(at: at, playing: resumeHere && playing)
    }

    private func tearDown() {
        connectTimeout?.cancel()
        loading?.cancel()
        upcoming?.task.cancel()
        upcoming = nil
        timer?.invalidate()
        timer = nil
        isCasting = false
        device = nil
        session?.close()
        session = nil
        connection = nil
        server?.stop()
        server = nil
        keepAlive.stop()
        copies = []
        CastMediaFormat.removeCopies()
    }

    private func handle(_ event: CastSession.Event) {
        guard let controller, let session else { return }
        switch event {
        case .ready:
            connectTimeout?.cancel()
            // Music playing on a connected device comes back here first.
            if ConnectManager.shared.isControllingRemote { ConnectManager.shared.takeBackPlayback(controller: controller) }
            // The engine is quieted while its own commands still reach it, so
            // the two are never both heard.
            let (at, playing) = controller.handOverToReceiver()
            localVolume = controller.volume
            isCasting = true
            keepAlive.start()
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            setVolume(Double(session.volume), on: controller)
            if let entry = controller.current { load(entry, at: at, autoplay: playing) }
        case .status:
            guard isCasting else { return }
            if pauseWhenLoaded, loading == nil, session.playState == .playing {
                pauseWhenLoaded = false
                session.pause()
            }
            if abs(controller.volume - Double(session.volume)) > 0.005 { setVolume(Double(session.volume), on: controller) }
            controller.followReceiver(session, loading: loading != nil)
        case .finished:
            // With another track on its way, this one's end decides nothing.
            guard loading == nil else { return }
            controller.receiverFinishedTrack()
        case .trackFailed:
            guard loading == nil else { return }
            controller.receiverRefusedTrack()
        case .closed(let reason):
            let name = device?.name ?? ""
            let connected = isCasting
            disconnect(resumeHere: false)
            if !connected {
                error = String(localized: "Couldn’t connect to \(name).")
            } else if reason != nil {
                error = String(localized: "The connection to \(name) was lost.")
            }
        }
    }

    private func setVolume(_ level: Double, on controller: PlaybackController) {
        followingVolume = true
        controller.volume = level
        followingVolume = false
    }

    private func tick() {
        guard isCasting, let session, let controller else { return }
        controller.followReceiver(session, loading: loading != nil)
        ticks += 1
        // The receiver reports changes by itself. This only keeps a long
        // track's clock from drifting.
        if ticks % 20 == 0 { session.refresh() }
        if ticks % 4 == 0 { keepAlive.resume() }
    }

    // MARK: The player's commands

    func togglePlayPause() {
        guard let session, let controller else { return }
        if loading != nil { pauseWhenLoaded.toggle(); return }
        switch session.playState {
        case .playing: session.pause()
        case .paused: session.play()
        case .loading: pauseWhenLoaded.toggle()
        case .ended: if let entry = controller.current { load(entry, at: controller.position, autoplay: true) }
        }
    }

    func pause() {
        if loading != nil || session?.playState == .loading { pauseWhenLoaded = true } else { session?.pause() }
    }

    func seek(to seconds: Double) {
        guard let session, let controller else { return }
        session.seek(to: max(0, seconds))
        controller.followReceiver(session, loading: loading != nil)
    }

    func setVolume(_ level: Double) {
        guard !followingVolume else { return }
        session?.setVolume(Float(level))
    }

    // MARK: Loading

    /// A track as a receiver takes it.
    private struct Source {
        /// What the receiver opens itself, or what this device serves to it.
        enum Place { case direct(URL), serve(CastHTTPServer.Track) }
        let place: Place
        let contentType: String
        var duration: Double?
        var live = false
        /// A file made for this, to be removed afterwards.
        var copy: URL?
    }

    private enum Refusal: Error { case unplayable }

    func load(_ entry: QueueEntry, at position: Double, autoplay: Bool) {
        loading?.cancel()
        pauseWhenLoaded = false
        // The old track stops at the tap, not when the new one has been found.
        if session?.playState == .playing { session?.pause() }
        PlaybackController.releaseObsoleteStreams(keeping: Set([entry.id, controller?.nextEntry?.id].compactMap { $0 }))
        let ready = upcoming?.id == entry.id ? upcoming?.task : nil
        if ready == nil { upcoming?.task.cancel() }
        upcoming = nil
        loading = Task { [weak self] in
            do {
                let source: Source
                if let ready { source = try await ready.value } else { source = try await Self.source(for: entry) }
                guard let self, !Task.isCancelled else { return }
                let url = try await self.address(of: source)
                guard !Task.isCancelled, let session = self.session else { return }
                if let copy = source.copy { self.keep(copy) }
                session.load(
                    url: url, contentType: source.contentType, live: source.live, title: entry.title,
                    artist: entry.artist.isEmpty ? nil : entry.artist, album: entry.albumName,
                    artwork: entry.thumbnailUrl.flatMap { $0.hasPrefix("http") ? SharedArtwork.sized($0, 1080) ?? $0 : nil },
                    duration: source.duration ?? (entry.durationSeconds > 0 ? entry.durationSeconds : nil),
                    at: position, autoplay: autoplay
                )
                self.loading = nil
                self.prepareNext()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.loading = nil
                PlaybackDebugLog.shared.record("cast could not load: \(error)", about: entry.id)
                self.controller?.receiverRefusedTrack()
            }
        }
    }

    private func keep(_ copy: URL) {
        copies.append(copy)
        while copies.count > 2 { try? FileManager.default.removeItem(at: copies.removeFirst()) }
    }

    private func prepareNext() {
        guard let next = controller?.nextEntry, upcoming?.id != next.id else { return }
        upcoming?.task.cancel()
        upcoming = (next.id, Task { try await Self.source(for: next) })
    }

    private func address(of source: Source) async throws -> String {
        switch source.place {
        case .direct(let url): return url.absoluteString
        case .serve(let track):
            if server == nil {
                let server = CastHTTPServer(session: { ProxyTransport.shared.session(for: $0) })
                let port = try await server.start()
                // Another load, or the end of the session, may have got here first.
                if self.server == nil, isCasting { (self.server, serverPort) = (server, port) } else { server.stop() }
            }
            guard let server, let host = connection?.localAddress else { throw Refusal.unplayable }
            return "http://\(host):\(serverPort)\(server.serve(track))"
        }
    }

    /// Resolved the way playback here resolves it, so a cast track is the same
    /// recording, from the same place, at the same quality.
    private static func source(for entry: QueueEntry) async throws -> Source {
        let resolved = try await PlaybackController.resolveSource(entry, prefs: .current()).source
        let duration = resolved.durationSec.map(Double.init)
        let path = resolved.source.hasPrefix("file://") ? URL(string: resolved.source)?.path ?? "" : resolved.source
        if path.hasPrefix("/") {
            return try await Task.detached {
                if let type = CastMediaFormat.contentType(ofFile: path) {
                    return Source(place: .serve(.init(source: .file(path), contentType: type)), contentType: type, duration: duration)
                }
                _ = try await CastGrowingFile(path: path).wait(for: .max)
                guard let copy = try CastMediaFormat.flacCopy(of: path) else { throw Refusal.unplayable }
                return Source(place: .serve(.init(source: .file(copy.path), contentType: "audio/flac")),
                              contentType: "audio/flac", duration: duration, copy: copy)
            }.value
        }
        guard let url = URL(string: resolved.source), url.scheme?.hasPrefix("http") == true,
              let type = CastMediaFormat.contentType(ofStream: url, codec: resolved.codec) else { throw Refusal.unplayable }
        // A playlist names further addresses, which only the receiver can follow.
        let playlist = type == "application/x-mpegURL" || type == "application/dash+xml"
        var direct = resolved.headers.isEmpty
        if case .direct = ProxyTransport.shared.route(for: url) {} else { direct = false }
        if playlist, !direct { throw Refusal.unplayable }
        return Source(
            place: direct ? .direct(url) : .serve(.init(source: .remote(url, headers: resolved.headers), contentType: type)),
            contentType: type, duration: duration, live: resolved.isLiveHLS
        )
    }
}

/// Keeps the app running behind the lock screen while another device plays.
///
/// iOS suspends an app that is making no sound, and with it goes everything
/// that moves the queue on. A silent loop is what counts as making some.
@MainActor
private final class CastKeepAlive {
    #if os(iOS)
    private var player: AVAudioPlayer?

    func start() {
        Task {
            _ = try? await AudioSessionManager.activate()
            guard CastManager.shared.isCasting else { return }
            player = try? AVAudioPlayer(data: Self.silence)
            player?.numberOfLoops = -1
            player?.play()
        }
    }

    /// An interruption stops the loop; the receiver plays on regardless.
    func resume() { if player?.isPlaying == false { player?.play() } }

    func stop() {
        player?.stop()
        player = nil
    }

    /// One second of 8 kHz mono silence as a WAV file.
    private static let silence: Data = {
        let samples: UInt32 = 8_000, bytes = samples * 2
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        text("RIFF"); number(36 + bytes); text("WAVEfmt "); number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(samples); number(bytes); number(UInt16(2)); number(UInt16(16)); text("data"); number(bytes)
        data.append(Data(count: Int(bytes)))
        return data
    }()
    #else
    func start() {}
    func resume() {}
    func stop() {}
    #endif
}
