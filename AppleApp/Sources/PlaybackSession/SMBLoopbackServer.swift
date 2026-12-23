import Foundation
import Network

#if os(iOS) || SMB_DIRECT_TEST
#if os(iOS)
import UIKit
#endif

/// Serves files from an SMB share to the Rust engine over loopback HTTP.
///
/// The engine cannot read SMB — it reads files and HTTP URLs. On iPhone and
/// iPad, where apps cannot mount shares, this listener bridges the two: it
/// binds to the loopback interface only, on a port the system picks, under a
/// random 128-bit path token minted per launch, and answers GET and HEAD with
/// Range support.
///
/// ## Paths
///
/// The server has no basePath. Every path it receives is share-relative from
/// the share root; the share record's folder is already part of that path.
///
/// ## Reads
///
/// The file is opened once per HTTP request and closed at the end —
/// also on failure, cancellation or client disconnect. When the HTTP client
/// disconnects mid-stream, reading from SMB stops immediately. An empty file
/// answers 200 with Content-Length: 0.
final class SMBLoopbackServer: @unchecked Sendable {
    private static let piece: Int64 = 256 * 1024

    private let queue = DispatchQueue(label: "app.bitchord.smb.loopback")
    private let lock = NSLock()
    private var listener: NWListener?
    /// recordID -> client. The path in each request is share-relative.
    private var clients: [String: SMBDirectClient] = [:]
    private(set) var token = ""
    private(set) var port: UInt16 = 0
    private var reviving: Task<Void, Never>?
    #if os(iOS)
    private var foreground: NSObjectProtocol?
    #endif

    init() {}

    // MARK: - Lifecycle

    /// Start listening on the loopback interface. Returns once there is a port.
    func start() async throws {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw SMBError.unreachable
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        lock.withLock { self.token = token }
        try await listen(on: .any)
        #if os(iOS)
        foreground = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { await self?.ensureAlive() }
        }
        #endif
    }

    private func listen(on requested: NWEndpoint.Port) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        // The port may still be held by the connections of the listener before.
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: requested)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var waiting: CheckedContinuation<Void, Error>? = continuation
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    waiting?.resume(); waiting = nil
                case .failed(let error):
                    listener?.cancel()
                    if let starting = waiting {
                        starting.resume(throwing: error); waiting = nil
                    } else if let self {
                        Task { await self.ensureAlive() }
                    }
                case .cancelled:
                    waiting?.resume(throwing: CancellationError()); waiting = nil
                default: break
                }
            }
            listener.start(queue: queue)
        }
        lock.withLock {
            self.listener?.cancel()
            self.listener = listener
            port = listener.port?.rawValue ?? 0
        }
    }

    /// Connects to itself, because iOS can take the socket of a suspended app
    /// without the listener being told, and starts again if nobody answers: on
    /// the same port with the same token, so the address the engine already
    /// has keeps working.
    func ensureAlive() async {
        let task = lock.withLock { () -> Task<Void, Never> in
            if let reviving { return reviving }
            let task = Task {
                await revive()
                lock.withLock { reviving = nil }
            }
            reviving = task
            return task
        }
        await task.value
    }

    private func revive() async {
        let (port, running) = lock.withLock { (port, listener != nil) }
        guard running, port > 0, let endpoint = NWEndpoint.Port(rawValue: port) else { return }
        if await answers(endpoint) { return }
        lock.withLock { listener?.cancel() }
        for _ in 0..<5 {
            if (try? await listen(on: endpoint)) != nil { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        // Someone else has the port now. A new one at least serves the next track.
        try? await listen(on: .any)
    }

    private func answers(_ port: NWEndpoint.Port) async -> Bool {
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        defer { connection.cancel() }
        return await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Bool, Never>? = continuation
            // Everything on one queue, so only the first answer counts.
            let settle = { (alive: Bool) in waiting?.resume(returning: alive); waiting = nil }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: settle(true)
                case .waiting, .failed, .cancelled: settle(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1) { settle(false) }
        }
    }

    func stop() {
        #if os(iOS)
        if let foreground { NotificationCenter.default.removeObserver(foreground) }
        #endif
        lock.withLock {
            listener?.cancel()
            listener = nil
            clients = [:]
        }
    }

    #if SMB_DIRECT_TEST
    /// What a suspension does: the socket is gone, the object is not.
    func loseSocket() { lock.withLock { listener }?.cancel() }
    #endif

    // MARK: - Share registration

    /// Registers a share record's client. The recordID is the share record's
    /// own UUID — two folders of one share are two records with two clients.
    func register(recordID: String, client: SMBDirectClient) {
        lock.withLock { clients[recordID] = client }
    }

    func unregister(recordID: String) {
        lock.withLock { clients.removeValue(forKey: recordID) }
    }

    /// The loopback URL for a track on a registered share.
    ///
    /// The path is `/token/recordID/shareRelativePath` where recordID is the
    /// share record's UUID (URL-safe) and the path is percent-encoded per
    /// segment. The record ID and path are stable across launches; the token
    /// and port are not, which is why queue entries store the `smb://` source
    /// and resolve here at load time.
    func url(for recordID: String, path: String) async -> String? {
        await ensureAlive()
        let currentPort = lock.withLock { port }
        let currentToken = lock.withLock { token }
        guard currentPort > 0, !currentToken.isEmpty else { return nil }
        let encodedPath = path.split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        return "http://127.0.0.1:\(currentPort)/\(currentToken)/\(recordID)/\(encodedPath)"
    }

    // MARK: - Requests

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { return connection.cancel() }
            let buffer = buffer + (data ?? Data())
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                Task {
                    await self.answer(connection, head)
                    connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { _ in connection.cancel() })
                }
            } else if isComplete || buffer.count > 65_536 {
                connection.cancel()
            } else {
                self.read(connection, buffer)
            }
        }
    }

    private func answer(_ connection: NWConnection, _ head: String) async {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        guard request.count >= 2 else { return await reply(connection, 400) }
        let method = request[0]
        guard method == "GET" || method == "HEAD" else { return await reply(connection, 405) }

        // Path: /token/recordID/share/relative/path
        let rawPath = String(request[1]).split(separator: "?").first.map(String.init) ?? String(request[1])
        let segments = rawPath.split(separator: "/").map(String.init)
        let currentToken = lock.withLock { token }
        guard segments.count >= 3, segments[0] == currentToken else {
            return await reply(connection, 404)
        }
        let recordID = segments[1]
        let relativePath = segments.dropFirst(2)
            .map { $0.removingPercentEncoding ?? $0 }
            .joined(separator: "/")

        let client = lock.withLock { clients[recordID] }
        guard let client else { return await reply(connection, 404) }

        let file: SMBDirectClient.OpenFile
        do {
            file = try await client.open(relativePath)
        } catch SMBError.noSuchFile {
            return await reply(connection, 404)
        } catch {
            return await reply(connection, 502)
        }
        let size = file.size

        // Stop reading from SMB when the client disconnects mid-stream.
        let disconnected = LockedBool()
        connection.stateUpdateHandler = { state in
            if case .failed = state { disconnected.value = true }
            if case .cancelled = state { disconnected.value = true }
        }

        defer {
            Task { await client.close(file) }
        }

        // An empty file is 200 with length 0, not an error.
        if size == 0 {
            let headers = ["Content-Type": contentType(for: relativePath),
                           "Content-Length": "0", "Accept-Ranges": "bytes"]
            _ = await write(connection, head: 200, headers)
            return
        }

        let range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces) }

        var headers = ["Content-Type": contentType(for: relativePath)]
        let span: ClosedRange<Int64>
        let status: Int
        switch Self.parseRange(range, size: Int64(size)) {
        case .whole:
            (status, span) = (200, 0...(Int64(size) - 1))
        case .part(let part):
            (status, span) = (206, part)
            headers["Content-Range"] = "bytes \(part.lowerBound)-\(part.upperBound)/\(size)"
        case .unsatisfiable:
            return await reply(connection, 416, ["Content-Range": "bytes */\(size)"])
        }
        headers["Content-Length"] = String(span.count)
        headers["Accept-Ranges"] = "bytes"
        guard await write(connection, head: status, headers), method == "GET" else { return }

        // Stream the range in bounded pieces from the one open file.
        var next = span.lowerBound
        while next <= span.upperBound {
            if disconnected.value { return connection.forceCancel() }
            let until = min(next + Self.piece - 1, span.upperBound)
            let length = UInt32(until - next + 1)
            let data: Data
            do {
                data = try await client.read(file, offset: UInt64(next), length: length)
            } catch {
                return connection.forceCancel()
            }
            guard !data.isEmpty, await write(connection, data) else {
                return connection.forceCancel()
            }
            next += Int64(data.count)
            if data.count < length { break }
        }
    }

    // MARK: - Range parsing (same semantics as CastHTTPServer)

    enum ByteRange: Equatable {
        case whole
        case part(ClosedRange<Int64>)
        case unsatisfiable
    }

    static func parseRange(_ header: String?, size: Int64) -> ByteRange {
        guard let header else { return .whole }
        let spec = header.lowercased().replacingOccurrences(of: " ", with: "")
        guard spec.hasPrefix("bytes="), !spec.contains(",") else { return .whole }
        let ends = spec.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard ends.count == 2 else { return .whole }
        if ends[0].isEmpty {
            guard let last = Int64(ends[1]), last > 0 else { return .unsatisfiable }
            return .part(max(0, size - last)...(size - 1))
        }
        guard let start = Int64(ends[0]), start < size else { return .unsatisfiable }
        guard !ends[1].isEmpty else { return .part(start...(size - 1)) }
        guard let end = Int64(ends[1]), end >= start else { return .unsatisfiable }
        return .part(start...min(end, size - 1))
    }

    // MARK: - Writing

    private func reply(_ connection: NWConnection, _ status: Int, _ headers: [String: String] = [:]) async {
        _ = await write(connection, head: status, headers.merging(["Content-Length": "0"]) { a, _ in a })
    }

    private func write(_ connection: NWConnection, head status: Int, _ headers: [String: String]) async -> Bool {
        var text = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
        let common = ["Cache-Control": "no-store", "Connection": "close"]
        for (key, value) in common.merging(headers, uniquingKeysWith: { $1 }) { text += "\(key): \(value)\r\n" }
        return await write(connection, Data((text + "\r\n").utf8))
    }

    private func write(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) })
        }
    }

    private func contentType(for path: String) -> String {
        switch path.split(separator: ".").last.map({ String($0).lowercased() }) ?? "" {
        case "mp3": "audio/mpeg"
        case "m4a", "mp4": "audio/mp4"
        case "flac": "audio/flac"
        case "ogg", "opus": "audio/ogg"
        case "aac": "audio/aac"
        case "wav": "audio/wav"
        case "webm": "audio/webm"
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "webp": "image/webp"
        default: "application/octet-stream"
        }
    }
}

/// A thread-safe boolean for the disconnect flag.
private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

#endif
