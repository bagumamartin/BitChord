import Foundation
import BitChordShared
import Observation

/// BitChord Connect's coordinator: discovery, pairing, the live session, and
/// the binding to `PlaybackController` that lets a connected device drive this
/// one and hand playback back and forth.
///
/// The manager is the only object that touches both worlds. The session layer
/// (`ConnectSession.swift`) knows nothing about playback, and the controller
/// knows nothing about sockets; everything cross-device is translated here.
///
/// Wired up with one line from `PlaybackController.init`:
/// `ConnectManager.shared.attach(controller: self)`.
@MainActor
@Observable
final class ConnectManager {
    static let shared = ConnectManager()

    // MARK: UI state

    struct Device: Identifiable, Equatable {
        let id: String
        var name: String
        var platform: String
        var form: String
        var paired: Bool
        var connected: Bool
        /// A Bonjour service to resolve at dial time, when the device is nearby.
        var serviceName: String?
        var domain: String?
        /// A manual address, when the user typed one.
        var host: String?
        var port: UInt16?

        init(id: String, name: String, platform: String = "", form: String = "",
             paired: Bool = false, connected: Bool = false,
             serviceName: String? = nil, domain: String? = nil,
             host: String? = nil, port: UInt16? = nil) {
            self.id = id
            self.name = name
            self.platform = platform
            self.form = form
            self.paired = paired
            self.connected = connected
            self.serviceName = serviceName
            self.domain = domain
            self.host = host
            self.port = port
        }
    }

    struct PendingPairing: Equatable {
        let peerId: String
        let peerName: String
        let code: String
        /// true: a dialler is waiting for this device's yes; false: this device
        /// dialled and is waiting for the peer's yes.
        let incoming: Bool
    }

    private(set) var discoveredDevices: [Device] = []
    private(set) var pairedDevices: [Device] = []
    private(set) var connectedDevice: Device? {
        didSet {
            if connectedDevice != nil { startStateTimer() }
            else { stopStateTimer() }
        }
    }
    private(set) var pendingPairing: PendingPairing?
    /// What the connected peer last said it is playing.
    private(set) var remoteState: ConnectState?
    /// True while this device handed playback to the peer and holds the remote.
    private(set) var isControllingRemote = false
    private(set) var lastError: String?

    /// Lets devices on this network find and control this one. Persisted;
    /// defaults on for iPhone and iPad so a Mac or PC finds them immediately.
    var isDiscoverable: Bool {
        didSet {
            PlatformSettings.shared.putBoolean(key: "connect_discoverable", value: isDiscoverable)
            if isDiscoverable { startListener() } else { stopListener() }
        }
    }

    // MARK: Internals

    @ObservationIgnored private weak var controller: PlaybackController?
    @ObservationIgnored private var browser: ConnectBrowser?
    @ObservationIgnored private var browseRefCount = 0
    @ObservationIgnored private var listener: ConnectListener?
    @ObservationIgnored private var link: ConnectLink?
    @ObservationIgnored private var pendingTransport: ConnectTransport?
    @ObservationIgnored private var stateTimer: Timer?
    @ObservationIgnored private var pairingTimer: Timer?
    @ObservationIgnored private var pairingDecision: ((Bool) -> Void)?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var lastQueueRevision: UInt64 = 0
    @ObservationIgnored private var remoteQueue: ConnectQueue?
    @ObservationIgnored private var expectingDisconnect = false
    @ObservationIgnored private let busy = LockedFlag()

    private struct PairedRecord: Codable {
        let id: String
        let name: String
        let platform: String
        let form: String
    }

    private init() {
        #if os(iOS)
        let defaultDiscoverable = true
        #else
        let defaultDiscoverable = false
        #endif
        isDiscoverable = PlatformSettings.shared.getBoolean(
            key: "connect_discoverable", default: defaultDiscoverable
        )
        pairedDevices = loadPairedRecords().map { record in
            Device(id: record.id, name: record.name, platform: record.platform,
                   form: record.form, paired: true, connected: false)
        }
    }

    // MARK: Lifecycle

    /// Binds the manager to the app's playback controller. Discovery browsing
    /// starts on demand when the Connect picker opens, and state push runs only
    /// while a peer is connected, avoiding continuous Bonjour and timer drain.
    func attach(controller: PlaybackController) {
        guard self.controller == nil else { return }
        self.controller = controller
        if isDiscoverable { startListener() }
    }

    // MARK: Discovery

    func beginBrowsing() {
        browseRefCount += 1
        if browser == nil { startBrowser() }
    }

    func endBrowsing() {
        browseRefCount = max(0, browseRefCount - 1)
        if browseRefCount == 0 {
            browser?.stop()
            browser = nil
        }
    }

    private func startBrowser() {
        let browser = ConnectBrowser()
        browser.onDevicesChanged = { [weak self] devices in
            Task { @MainActor in self?.mergeDiscovered(devices) }
        }
        browser.start()
        self.browser = browser
    }

    private func mergeDiscovered(_ devices: [ConnectDiscoveredDevice]) {
        discoveredDevices = devices.map { discovered in
            let record = pairedDevices.first { $0.id == discovered.id }
            return Device(
                id: discovered.id,
                name: discovered.name,
                platform: record?.platform ?? "",
                form: record?.form ?? "",
                paired: record != nil,
                connected: connectedDevice?.id == discovered.id,
                serviceName: discovered.serviceName,
                domain: discovered.domain
            )
        }
        // Paired rows gain a dialable address when their device is nearby.
        refreshPairedDevices()
    }

    // MARK: Listening

    private func startListener() {
        guard listener == nil else { return }
        var configuration = ConnectListener.Configuration()
        configuration.keyForPeer = { [weak self] peerId in
            self?.pairingKey(for: peerId)
        }
        configuration.saveKey = { [weak self] hello, key in
            Task { @MainActor in self?.didPair(hello: hello, key: key) }
        }
        configuration.isBusy = { [weak self] in
            self?.busy.get() ?? false
        }
        configuration.onPairingRequest = { [weak self] hello, code, decision in
            Task { @MainActor in self?.showIncomingPairing(hello: hello, code: code, decision: decision) }
        }
        configuration.onSession = { [weak self] link in
            Task { @MainActor in self?.didConnect(link: link) }
        }
        configuration.onError = { [weak self] message in
            Task { @MainActor in self?.lastError = message }
        }
        let listener = ConnectListener(configuration: configuration)
        listener.start()
        self.listener = listener
    }

    private func stopListener() {
        listener?.stop()
        listener = nil
    }

    // MARK: Connecting out

    func connect(to device: Device) {
        guard connectTask == nil else { return }
        lastError = nil
        connectTask = Task { [weak self] in
            guard let self else { return }
            await self.performConnect(to: device)
            self.connectTask = nil
        }
    }

    func connectManual(host: String, port: UInt16) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastError = String(localized: "Enter the device's address")
            return
        }
        connect(to: Device(
            id: "manual-\(trimmed)", name: trimmed, platform: "", form: "",
            paired: false, connected: false, host: trimmed, port: port
        ))
    }

    private func performConnect(to device: Device) async {
        var host = device.host
        var port = device.port ?? ConnectProtocol.defaultPort
        if host == nil, let serviceName = device.serviceName {
            let resolved = await ConnectServiceResolver.resolve(
                name: serviceName,
                type: ConnectProtocol.service,
                domain: device.domain ?? "local"
            )
            host = resolved.host
            if let resolvedPort = resolved.port { port = resolvedPort }
        }
        guard let host else {
            lastError = device.serviceName != nil
                ? String(localized: "Could not find \(device.name) on this network")
                : String(localized: "\(device.name) is not nearby; enter its address manually")
            return
        }

        do {
            let greeting = try await ConnectDialer.greet(host: host, port: port)
            pendingTransport = greeting.transport
            let link: ConnectLink
            if let key = pairingKey(for: greeting.peerHello.id), greeting.peerHello.known == true {
                do {
                    link = try await ConnectLink.resume(greeting: greeting, key: key)
                } catch ConnectHandshakeError.unpaired {
                    // The peer lost our key; pair again from scratch.
                    link = try await pairFlow(greeting: greeting)
                }
            } else {
                link = try await pairFlow(greeting: greeting)
            }
            pendingTransport = nil
            pendingPairing = nil
            didConnect(link: link, host: host, port: port)
        } catch {
            pendingTransport = nil
            pendingPairing = nil
            lastError = String(describing: error)
        }
    }

    /// The dialler's pairing flow: show the code, wait for the peer's yes.
    private func pairFlow(greeting: ConnectGreeting) async throws -> ConnectLink {
        try await ConnectLink.pair(
            greeting: greeting,
            onCode: { [weak self] code in
                Task { @MainActor in
                    self?.pendingPairing = PendingPairing(
                        peerId: greeting.peerHello.id,
                        peerName: greeting.peerHello.name,
                        code: code,
                        incoming: false
                    )
                }
            },
            onPaired: { [weak self] key in
                Task { @MainActor in self?.didPair(hello: greeting.peerHello, key: key) }
            }
        )
    }

    func cancelPairing() {
        if pendingPairing?.incoming == true {
            finishPairing(accepted: false)
        }
        pendingPairing = nil
        pendingTransport?.close(reason: "cancelled")
        pendingTransport = nil
    }

    // MARK: Pairing decisions (incoming)

    private func showIncomingPairing(hello: ConnectHello, code: String,
                                     decision: @escaping (Bool) -> Void) {
        pendingPairing = PendingPairing(
            peerId: hello.id, peerName: hello.name, code: code, incoming: true
        )
        pairingDecision = decision
        pairingTimer?.invalidate()
        // The dialler gives up after 95 seconds; answer false a little sooner.
        pairingTimer = Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishPairing(accepted: false) }
        }
    }

    func acceptPairing() {
        finishPairing(accepted: true)
    }

    func declinePairing() {
        finishPairing(accepted: false)
    }

    private func finishPairing(accepted: Bool) {
        pairingTimer?.invalidate()
        pairingTimer = nil
        pendingPairing = nil
        let decision = pairingDecision
        pairingDecision = nil
        decision?(accepted)
    }

    // MARK: Session up and down

    private func didPair(hello: ConnectHello, key: Data) {
        savePairingKey(key, for: hello.id)
        var records = loadPairedRecords()
        records.removeAll { $0.id == hello.id }
        records.append(PairedRecord(
            id: hello.id, name: hello.name, platform: hello.platform, form: hello.form
        ))
        storePairedRecords(records)
        refreshPairedDevices()
    }

    private func didConnect(link newLink: ConnectLink, host: String? = nil, port: UInt16? = nil) {
        link?.close(reason: "replaced")
        link = newLink
        busy.set(true)
        let hello = newLink.peerHello
        connectedDevice = Device(
            id: hello.id, name: hello.name, platform: hello.platform, form: hello.form,
            paired: pairingKey(for: hello.id) != nil, connected: true,
            host: host, port: port
        )
        remoteState = nil
        remoteQueue = nil
        isControllingRemote = false
        pendingPairing = nil
        lastError = nil

        newLink.onMessage = { [weak self] message in
            Task { @MainActor in self?.handle(message: message) }
        }
        newLink.onClosed = { [weak self] reason in
            Task { @MainActor in self?.didDisconnect(reason: reason) }
        }
        newLink.startReading()
        newLink.send(ConnectDeviceInfo(name: ConnectIdentity.name))
        pushQueue()
        refreshConnectedFlags()
        refreshPairedDevices()
    }

    private func didDisconnect(reason: String) {
        guard link != nil || connectedDevice != nil else { return }
        link = nil
        busy.set(false)
        connectedDevice = nil
        remoteState = nil
        remoteQueue = nil
        isControllingRemote = false
        if expectingDisconnect {
            expectingDisconnect = false
        } else if !reason.isEmpty {
            lastError = String(localized: "Disconnected: \(reason)")
        }
        refreshConnectedFlags()
        refreshPairedDevices()
    }

    func disconnect() {
        expectingDisconnect = true
        link?.close(reason: "bye")
        link = nil
        busy.set(false)
        connectedDevice = nil
        remoteState = nil
        remoteQueue = nil
        isControllingRemote = false
        refreshConnectedFlags()
        refreshPairedDevices()
    }

    // MARK: Incoming messages

    private func handle(message: ConnectMessage) {
        switch message {
        case .state(let state):
            remoteState = state
        case .queue(let queue):
            remoteQueue = queue
        case .control(let control):
            apply(control: control)
        case .load(let load):
            apply(load: load)
        case .release(let release):
            apply(release: release)
        case .deviceInfo(let info):
            connectedDevice?.name = info.name
            refreshConnectedFlags()
        case .error(let error):
            lastError = error.message ?? error.code
        case .ping, .pong, .hello, .pairOffer, .ready:
            break
        }
    }

    /// A remote Control drives this device's transport directly.
    private func apply(control: ConnectControl) {
        guard let controller else { return }
        switch ConnectControlAction(rawValue: control.action) {
        case .play:
            if !controller.isPlaying { controller.togglePlayPause() }
        case .pause:
            if controller.isPlaying || controller.isBuffering { controller.pausePlayback() }
        case .seek:
            if let positionMs = control.positionMs {
                controller.seek(to: Double(positionMs) / 1000)
            }
        case .next:
            controller.next()
        case .previous:
            controller.previous()
        case .jump:
            if let index = control.index, controller.queue.indices.contains(index) {
                controller.play(controller.queue, at: index)
            } else if let id = control.id,
                      let index = controller.queue.firstIndex(where: { $0.id == id }) {
                controller.play(controller.queue, at: index)
            }
        case .volume:
            if let volume = control.volume {
                controller.setRemoteVolume(volume)
            }
        case .repeatMode:
            if let repeatMode = control.repeatMode {
                controller.repeatMode = playRepeatMode(repeatMode)
            }
        case .shuffle:
            if let shuffle = control.shuffle, controller.shuffleEnabled != shuffle {
                controller.toggleShuffle()
            }
        case .autoplay:
            if let autoplay = control.autoplay, controller.autoplayEnabled != autoplay {
                controller.autoplayEnabled = autoplay
                AppSettings.shared.setAutoplay(value: autoplay)
            }
        case .stop:
            controller.pausePlayback()
        case nil:
            break
        }
    }

    /// A Load handoff: the peer stops being the speaker and this device plays
    /// the handed-off queue at the handed-off position.
    private func apply(load: ConnectLoad) {
        guard let controller else { return }
        let entries = load.tracks.compactMap { track -> QueueEntry? in
            guard ConnectProtocol.isPortable(track.id) else { return nil }
            return QueueEntry.youtube(
                videoId: track.id,
                title: track.title,
                artist: track.artist ?? "",
                thumbnailUrl: track.thumbnail,
                durationText: track.durationMs.map { QueueEntry.formatDuration(Double($0) / 1000) },
                albumName: track.album,
                artistId: track.artistId,
                albumId: track.albumId,
                isExplicit: track.explicit
            )
        }
        guard !entries.isEmpty else {
            link?.send(ConnectError(code: "unplayable", message: "None of those tracks can play here"))
            return
        }
        let index = min(max(load.index, 0), entries.count - 1)
        controller.play(entries, at: index)
        if let repeatMode = load.repeatMode {
            controller.repeatMode = playRepeatMode(repeatMode)
        }
        if let shuffle = load.shuffle, controller.shuffleEnabled != shuffle {
            controller.toggleShuffle()
        }
        // play() starts the load from the top; re-issue it with the handed-off
        // position. loadCurrent supersedes the in-flight load by generation, and
        // preservePlaybackIntent sits the track paused once it finishes loading
        // when the handoff was paused. playingIndex is read back because play()
        // may have reordered the queue for shuffle.
        controller.loadCurrent(
            controller.playingIndex,
            startAt: Double(load.positionMs) / 1000,
            refreshAutoplay: false,
            preservePlaybackIntent: !load.playing
        )
        isControllingRemote = false
        remoteState = nil
        remoteQueue = nil
    }

    /// A Release: the peer took the music back; this device stops being the
    /// speaker.
    private func apply(release: ConnectRelease) {
        guard let controller else { return }
        if controller.isPlaying || controller.isBuffering {
            controller.pausePlayback()
        }
        if release.stop == true {
            controller.seek(to: 0)
        }
        isControllingRemote = false
    }

    // MARK: Outgoing control and handoff

    func sendControl(_ action: ConnectControlAction, positionMs: Int? = nil, id: String? = nil,
                     index: Int? = nil, volume: Double? = nil, repeatMode: ConnectRepeat? = nil,
                     shuffle: Bool? = nil, autoplay: Bool? = nil) {
        link?.send(ConnectControl(
            action: action, positionMs: positionMs, id: id, index: index,
            volume: volume, repeatMode: repeatMode, shuffle: shuffle, autoplay: autoplay
        ))
    }

    /// "Play this there": sends the current queue window and position to the
    /// connected device, then stops being the speaker.
    func handoffToConnectedDevice(controller: PlaybackController) {
        guard let link, let current = controller.current else { return }
        let queue = controller.queue
        let index = controller.playingIndex
        guard queue.indices.contains(index) else { return }
        let wasPlaying = controller.isPlaying
        let positionMs = Int(controller.playbackPosition * 1000)
        let lower = max(0, index - ConnectProtocol.queueBehind)
        let upper = min(queue.count, index + ConnectProtocol.queueAhead)
        let window = Array(queue[lower..<upper])
        link.send(ConnectLoad(
            tracks: window.map(connectTrack),
            index: index - lower,
            positionMs: positionMs,
            playing: wasPlaying,
            repeatMode: connectRepeat(controller.repeatMode),
            shuffle: controller.shuffleEnabled
        ))
        if controller.isPlaying || controller.isBuffering {
            controller.pausePlayback()
        }
        isControllingRemote = true
        // Immediate banner content until the peer's own State frames arrive.
        remoteState = ConnectState(
            active: true,
            playing: wasPlaying,
            track: connectTrack(current),
            positionMs: positionMs,
            durationMs: Int(controller.duration * 1000),
            volume: controller.sliderVolume,
            repeatMode: connectRepeat(controller.repeatMode),
            shuffle: controller.shuffleEnabled
        )
    }

    /// "Play this here": takes the music back from the connected device. If the
    /// peer was playing something this device did not hand off, that queue is
    /// loaded here from the Queue frames the peer pushed; otherwise this
    /// device's own paused queue resumes where the peer left it.
    func takeBackPlayback(controller: PlaybackController) {
        guard let link else { return }
        link.send(ConnectRelease(stop: true))
        if let state = remoteState, let track = state.track,
           let queue = remoteQueue,
           controller.current?.id != track.id {
            let entries = queue.tracks.compactMap { connectTrack -> QueueEntry? in
                guard ConnectProtocol.isPortable(connectTrack.id) else { return nil }
                return QueueEntry.youtube(
                    videoId: connectTrack.id,
                    title: connectTrack.title,
                    artist: connectTrack.artist ?? "",
                    thumbnailUrl: connectTrack.thumbnail,
                    durationText: connectTrack.durationMs.map {
                        QueueEntry.formatDuration(Double($0) / 1000)
                    },
                    albumName: connectTrack.album,
                    artistId: connectTrack.artistId,
                    albumId: connectTrack.albumId,
                    isExplicit: connectTrack.explicit
                )
            }
            if !entries.isEmpty {
                let index = min(max(queue.index, 0), entries.count - 1)
                controller.play(entries, at: index)
                controller.loadCurrent(
                    controller.playingIndex,
                    startAt: Double(state.positionMs) / 1000,
                    refreshAutoplay: false,
                    preservePlaybackIntent: !state.playing
                )
                isControllingRemote = false
                remoteState = nil
                remoteQueue = nil
                return
            }
        }
        // Our own queue is still loaded from before the handoff: resume it where
        // the peer's State says the music got to.
        if let state = remoteState, let track = state.track,
           controller.current?.id == track.id {
            controller.restoredStart = (track.id, Double(state.positionMs) / 1000)
        }
        if controller.current != nil, !controller.isPlaying {
            controller.togglePlayPause()
        }
        isControllingRemote = false
        remoteState = nil
        remoteQueue = nil
    }

    // MARK: State push

    private func startStateTimer() {
        guard stateTimer == nil else { return }
        stateTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pushStateIfNeeded() }
        }
        stateTimer?.tolerance = 0.25
    }

    private func stopStateTimer() {
        stateTimer?.invalidate()
        stateTimer = nil
    }

    /// The speaker pushes State every second and Queue when it changes, so the
    /// remote's playhead and list stay live.
    private func pushStateIfNeeded() {
        guard let link, let controller, connectedDevice != nil else { return }
        guard !isControllingRemote else { return }
        guard let current = controller.current else { return }
        link.send(ConnectState(
            active: true,
            playing: controller.isPlaying,
            buffering: controller.isBuffering ? true : nil,
            track: connectTrack(current),
            positionMs: Int(controller.playbackPosition * 1000),
            durationMs: Int(controller.duration * 1000),
            volume: controller.sliderVolume,
            repeatMode: connectRepeat(controller.repeatMode),
            shuffle: controller.shuffleEnabled,
            rate: controller.playbackRate == 1 ? nil : controller.playbackRate
        ))
        if controller.queueEditRevision != lastQueueRevision {
            pushQueue()
        }
    }

    private func pushQueue() {
        guard let link, let controller else { return }
        let queue = controller.queue
        guard !queue.isEmpty else { return }
        let index = min(controller.playingIndex, queue.count - 1)
        let lower = max(0, index - ConnectProtocol.queueBehind)
        let upper = min(queue.count, index + ConnectProtocol.queueAhead)
        let window = Array(queue[lower..<upper])
        link.send(ConnectQueue(tracks: window.map(connectTrack), index: index - lower))
        lastQueueRevision = controller.queueEditRevision
    }

    // MARK: Paired devices

    func unpair(_ device: Device) {
        clearPairingKey(for: device.id)
        var records = loadPairedRecords()
        records.removeAll { $0.id == device.id }
        storePairedRecords(records)
        if connectedDevice?.id == device.id {
            disconnect()
        }
        refreshPairedDevices()
        refreshConnectedFlags()
    }

    private func refreshPairedDevices() {
        pairedDevices = loadPairedRecords().map { record in
            let nearby = discoveredDevices.first { $0.id == record.id }
            return Device(
                id: record.id, name: record.name, platform: record.platform, form: record.form,
                paired: true, connected: connectedDevice?.id == record.id,
                serviceName: nearby?.serviceName, domain: nearby?.domain
            )
        }
    }

    private func refreshConnectedFlags() {
        let connectedID = connectedDevice?.id
        discoveredDevices = discoveredDevices.map { device in
            var device = device
            device.connected = device.id == connectedID
            return device
        }
        pairedDevices = pairedDevices.map { device in
            var device = device
            device.connected = device.id == connectedID
            return device
        }
    }

    // MARK: Persistence

    nonisolated private func pairingKey(for peerId: String) -> Data? {
        guard let base64 = Keychain.get(connectPairingKeychainPrefix + peerId) else { return nil }
        return Data(base64Encoded: base64)
    }

    nonisolated private func savePairingKey(_ key: Data, for peerId: String) {
        Keychain.put(connectPairingKeychainPrefix + peerId, key.base64EncodedString())
    }

    nonisolated private func clearPairingKey(for peerId: String) {
        Keychain.clear(connectPairingKeychainPrefix + peerId)
    }

    private func loadPairedRecords() -> [PairedRecord] {
        guard let data = UserDefaults.standard.data(forKey: connectPairedRecordsKey),
              let records = try? JSONDecoder().decode([PairedRecord].self, from: data) else {
            return []
        }
        return records
    }

    private func storePairedRecords(_ records: [PairedRecord]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: connectPairedRecordsKey)
    }

    // MARK: Mapping

    private func connectTrack(_ entry: QueueEntry) -> ConnectTrack {
        ConnectTrack(
            id: entry.id,
            title: entry.title,
            artist: entry.artist.isEmpty ? nil : entry.artist,
            artistId: entry.artistId,
            album: entry.albumName,
            albumId: entry.albumId,
            durationMs: entry.durationText.flatMap(parseDurationMs),
            thumbnail: entry.thumbnailUrl,
            explicit: entry.isExplicit,
            video: entry.isVideo ? true : nil
        )
    }

    /// `QueueEntry` keeps durations as text; the wire wants milliseconds.
    private func parseDurationMs(_ text: String) -> Int? {
        let parts = text.split(separator: ":")
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var seconds = 0
        for part in parts {
            guard let value = Int(part) else { return nil }
            seconds = seconds * 60 + value
        }
        return seconds * 1000
    }

    private func playRepeatMode(_ repeatMode: ConnectRepeat) -> PlaybackController.RepeatMode {
        switch repeatMode {
        case .off: return .off
        case .all: return .all
        case .one: return .one
        }
    }

    private func connectRepeat(_ mode: PlaybackController.RepeatMode) -> ConnectRepeat {
        switch mode {
        case .off: return .off
        case .all: return .all
        case .one: return .one
        }
    }
}

/// A lock-protected flag for the listener queue to read while the manager
/// lives on the main actor.
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

// File-scope rather than static on the manager: the nonisolated Keychain
// helpers read these from the listener's queue, and a static property on a
// @MainActor class is main-actor-isolated.
private let connectPairedRecordsKey = "connect.pairedDevices"
private let connectPairingKeychainPrefix = "connect.pairing."
