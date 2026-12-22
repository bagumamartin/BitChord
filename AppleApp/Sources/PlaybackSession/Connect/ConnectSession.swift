import Foundation
import Network

/// BitChord Connect's session layer: the WebSocket transports, the handshake
/// in both roles (dialler and listener), and a live sealed link.
///
/// The flow mirrors `link.ts` in the connect-spec scratch folder, which mirrors
/// the Kotlin phone: the dialler opens `ws://host:port/connect`, says hello,
/// and then either resumes with a stored pairing key (both sides prove it with
/// a sealed Ready) or pairs (ephemeral P-256, six-digit code compared on both
/// screens, listener accepts within 90 seconds). Everything after the
/// handshake is a sealed binary frame.
///
/// Two transports because the platform splits the job: dialling goes through
/// `URLSessionWebSocketTask`, which is the only client that can put the
/// `/connect` path in the request; listening goes through `NWListener` with
/// `NWProtocolWebSocket.Options`, which accepts the upgrade on any path and
/// lets the hello handshake be the gate.

// MARK: - Transport

enum ConnectIncoming: Sendable {
    case text(String)
    case binary(Data)
    case closed(String)
}

protocol ConnectTransport: AnyObject {
    func sendText(_ text: String)
    func sendBinary(_ data: Data)
    /// The next frame, or `.closed` when the socket ends. One consumer at a
    /// time: the read loop is serial.
    func receive() async -> ConnectIncoming
    func close(reason: String)
}

/// The dialling transport: a real WebSocket client with the `/connect` path.
final class ConnectURLSessionTransport: ConnectTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init?(host: String, port: UInt16) {
        var components = URLComponents()
        components.scheme = "ws"
        if host.contains(":") {
            // An IPv6 literal needs its brackets in the URL authority.
            components.percentEncodedHost = "[\(host)]"
        } else {
            components.host = host
        }
        components.port = Int(port)
        components.path = ConnectProtocol.path
        guard let url = components.url else { return nil }
        task = URLSession.shared.webSocketTask(with: url)
    }

    func start() {
        task.resume()
    }

    func sendText(_ text: String) {
        task.send(.string(text)) { error in
            if let error { NSLog("[BitChord] Connect send failed: %@", error.localizedDescription) }
        }
    }

    func sendBinary(_ data: Data) {
        task.send(.data(data)) { error in
            if let error { NSLog("[BitChord] Connect send failed: %@", error.localizedDescription) }
        }
    }

    func receive() async -> ConnectIncoming {
        do {
            let message = try await task.receive()
            switch message {
            case .string(let text): return .text(text)
            case .data(let data): return .binary(data)
            @unknown default: return .closed("unknown message")
            }
        } catch {
            return .closed(error.localizedDescription)
        }
    }

    func close(reason: String) {
        task.cancel(with: .goingAway, reason: Data(reason.utf8))
    }
}

/// The listening transport: a connection `NWListener` already upgraded to a
/// WebSocket. Messages are typed by their WebSocket opcode.
final class ConnectNWConnectionTransport: ConnectTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var queue: [ConnectIncoming] = []
    private var waiter: CheckedContinuation<ConnectIncoming, Never>?
    private var finished = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    func start(queue: DispatchQueue) {
        connection.start(queue: queue)
        receiveNext()
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, context, isComplete, error in
            guard let self else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            let item: ConnectIncoming
            if let error {
                item = .closed(error.localizedDescription)
            } else if metadata?.opcode == .close {
                item = .closed("closed by peer")
            } else if let data, !data.isEmpty {
                item = metadata?.opcode == .text
                    ? .text(String(data: data, encoding: .utf8) ?? "")
                    : .binary(data)
            } else if isComplete {
                item = .closed("closed")
            } else {
                item = .binary(Data())
            }
            self.deliver(item)
            if case .closed = item {
                return
            }
            self.receiveNext()
        }
    }

    private func deliver(_ item: ConnectIncoming) {
        lock.lock()
        if case .closed = item { finished = true }
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: item)
        } else {
            queue.append(item)
            lock.unlock()
        }
    }

    func receive() async -> ConnectIncoming {
        await withCheckedContinuation { continuation in
            lock.lock()
            if !queue.isEmpty {
                let item = queue.removeFirst()
                lock.unlock()
                continuation.resume(returning: item)
            } else if finished {
                lock.unlock()
                continuation.resume(returning: .closed("closed"))
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func sendText(_ text: String) {
        send(Data(text.utf8), opcode: .text)
    }

    func sendBinary(_ data: Data) {
        send(data, opcode: .binary)
    }

    private func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "connect", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true,
                        completion: .contentProcessed { error in
            if let error { NSLog("[BitChord] Connect send failed: %@", error.localizedDescription) }
        })
    }

    func close(reason: String) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = .protocolCode(.normalClosure)
        let context = NWConnection.ContentContext(identifier: "connect", metadata: [metadata])
        connection.send(content: Data(reason.utf8), contentContext: context, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }
}

// MARK: - Handshake errors

enum ConnectHandshakeError: Error, CustomStringConvertible {
    case unreachable(String)
    case timeout
    case protocolError
    case version(Int)
    case unpaired
    case declined
    case busy
    case closed(String)

    var description: String {
        switch self {
        case .unreachable(let why): return String(localized: "unreachable: \(why)")
        case .timeout: return String(localized: "timed out")
        case .protocolError: return String(localized: "protocol error")
        case .version(let v): return String(localized: "the peer speaks Connect v\(v)")
        case .unpaired: return String(localized: "not paired")
        case .declined: return String(localized: "pairing declined")
        case .busy: return String(localized: "the peer is busy")
        case .closed(let reason): return String(localized: "closed: \(reason)")
        }
    }
}

// MARK: - Handshake helpers

/// Waits for the next frame, failing with `.timeout` when none arrives in time.
private func nextFrame(_ transport: ConnectTransport, timeout: TimeInterval) async throws -> ConnectIncoming {
    try await withThrowingTaskGroup(of: ConnectIncoming.self, returning: ConnectIncoming.self) { group in
        group.addTask { await transport.receive() }
        group.addTask {
            try await Task.sleep(for: .seconds(timeout))
            throw ConnectHandshakeError.timeout
        }
        guard let first = try await group.next() else {
            throw ConnectHandshakeError.closed("no frame")
        }
        group.cancelAll()
        return first
    }
}

/// Maps a failed handshake frame to the error it carries, as `link.ts` does.
private func failFrom(_ item: ConnectIncoming) -> ConnectHandshakeError {
    if case let .closed(reason) = item { return .closed(reason) }
    if case let .text(text) = item,
       let data = text.data(using: .utf8),
       case let .error(error)? = ConnectMessage.decode(from: data) {
        switch error.code {
        case "version": return .version(0)
        case "unpaired": return .unpaired
        case "declined": return .declined
        case "busy": return .busy
        default: return .protocolError
        }
    }
    return .protocolError
}

private func sendError(_ transport: ConnectTransport, code: String, message: String? = nil) {
    guard let json = ConnectWire.encode(ConnectError(code: code, message: message)) else { return }
    transport.sendText(json)
}

// MARK: - Dialling

struct ConnectGreeting {
    let transport: ConnectTransport
    let peerHello: ConnectHello
    /// The dialler's hello nonce.
    let clientNonce: Data
    /// The listener's hello nonce.
    let serverNonce: Data
}

enum ConnectDialer {
    /// Opens the socket and says hello; the listener's hello comes back.
    static func greet(host: String, port: UInt16, timeout: TimeInterval = 5) async throws -> ConnectGreeting {
        guard let transport = ConnectURLSessionTransport(host: host, port: port) else {
            throw ConnectHandshakeError.unreachable("bad host")
        }
        transport.start()
        let clientNonce = ConnectCrypto.nonce()
        guard let helloJSON = ConnectWire.encode(ConnectIdentity.hello(nonce: clientNonce)) else {
            transport.close(reason: "bye")
            throw ConnectHandshakeError.protocolError
        }
        transport.sendText(helloJSON)

        let answer = try await nextFrame(transport, timeout: timeout)
        guard case let .text(text) = answer,
              let data = text.data(using: .utf8),
              case let .hello(peerHello)? = ConnectMessage.decode(from: data) else {
            transport.close(reason: "bye")
            throw failFrom(answer)
        }
        guard peerHello.v == ConnectProtocol.version else {
            transport.close(reason: "bye")
            throw ConnectHandshakeError.version(peerHello.v)
        }
        guard let serverNonce = Data(base64Encoded: peerHello.nonce) else {
            transport.close(reason: "bye")
            throw ConnectHandshakeError.protocolError
        }
        return ConnectGreeting(
            transport: transport, peerHello: peerHello,
            clientNonce: clientNonce, serverNonce: serverNonce
        )
    }
}

// MARK: - A live link

/// A sealed session with one peer, in either role.
final class ConnectLink: @unchecked Sendable {
    let peerHello: ConnectHello
    private let transport: ConnectTransport
    private let channel: ConnectChannel
    private let lock = NSLock()
    private var closed = false

    /// Called on the read loop's task for every session message but ping,
    /// which is answered here.
    var onMessage: (@Sendable (ConnectMessage) -> Void)?
    var onClosed: (@Sendable (String) -> Void)?

    fileprivate init(transport: ConnectTransport, channel: ConnectChannel, peerHello: ConnectHello) {
        self.transport = transport
        self.channel = channel
        self.peerHello = peerHello
    }

    // ---- dialler side --------------------------------------------------------

    /// A known peer: both sides prove the key with a sealed Ready.
    static func resume(greeting: ConnectGreeting, key: Data) async throws -> ConnectLink {
        guard greeting.peerHello.known == true else {
            greeting.transport.close(reason: "bye")
            throw ConnectHandshakeError.unpaired
        }
        let (c2s, s2c) = ConnectCrypto.sessionKeys(
            key: key, clientNonce: greeting.clientNonce, serverNonce: greeting.serverNonce
        )
        let channel = ConnectChannel(sendKey: c2s, receiveKey: s2c)
        guard let readyJSON = ConnectWire.encodeData(ConnectReady(name: ConnectIdentity.name)) else {
            greeting.transport.close(reason: "bye")
            throw ConnectHandshakeError.protocolError
        }
        greeting.transport.sendBinary(channel.seal(readyJSON))

        let answer = try await nextFrame(greeting.transport, timeout: 5)
        guard case let .binary(bytes) = answer,
              let plain = channel.open(bytes),
              case .ready? = ConnectMessage.decode(from: plain) else {
            greeting.transport.close(reason: "bye")
            throw ConnectHandshakeError.unpaired
        }
        return ConnectLink(transport: greeting.transport, channel: channel, peerHello: greeting.peerHello)
    }

    /// A new peer: the code comparison. `onCode` fires once both sides can show
    /// the code; the listener then has 90 seconds to accept. The pairing key is
    /// handed to `onPaired` to keep before the session starts.
    static func pair(greeting: ConnectGreeting,
                     onCode: @Sendable (String) -> Void,
                     onPaired: @Sendable (Data) -> Void) async throws -> ConnectLink {
        let mine = try ConnectCrypto.generatePrivateKey()
        let myPub = ConnectCrypto.publicKeyBytes(mine)
        guard let offerJSON = ConnectWire.encode(ConnectPairOffer(pub: myPub.base64EncodedString())) else {
            greeting.transport.close(reason: "bye")
            throw ConnectHandshakeError.protocolError
        }
        greeting.transport.sendText(offerJSON)

        let offered = try await nextFrame(greeting.transport, timeout: 5)
        guard case let .text(text) = offered,
              let data = text.data(using: .utf8),
              case let .pairOffer(theirOffer)? = ConnectMessage.decode(from: data),
              let serverPub = Data(base64Encoded: theirOffer.pub) else {
            greeting.transport.close(reason: "bye")
            throw failFrom(offered)
        }

        let shared = try ConnectCrypto.agree(privateKey: mine, peerPublicBytes: serverPub)
        let script = ConnectCrypto.transcript(
            clientId: ConnectIdentity.id, serverId: greeting.peerHello.id,
            clientNonce: greeting.clientNonce, serverNonce: greeting.serverNonce,
            clientPub: myPub, serverPub: serverPub
        )
        onCode(ConnectCrypto.pairingCode(shared: shared, script: script))

        let decided = try await nextFrame(greeting.transport, timeout: 95)
        guard case let .binary(bytes) = decided else {
            greeting.transport.close(reason: "bye")
            throw failFrom(decided)
        }
        let key = ConnectCrypto.pairingKey(shared: shared, script: script)
        let (c2s, s2c) = ConnectCrypto.sessionKeys(
            key: key, clientNonce: greeting.clientNonce, serverNonce: greeting.serverNonce
        )
        let channel = ConnectChannel(sendKey: c2s, receiveKey: s2c)
        guard let plain = channel.open(bytes),
              case .ready? = ConnectMessage.decode(from: plain) else {
            greeting.transport.close(reason: "bye")
            throw ConnectHandshakeError.protocolError
        }
        onPaired(key)
        guard let readyJSON = ConnectWire.encodeData(ConnectReady(name: ConnectIdentity.name)) else {
            greeting.transport.close(reason: "bye")
            throw ConnectHandshakeError.protocolError
        }
        greeting.transport.sendBinary(channel.seal(readyJSON))
        return ConnectLink(transport: greeting.transport, channel: channel, peerHello: greeting.peerHello)
    }

    // ---- both roles ----------------------------------------------------------

    /// Seals and sends one session message. False when the link is closed.
    @discardableResult
    func send(_ message: any ConnectEncodable) -> Bool {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        guard !isClosed, let json = ConnectWire.encodeData(message) else { return false }
        transport.sendBinary(channel.seal(json))
        return true
    }

    /// Reads frames until the socket ends. Ping is answered here; everything
    /// else goes to `onMessage`.
    func startReading() {
        Task { [weak self] in
            guard let self else { return }
            while true {
                let item = await self.transport.receive()
                switch item {
                case .text:
                    // Text frames carry handshake messages only; once the
                    // session is up they mean nothing and are skipped.
                    continue
                case .binary(let bytes):
                    guard let plain = self.channel.open(bytes),
                          let message = ConnectMessage.decode(from: plain) else { continue }
                    if case let .ping(ping) = message {
                        self.send(ConnectPong(at: ping.at))
                        continue
                    }
                    self.onMessage?(message)
                case .closed(let reason):
                    self.markClosed(reason)
                    return
                }
            }
        }
    }

    func close(reason: String = "bye") {
        transport.close(reason: reason)
        markClosed(reason)
    }

    private func markClosed(_ reason: String) {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        lock.unlock()
        onClosed?(reason)
    }
}

// MARK: - Listening

/// The listening half: advertises `_bitchord._tcp` with the device's id and
/// name in the TXT record and accepts incoming WebSocket connections, so an
/// Android phone, a PC or another Apple device can dial in.
final class ConnectListener: @unchecked Sendable {
    struct Configuration {
        var port: UInt16 = ConnectProtocol.defaultPort
        /// The stored pairing key for a peer id, nil when never paired.
        var keyForPeer: (String) -> Data? = { _ in nil }
        var saveKey: (ConnectHello, Data) -> Void = { _, _ in }
        /// True while a session is already up, so a second dialler is told
        /// `busy` instead of replacing the live link.
        var isBusy: () -> Bool = { false }
        /// A dialler is pairing. The completion must be called exactly once
        /// with the user's decision; the manager also answers false when its
        /// own 90-second window lapses.
        var onPairingRequest: (ConnectHello, String, @escaping (Bool) -> Void) -> Void = { _, _, _ in }
        var onSession: (ConnectLink) -> Void = { _ in }
        var onError: (String) -> Void = { _ in }
    }

    private let configuration: Configuration
    private let queue = DispatchQueue(label: "app.bitchord.connect.listener")
    private var listener: NWListener?
    private var preferredPortFailed = false

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    func start() {
        guard listener == nil else { return }
        startListener(on: configuration.port)
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func startListener(on port: UInt16) {
        let parameters = NWParameters.tcp
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)

        do {
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any)
            var txtRecord = NWTXTRecord()
            txtRecord["id"] = ConnectIdentity.id
            txtRecord["name"] = ConnectIdentity.name
            listener.service = NWListener.Service(
                name: ConnectIdentity.name,
                type: ConnectProtocol.service,
                domain: nil,
                txtRecord: txtRecord
            )
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                if case let .failed(error) = state {
                    NSLog("[BitChord] Connect listener failed on port %d: %@", port, error.localizedDescription)
                    // The default port may be taken by another app or an older
                    // instance; an ephemeral port still advertises fine over
                    // Bonjour, which carries the real port.
                    if port == self.configuration.port, !self.preferredPortFailed {
                        self.preferredPortFailed = true
                        self.listener?.cancel()
                        self.listener = nil
                        self.startListener(on: 0)
                    } else {
                        self.configuration.onError(error.localizedDescription)
                    }
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            configuration.onError(error.localizedDescription)
        }
    }

    private func accept(_ connection: NWConnection) {
        let transport = ConnectNWConnectionTransport(connection: connection)
        transport.start(queue: queue)
        guard !configuration.isBusy() else {
            sendError(transport, code: "busy", message: "This device is already connected")
            transport.close(reason: "busy")
            return
        }
        Task { await runHandshake(transport) }
    }

    /// The listener's side of the handshake: hello, then either a sealed Ready
    /// (the dialler resuming with a stored key) or a pair offer.
    private func runHandshake(_ transport: ConnectNWConnectionTransport) async {
        let first = await (try? nextFrame(transport, timeout: 10)) ?? .closed("timeout")
        guard case let .text(text) = first,
              let data = text.data(using: .utf8),
              case let .hello(hello)? = ConnectMessage.decode(from: data) else {
            transport.close(reason: "bye")
            return
        }
        guard hello.v == ConnectProtocol.version else {
            sendError(transport, code: "version", message: "This device speaks Connect v\(hello.v)")
            transport.close(reason: "bye")
            return
        }
        guard let clientNonce = Data(base64Encoded: hello.nonce) else {
            transport.close(reason: "bye")
            return
        }

        let serverNonce = ConnectCrypto.nonce()
        let storedKey = configuration.keyForPeer(hello.id)
        guard let helloJSON = ConnectWire.encode(
            ConnectIdentity.hello(nonce: serverNonce, known: storedKey != nil)
        ) else {
            transport.close(reason: "bye")
            return
        }
        transport.sendText(helloJSON)

        let second = await (try? nextFrame(transport, timeout: 10)) ?? .closed("timeout")
        switch second {
        case .binary(let bytes):
            await resumeSession(transport, hello: hello, clientNonce: clientNonce,
                                serverNonce: serverNonce, key: storedKey, firstFrame: bytes)
        case .text(let text):
            guard let data = text.data(using: .utf8),
                  case let .pairOffer(offer)? = ConnectMessage.decode(from: data),
                  let clientPub = Data(base64Encoded: offer.pub) else {
                transport.close(reason: "bye")
                return
            }
            await pairSession(transport, hello: hello, clientNonce: clientNonce,
                              serverNonce: serverNonce, clientPub: clientPub)
        default:
            transport.close(reason: "bye")
        }
    }

    /// The dialler already holds a key: its first sealed frame must be a Ready
    /// that opens under it.
    private func resumeSession(_ transport: ConnectNWConnectionTransport, hello: ConnectHello,
                               clientNonce: Data, serverNonce: Data, key: Data?,
                               firstFrame: Data) async {
        guard let key else {
            sendError(transport, code: "unpaired")
            transport.close(reason: "bye")
            return
        }
        let (c2s, s2c) = ConnectCrypto.sessionKeys(key: key, clientNonce: clientNonce, serverNonce: serverNonce)
        let channel = ConnectChannel(sendKey: s2c, receiveKey: c2s)
        guard let plain = channel.open(firstFrame),
              case .ready? = ConnectMessage.decode(from: plain) else {
            // A stale key on the dialler's side: it can pair again.
            sendError(transport, code: "unpaired")
            transport.close(reason: "bye")
            return
        }
        guard let readyJSON = ConnectWire.encodeData(ConnectReady(name: ConnectIdentity.name)) else {
            transport.close(reason: "bye")
            return
        }
        transport.sendBinary(channel.seal(readyJSON))
        configuration.onSession(ConnectLink(transport: transport, channel: channel, peerHello: hello))
    }

    /// A new dialler: offer a key, show the code, and wait for the user.
    private func pairSession(_ transport: ConnectNWConnectionTransport, hello: ConnectHello,
                             clientNonce: Data, serverNonce: Data, clientPub: Data) async {
        guard let mine = try? ConnectCrypto.generatePrivateKey() else {
            transport.close(reason: "bye")
            return
        }
        let myPub = ConnectCrypto.publicKeyBytes(mine)
        guard let shared = try? ConnectCrypto.agree(privateKey: mine, peerPublicBytes: clientPub) else {
            transport.close(reason: "bye")
            return
        }
        let script = ConnectCrypto.transcript(
            clientId: hello.id, serverId: ConnectIdentity.id,
            clientNonce: clientNonce, serverNonce: serverNonce,
            clientPub: clientPub, serverPub: myPub
        )
        let code = ConnectCrypto.pairingCode(shared: shared, script: script)
        guard let offerJSON = ConnectWire.encode(ConnectPairOffer(pub: myPub.base64EncodedString())) else {
            transport.close(reason: "bye")
            return
        }
        transport.sendText(offerJSON)

        let accepted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            configuration.onPairingRequest(hello, code) { decision in
                continuation.resume(returning: decision)
            }
        }
        guard accepted else {
            sendError(transport, code: "declined")
            transport.close(reason: "bye")
            return
        }

        let key = ConnectCrypto.pairingKey(shared: shared, script: script)
        let (c2s, s2c) = ConnectCrypto.sessionKeys(key: key, clientNonce: clientNonce, serverNonce: serverNonce)
        let channel = ConnectChannel(sendKey: s2c, receiveKey: c2s)
        guard let readyJSON = ConnectWire.encodeData(ConnectReady(name: ConnectIdentity.name)) else {
            transport.close(reason: "bye")
            return
        }
        transport.sendBinary(channel.seal(readyJSON))

        // The dialler proves it derived the same key with its own sealed Ready.
        let decided = await (try? nextFrame(transport, timeout: 10)) ?? .closed("timeout")
        guard case let .binary(bytes) = decided,
              let plain = channel.open(bytes),
              case .ready? = ConnectMessage.decode(from: plain) else {
            transport.close(reason: "bye")
            return
        }
        configuration.saveKey(hello, key)
        configuration.onSession(ConnectLink(transport: transport, channel: channel, peerHello: hello))
    }
}
