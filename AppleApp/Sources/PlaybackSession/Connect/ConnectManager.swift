import Foundation
import BitChordShared
import Observation
#if os(iOS)
import UIKit
#endif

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
    /// The peer as the speaker, while this device holds the remote.
    @ObservationIgnored private var remote = ConnectRemote()
    @ObservationIgnored private var remoteTimer: Timer?
    /// The queue's revision, repeat and shuffle that the speaker knows of.
    @ObservationIgnored private var sentRevision: UInt64 = 0
    @ObservationIgnored private var knownRepeat = PlaybackController.RepeatMode.off
    @ObservationIgnored private var knownShuffle = false
    @ObservationIgnored private var repeatChangedAt = -Double.infinity
    @ObservationIgnored private var volumeChangedAt = -Double.infinity
    @ObservationIgnored private var followingVolume = false
    /// What this device plays at, put back when the music returns to it.
    @ObservationIgnored private var localVolume = 1.0
    /// The peer, when this device called it rather than the other way round.
    @ObservationIgnored private var called: Device?
    /// A peer lost while the app was in the background, to call again.
    @ObservationIgnored private var toCallAgain: Device?
    /// The peer has used the remote on this device, so its queue counts here.
    @ObservationIgnored private var peerHoldsRemote = false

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
        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.callAgain() }
        }
        #endif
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
        called = host == nil ? nil : connectedDevice
        toCallAgain = nil
        peerHoldsRemote = false
        leaveRemote()
        remoteState = nil
        remoteQueue = nil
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
        // A desktop reports only what changes. Asked now, so that music already
        // playing there can be followed.
        sendControl(.sync)
        refreshConnectedFlags()
        refreshPairedDevices()
    }

    private func didDisconnect(reason: String) {
        guard link != nil || connectedDevice != nil else { return }
        link = nil
        busy.set(false)
        connectedDevice = nil
        // iOS closes the connection of an app in the background. The music
        // plays on there, so the remote is taken up again on the way back.
        if isControllingRemote, !expectingDisconnect { toCallAgain = called }
        leaveRemote()
        remoteState = nil
        remoteQueue = nil
        if expectingDisconnect {
            expectingDisconnect = false
        } else if !reason.isEmpty {
            lastError = String(localized: "Disconnected: \(reason)")
        }
        refreshConnectedFlags()
        refreshPairedDevices()
        callAgain()
    }

    private func callAgain() {
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active else { return }
        #endif
        guard let device = toCallAgain, link == nil else { return }
        toCallAgain = nil
        connect(to: device)
    }

    func disconnect() {
        expectingDisconnect = true
        link?.close(reason: "bye")
        link = nil
        busy.set(false)
        connectedDevice = nil
        // The music stays where it is.
        leaveRemote()
        remoteState = nil
        remoteQueue = nil
        refreshConnectedFlags()
        refreshPairedDevices()
    }

    // MARK: Incoming messages

    private func handle(message: ConnectMessage) {
        switch message {
        case .state(let state):
            let wasPlaying = remoteState.map { $0.active && $0.playing } ?? false
            remoteState = state
            if isControllingRemote {
                follow(state)
            } else if state.active, state.playing, !wasPlaying {
                // Only as it starts, so that taking the music back is not
                // undone by the next report.
                takeUpRemoteSoon()
            }
        case .queue(let queue):
            remoteQueue = queue
            takeUpcoming(from: queue)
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
            // It cannot play what it was given: it plays on here instead.
            if isControllingRemote, error.code == "unplayable", let controller { takeBackPlayback(controller: controller) }
        case .ping, .pong, .hello, .pairOffer, .ready:
            break
        }
    }

    /// A remote Control drives this device's transport directly.
    private func apply(control: ConnectControl) {
        guard let controller else { return }
        let action = ConnectControlAction(rawValue: control.action)
        if action == .sync {
            pushQueue()
            pushStateIfNeeded()
            return
        }
        if isControllingRemote {
            // The transport is the peer's own now; what it sends are settings
            // both devices show.
            guard action == .shuffle || action == .repeatMode || action == .autoplay else { return }
        } else {
            peerHoldsRemote = true
        }
        switch action {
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
            // The index is a place in the part of the queue the peer was sent,
            // so the id decides, and the nearest one of a track listed twice.
            let queue = controller.queue, from = min(controller.playingIndex, queue.count)
            if let id = control.id {
                let index = queue[from...].firstIndex { $0.id == id } ?? queue[..<from].lastIndex { $0.id == id }
                if let index { controller.playQueueItem(at: index) }
            } else if let index = control.index {
                let place = max(0, from - ConnectProtocol.queueBehind) + index
                if queue.indices.contains(place) { controller.playQueueItem(at: place) }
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
        case .sync, nil:
            break
        }
    }

    /// A Load handoff: the peer stops being the speaker and this device plays
    /// the handed-off queue at the handed-off position.
    private func apply(load: ConnectLoad) {
        guard let controller else { return }
        let entries = load.tracks.compactMap(entry)
        guard !entries.isEmpty else {
            link?.send(ConnectError(code: "unplayable", message: "None of those tracks can play here"))
            return
        }
        leaveRemote()
        peerHoldsRemote = true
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
        remoteQueue = nil
    }

    /// A Release: the peer took the music back; this device stops being the
    /// speaker.
    private func apply(release: ConnectRelease) {
        guard let controller else { return }
        peerHoldsRemote = false
        if isControllingRemote { leaveRemote(); return }
        if controller.isPlaying || controller.isBuffering {
            controller.pausePlayback()
        }
        if release.stop == true {
            controller.seek(to: 0)
        }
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

    /// "Play this there": the connected device plays the queue from here on, and
    /// this one holds the remote.
    func handoffToConnectedDevice(controller: PlaybackController) {
        guard link != nil, !isControllingRemote, let current = controller.current else { return }
        guard ConnectProtocol.isPortable(current.id) else {
            lastError = String(localized: "“\(current.title)” can’t be played on \(speakerName).")
            return
        }
        if CastManager.shared.isCasting { CastManager.shared.disconnect(resumeHere: true) }
        let (at, playing) = controller.handOverToReceiver()
        takeRemote(controller)
        controller.showOnReceiver(controller.playingIndex, at: at)
        sendLoad(at: at, play: playing)
        followRemote()
    }

    /// "Play this here": takes the music back from the connected device, along
    /// with whatever that was playing.
    func takeBackPlayback(controller: PlaybackController) {
        guard let link else { return }
        if !isControllingRemote, let state = remoteState { takeUpRemote(state) }
        // Paused first: a desktop stops on a Release only for music it was
        // sent, not for its own.
        sendControl(.pause)
        link.send(ConnectRelease(stop: true))
        guard isControllingRemote else { return }
        let at = position ?? 0, playing = remote.wantsPlay
        endRemote()
        controller.returnFromReceiver(at: at, playing: playing)
    }

    // MARK: Holding the remote

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// Commands and the published state are the connected device's from here.
    private func takeRemote(_ controller: PlaybackController) {
        localVolume = controller.volume
        remote = ConnectRemote()
        sentRevision = 0
        knownRepeat = controller.repeatMode
        knownShuffle = controller.shuffleEnabled
        isControllingRemote = true
        peerHoldsRemote = false
        remoteTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickRemote() }
        }
    }

    private func endRemote() {
        remoteTimer?.invalidate()
        remoteTimer = nil
        isControllingRemote = false
        if let controller { showVolume(localVolume, on: controller) }
    }

    /// Lets go of the remote and leaves the music where it is. The player
    /// stands paused at the same place.
    private func leaveRemote() {
        guard isControllingRemote, let controller else { return }
        let at = position ?? 0
        endRemote()
        controller.returnFromReceiver(at: at, playing: false)
    }

    /// A moment late, so that the queue that follows the report is here too.
    private func takeUpRemoteSoon() {
        // Only for a device called from here: one that calls must not replace
        // the queue of a device nobody has touched.
        guard called != nil else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, let state = self.remoteState, state.playing, self.called != nil else { return }
            self.takeUpRemote(state)
        }
    }

    /// The connected device plays music of its own: this one shows it and holds
    /// its remote, as though the music had been handed over from here. Not
    /// while something plays here, since that is what is being listened to.
    private func takeUpRemote(_ state: ConnectState) {
        guard link != nil, !isControllingRemote, let controller, state.active, let track = state.track,
              ConnectProtocol.isPortable(track.id), !controller.isPlaying, !controller.isBuffering,
              controller.remoteSpeaker == nil, !PartyStore.shared.inParty else { return }
        _ = controller.handOverToReceiver()
        takeRemote(controller)
        controller.shuffleEnabled = state.shuffle
        knownShuffle = state.shuffle
        _ = remote.heard(state, now: now)
        takeQueue(playing: track)
        follow(state)
    }

    /// The speaker is on a track this queue does not have: its queue becomes
    /// this one.
    private func takeQueue(playing track: ConnectTrack) {
        guard let controller, let playing = entry(track) else { return }
        var entries = [playing], index = 0
        if let queue = remoteQueue, queue.tracks.indices.contains(queue.index), queue.tracks[queue.index].id == track.id {
            let before = queue.tracks[..<queue.index].compactMap(entry)
            entries = before + [playing] + queue.tracks[(queue.index + 1)...].compactMap(entry)
            index = before.count
        }
        controller.takeReceiverQueue(entries, at: index, position: remote.position(now: now))
        noteSent()
    }

    /// The other device changed what comes next, by hand, shuffle or AutoPlay.
    private func takeUpcoming(from queue: ConnectQueue) {
        guard let controller, isControllingRemote ? remote.awaiting == nil : peerHoldsRemote,
              queue.tracks.indices.contains(queue.index), queue.tracks[queue.index].id == controller.current?.id,
              controller.queue.indices.contains(controller.playingIndex) else { return }
        let theirs = queue.tracks[(queue.index + 1)...].compactMap(entry)
        let ours = controller.queue[(controller.playingIndex + 1)...].map(\.id).filter(ConnectProtocol.isPortable)
        guard ConnectRemote.upcomingChanged(theirs: theirs.map(\.id), ours: ours) else { return }
        controller.takeReceiverUpcoming(theirs)
        if isControllingRemote { noteSent() }
    }

    private func follow(_ state: ConnectState) {
        guard let controller, remote.heard(state, now: now) else { return }
        if now - volumeChangedAt > 1.5, abs(controller.volume - state.volume) > 0.005 { showVolume(state.volume, on: controller) }
        sendSettings()
        let mode = playRepeatMode(state.repeatMode)
        // A report on its way as repeat was changed here still has the old one.
        if now - repeatChangedAt > 3, mode != knownRepeat {
            knownRepeat = mode
            controller.repeatMode = mode
        }
        if let track = state.track, track.id != controller.current?.id {
            let queue = controller.queue, from = min(controller.playingIndex, queue.count)
            if let index = queue[from...].firstIndex(where: { $0.id == track.id }) ?? queue[..<from].lastIndex(where: { $0.id == track.id }) {
                controller.showOnReceiver(index, at: remote.position(now: now))
            } else {
                takeQueue(playing: track)
            }
        }
        followRemote()
    }

    private func tickRemote() {
        guard isControllingRemote, let controller else { return }
        sendSettings()
        if remote.awaiting == nil, controller.queueEditRevision != sentRevision,
           remote.state?.track?.id == controller.current?.id {
            let before = remote.sent, window = queueWindow()
            noteSent()
            if remote.sent != before { link?.send(ConnectQueue(tracks: window.tracks, index: window.index)) }
        }
        followRemote()
    }

    /// Repeat and shuffle changed here, passed on.
    private func sendSettings() {
        guard let controller else { return }
        if controller.repeatMode != knownRepeat {
            knownRepeat = controller.repeatMode
            repeatChangedAt = now
            sendControl(.repeatMode, repeatMode: connectRepeat(knownRepeat))
        }
        if controller.shuffleEnabled != knownShuffle {
            knownShuffle = controller.shuffleEnabled
            sendControl(.shuffle, shuffle: knownShuffle)
        }
    }

    private func followRemote() {
        let phase: CastSession.PlayState = switch remote.phase {
        case .loading: .loading
        case .playing: .playing
        case .paused: .paused
        case .ended: .ended
        }
        controller?.followReceiver(phase, at: remote.position(now: now), lasting: remote.duration, loading: phase == .loading)
    }

    private func showVolume(_ level: Double, on controller: PlaybackController) {
        followingVolume = true
        controller.volume = level
        followingVolume = false
    }

    // MARK: What goes over

    /// The queue around the playing track, as far as the other device can play
    /// it, and that track's place in it.
    private func queueWindow() -> (tracks: [ConnectTrack], index: Int) {
        guard let controller, controller.queue.indices.contains(controller.playingIndex) else { return ([], 0) }
        let queue = controller.queue, playing = controller.playingIndex
        let lower = max(0, playing - ConnectProtocol.queueBehind), upper = min(queue.count, playing + ConnectProtocol.queueAhead)
        let before = queue[lower..<playing].filter { ConnectProtocol.isPortable($0.id) }
        let rest = queue[playing..<upper].filter { ConnectProtocol.isPortable($0.id) }
        return ((before + rest).map(connectTrack), before.count)
    }

    /// The other device has the queue as it is now.
    private func noteSent() {
        guard let controller else { return }
        sentRevision = controller.queueEditRevision
        let window = queueWindow()
        remote.sent(window.tracks.map(\.id))
    }

    private func sendLoad(at position: Double, play: Bool) {
        guard let link, let controller, let current = controller.current else { return }
        let window = queueWindow()
        remote.asked(for: current.id, at: position, play: play, now: now)
        noteSent()
        knownRepeat = controller.repeatMode
        knownShuffle = controller.shuffleEnabled
        link.send(ConnectLoad(
            tracks: window.tracks, index: window.index, positionMs: Int(position * 1000), playing: play,
            repeatMode: connectRepeat(knownRepeat), shuffle: knownShuffle
        ))
    }

    private func entry(_ track: ConnectTrack) -> QueueEntry? {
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
        guard let link, let controller, !isControllingRemote else { return }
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

// MARK: - The player's commands, while the peer plays

extension ConnectManager: RemoteSpeaker {
    var speakerName: String { connectedDevice?.name ?? "" }
    /// The peer is a BitChord of its own, and reports what it plays.
    var reportsHere: Bool { false }
    var position: Double? { isControllingRemote ? remote.position(now: now) : nil }

    func load(_ entry: QueueEntry, at position: Double, autoplay: Bool) {
        guard let controller else { return }
        guard ConnectProtocol.isPortable(entry.id) else {
            controller.receiverRefusedTrack()
            return
        }
        controller.castFailures = 0
        // A track of the queue it has is one step there. Any other queue is
        // sent whole, or it would look for the track in its old one.
        if position == 0, autoplay, remote.awaiting == nil, controller.queueEditRevision == sentRevision,
           let index = remote.sent.firstIndex(of: entry.id) {
            remote.asked(for: entry.id, at: 0, play: true, now: now)
            sendControl(.jump, id: entry.id, index: index)
        } else {
            sendLoad(at: position, play: autoplay)
        }
        followRemote()
    }

    func togglePlayPause() {
        if remote.phase == .ended, let entry = controller?.current {
            sentRevision = 0
            load(entry, at: 0, autoplay: true)
            return
        }
        ask(toPlay: !remote.wantsPlay)
    }

    func pause() { ask(toPlay: false) }

    private func ask(toPlay play: Bool) {
        remote.askedToPlay(play, now: now)
        sendControl(play ? .play : .pause)
        followRemote()
    }

    func seek(to seconds: Double) {
        remote.askedToSeek(to: max(0, seconds), now: now)
        sendControl(.seek, positionMs: Int(max(0, seconds) * 1000))
        followRemote()
    }

    func setVolume(_ level: Double) {
        guard !followingVolume else { return }
        volumeChangedAt = now
        sendControl(.volume, volume: level)
    }
}
