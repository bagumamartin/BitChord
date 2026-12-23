import Foundation
import Network

/// The TLS socket to one receiver: frames in and out, and the heartbeat.
///
/// Cast devices present self-signed certificates, so this connection accepts
/// whatever the peer offers. The exception lives on these TLS options alone.
///
/// Its own state stays on its queue; `onMessage` and `onClose` are delivered
/// on `delivery`, the main queue in the app.
final class CastConnection: CastSessionTransport, @unchecked Sendable {
    private let endpoint: NWEndpoint
    private let sourceId: String
    private let delivery: DispatchQueue
    private let queue = DispatchQueue(label: "app.bitchord.cast.connection")
    private var connection: NWConnection?
    private var decoder = CastFrame.Decoder()
    private var heartbeat: DispatchSourceTimer?
    private var missedPongs = 0
    private var ended = false
    private let lock = NSLock()
    private var address: String?

    var onMessage: ((CastMessage) -> Void)?
    var onClose: ((Error?) -> Void)?

    init(to endpoint: NWEndpoint, sourceId: String, delivery: DispatchQueue = .main) {
        self.endpoint = endpoint
        self.sourceId = sourceId
        self.delivery = delivery
    }

    /// This device's address on the network the receiver is on: the one the
    /// receiver can fetch from. Known once connected.
    var localAddress: String? { lock.withLock { address } }

    /// Dial. Anything sent from here on is held until the socket is up.
    func start() {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, queue)
        let parameters = NWParameters(tls: tls)
        // The receiver is handed an address to fetch from, and an IPv6
        // link-local one means nothing without this device's own interface.
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: endpoint, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self else { return }
            switch state {
            case .ready:
                if case let .hostPort(host, _)? = connection?.currentPath?.localEndpoint {
                    let text = "\(host)".split(separator: "%").first.map(String.init)
                    self.lock.withLock { self.address = text }
                }
                self.startHeartbeat()
                self.receiveNext()
            case .failed(let error): self.finish(error)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ message: CastMessage) {
        connection?.send(content: CastFrame.encode(message), completion: .contentProcessed { [weak self] error in
            if let error { self?.finish(error) }
        })
    }

    /// Closes after what has been sent has left.
    func close() {
        queue.async { [self] in
            guard !ended else { return }
            ended = true
            heartbeat?.cancel()
            connection?.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in
                connection?.cancel()
            })
        }
    }

    private func receiveNext() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.ended else { return }
            if let data, !data.isEmpty {
                let messages = self.decoder.append(data)
                for message in messages { self.incoming(message) }
                if self.decoder.failed { return self.finish(CastConnectionError.malformedFrame) }
            }
            if let error { return self.finish(error) }
            if isComplete { return self.finish(nil) }
            self.receiveNext()
        }
    }

    private func incoming(_ message: CastMessage) {
        missedPongs = 0
        if message.namespace == CastNamespace.heartbeat {
            if CastJSON.decode(CastHeartbeatPayload.self, from: message.payloadUtf8)?.type == "PING" {
                beat("PONG", to: message.sourceId)
            }
            return
        }
        delivery.async { self.onMessage?(message) }
    }

    private func beat(_ type: String, to destination: String) {
        send(CastMessage(sourceId: sourceId, destinationId: destination, namespace: CastNamespace.heartbeat,
                         payloadType: .string, payloadUtf8: CastJSON.encode(CastHeartbeatPayload(type: type))))
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.missedPongs < 3 else { return self.finish(CastConnectionError.heartbeatLost) }
            self.missedPongs += 1
            self.beat("PING", to: CastDestination.receiver)
        }
        heartbeat = timer
        timer.resume()
    }

    private func finish(_ error: Error?) {
        guard !ended else { return }
        ended = true
        heartbeat?.cancel()
        connection?.cancel()
        delivery.async { self.onClose?(error) }
    }
}

enum CastConnectionError: Error, LocalizedError {
    case malformedFrame, heartbeatLost, refused, timedOut

    var errorDescription: String? { String(localized: "The device stopped answering.") }
}
