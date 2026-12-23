import Foundation
import Network

/// Hands a receiver audio it cannot reach by itself: a file on this device, or
/// a stream that needs the app's own headers or proxy.
///
/// Listens on the local network, on a port the system picks, under a random
/// 128-bit path made for each session, and answers only for the tracks it has
/// been given. It speaks what a media player asks for: GET and HEAD, with
/// ranges. Audio goes out in pieces as the receiver takes it, so neither a
/// large file nor a long stream is ever held in memory.
final class CastHTTPServer: @unchecked Sendable {
    struct Track: Sendable {
        enum Source: Sendable {
            case file(String)
            case remote(URL, headers: [String: String])
        }
        let source: Source
        let contentType: String
    }

    private static let piece: Int64 = 512 * 1024

    private let queue = DispatchQueue(label: "app.bitchord.cast.http")
    private let session: @Sendable (URL) -> URLSession?
    private let lock = NSLock()
    private var listener: NWListener?
    private var tracks: [String: Track] = [:]
    private var latest = ""
    private(set) var token = ""

    /// `session` picks how a remote address is fetched, nil to refuse: a stream
    /// goes through the same proxy here as it does when played here.
    init(session: @escaping @Sendable (URL) -> URLSession?) { self.session = session }

    /// Start listening. Returns once there is a port to hand out.
    func start() async throws -> UInt16 {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw CastConnectionError.refused
        }
        token = bytes.map { String(format: "%02x", $0) }.joined()
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        return try await withCheckedThrowingContinuation { continuation in
            var waiting: CheckedContinuation<UInt16, Error>? = continuation
            // Runs on `queue` alone, so `waiting` is only ever answered once.
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready: waiting?.resume(returning: listener?.port?.rawValue ?? 0); waiting = nil
                case .failed(let error): waiting?.resume(throwing: error); waiting = nil
                case .cancelled: waiting?.resume(throwing: CancellationError()); waiting = nil
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        lock.withLock { tracks = [:] }
    }

    /// Serve `track` and nothing else from now on, except the one before it,
    /// which a receiver may still be reading. Returns its path.
    func serve(_ track: Track) -> String {
        let name = UUID().uuidString
        lock.withLock {
            if tracks.count > 1 { tracks = tracks.filter { $0.key == latest } }
            tracks[name] = track
            latest = name
        }
        return "/\(token)/\(name)"
    }

    // MARK: Requests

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
        if method == "OPTIONS" { return await reply(connection, 204) }
        guard method == "GET" || method == "HEAD" else { return await reply(connection, 405) }
        let path = request[1].split(separator: "/")
        guard path.count == 2, path[0] == token,
              let track = lock.withLock({ tracks[String(path[1])] }) else { return await reply(connection, 404) }

        let reader: ByteReader
        do { reader = try await open(track.source) } catch { return await reply(connection, 502) }
        defer { reader.close() }
        let range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces) }
        var headers = ["Content-Type": track.contentType]
        let span: ClosedRange<Int64>
        let status: Int
        switch Self.parseRange(range, size: reader.size) {
        case .whole: (status, span) = (200, 0...(reader.size - 1))
        case .part(let part):
            (status, span) = (206, part)
            headers["Content-Range"] = "bytes \(part.lowerBound)-\(part.upperBound)/\(reader.size)"
        case .unsatisfiable:
            return await reply(connection, 416, ["Content-Range": "bytes */\(reader.size)"])
        }
        headers["Content-Length"] = String(span.count)
        guard await write(connection, head: status, headers), method == "GET" else { return }
        var next = span.lowerBound
        while next <= span.upperBound {
            let until = min(next + Self.piece - 1, span.upperBound)
            guard let data = try? await reader.read(next...until), !data.isEmpty,
                  await write(connection, data) else { return connection.forceCancel() }
            next += Int64(data.count)
        }
    }

    // MARK: Reading

    private struct ByteReader {
        let size: Int64
        /// Up to the whole range; never past it.
        let read: (ClosedRange<Int64>) async throws -> Data
        var close: () -> Void = {}
    }

    private func open(_ source: Track.Source) async throws -> ByteReader {
        switch source {
        case .file(let path):
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            let file = CastGrowingFile(path: path)
            let size = try await file.size()
            guard size > 0 else { throw CocoaError(.fileReadCorruptFile) }
            return ByteReader(size: size, read: { range in
                try await file.wait(for: range.lowerBound)
                try handle.seek(toOffset: UInt64(range.lowerBound))
                return try handle.read(upToCount: range.count) ?? Data()
            }, close: { try? handle.close() })
        case .remote(let url, let headers):
            guard let session = session(url) else { throw URLError(.cannotConnectToHost) }
            func fetch(_ range: ClosedRange<Int64>) async throws -> (Data, Int64) {
                var request = URLRequest(url: url)
                headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
                request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
                request.cachePolicy = .reloadIgnoringLocalCacheData
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                      let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int64($0) }),
                      total > 0 else { throw URLError(.badServerResponse) }
                return (data, total)
            }
            let size = try await fetch(0...1).1
            return ByteReader(size: size, read: { try await fetch($0).0 })
        }
    }

    enum ByteRange: Equatable {
        case whole
        case part(ClosedRange<Int64>)
        case unsatisfiable
    }

    /// `bytes=0-499`, `bytes=500-` or `bytes=-500` against a known size.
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

    // MARK: Writing

    private func reply(_ connection: NWConnection, _ status: Int, _ headers: [String: String] = [:]) async {
        _ = await write(connection, head: status, headers.merging(["Content-Length": "0"]) { a, _ in a })
    }

    private func write(_ connection: NWConnection, head status: Int, _ headers: [String: String]) async -> Bool {
        var text = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
        // The receiver's player is a web page: without these it may not read
        // the answer, or see how long the track is.
        let common = ["Accept-Ranges": "bytes", "Access-Control-Allow-Origin": "*",
                      "Access-Control-Allow-Headers": "*", "Access-Control-Expose-Headers": "Content-Length, Content-Range",
                      "Cache-Control": "no-store", "Connection": "close"]
        for (key, value) in common.merging(headers, uniquingKeysWith: { $1 }) { text += "\(key): \(value)\r\n" }
        return await write(connection, Data((text + "\r\n").utf8))
    }

    private func write(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) })
        }
    }
}
