import Foundation

#if os(iOS) || SMB_DIRECT_TEST
import SMBClient

/// One SMB server connection on iPhone and iPad, where apps cannot mount.
///
/// Wraps the MIT-licensed `SMBClient` package (kishikawakatsumi/SMBClient,
/// pinned at 0.3.1), which speaks SMB 2.0.2 and 2.1. A server that insists on
/// SMB 3 encryption is reported as unsupported.
///
/// The package keeps one TCP connection and is not safe to call from two tasks
/// at once, so every operation on a connection runs one after another
/// (`Connection.run`). An actor alone does not do that: it lets another caller
/// in at every `await`.
///
/// When the connection turns out dead (the server slept, the Wi-Fi changed,
/// iOS suspended the app) the operation is tried once more on a new one. A
/// real answer from the server, such as a refused password, never is:
/// repeating it is how accounts get locked.
actor SMBDirectClient {
    /// One entry in a directory listing. The path is share-relative from the
    /// share root, forward slashes.
    struct Entry: Sendable {
        let path: String
        let isDirectory: Bool
        let size: UInt64
    }

    /// A file opened once and read many times. It belongs to the connection it
    /// was opened on.
    struct OpenFile {
        let size: UInt64
        fileprivate let reader: FileReader
        fileprivate let connection: Connection
    }

    /// One TCP connection, used by one operation at a time.
    fileprivate final class Connection: @unchecked Sendable {
        let smb: SMBClient
        private let lock = NSLock()
        private var last: Task<Void, Never>?

        init(host: String, port: UInt16) {
            smb = SMBClient(host: host, port: Int(port))
        }

        /// Runs `operation` after those already waiting. One that takes longer
        /// than `limit` has its connection closed under it: the package waits
        /// for an answer without a limit of its own and ignores cancellation,
        /// and closing the socket is what makes it return.
        func run<T>(limit: Duration, _ operation: @escaping (SMBClient) async throws -> T) async throws -> T {
            let task: Task<T, Error> = lock.withLock {
                let previous = last
                let task = Task { [smb] in
                    await previous?.value
                    let expired = Expiry()
                    let timer = Task {
                        try await Task.sleep(for: limit)
                        expired.set()
                        smb.session.disconnect()
                    }
                    defer { timer.cancel() }
                    do {
                        return try await operation(smb)
                    } catch {
                        throw expired.isSet ? SMBError.timedOut : error
                    }
                }
                last = Task { _ = try? await task.value }
                return task
            }
            return try await task.value
        }

        func close() { smb.session.disconnect() }
    }

    private final class Expiry: @unchecked Sendable {
        private let lock = NSLock()
        private var expired = false
        func set() { lock.withLock { expired = true } }
        var isSet: Bool { lock.withLock { expired } }
    }

    private let host: String
    private let port: UInt16
    private let share: String
    private let username: String
    private let password: String
    private let domain: String?

    private var connection: Connection?
    private var connecting: Task<Connection, Error>?
    /// Goes up with every `invalidate()`, so an operation cut off by it is not
    /// taken for a lost connection and tried again.
    private var invalidations = 0

    private static let connectLimit: Duration = .seconds(10)
    private static let readLimit: Duration = .seconds(15)

    #if SMB_DIRECT_TEST
    private(set) var connectionsMade = 0
    private(set) var filesOpened = 0
    #endif

    /// `share` may be empty, for a connection that only lists the shares.
    init(host: String, port: UInt16, share: String,
         username: String, password: String, domain: String?) {
        self.host = host
        self.port = port
        self.share = share
        self.username = username
        self.password = password
        self.domain = domain
    }

    /// Closes the connection. The next call opens a new one.
    func invalidate() {
        invalidations += 1
        connecting?.cancel()
        connecting = nil
        connection?.close()
        connection = nil
    }

    // MARK: - Connection

    private func connected() async throws -> Connection {
        if let connection { return connection }
        if let connecting { return try await connecting.value }
        #if SMB_DIRECT_TEST
        connectionsMade += 1
        #endif
        let task = Task { [host, port, share, username, password, domain] in
            try await Self.connect(host: host, port: port, share: share,
                                   username: username, password: password, domain: domain)
        }
        connecting = task
        do {
            let made = try await task.value
            guard !task.isCancelled else {
                made.close()
                throw CancellationError()
            }
            connection = made
            connecting = nil
            return made
        } catch {
            if connecting == task { connecting = nil }
            throw error
        }
    }

    private static func connect(host: String, port: UInt16, share: String, username: String,
                                password: String, domain: String?) async throws -> Connection {
        func attempt(_ username: String?, _ password: String?) async throws -> Connection {
            let connection = Connection(host: host, port: port)
            do {
                try await connection.run(limit: connectLimit) { smb in
                    try await smb.login(username: username, password: password, domain: domain)
                    if !share.isEmpty { try await smb.connectShare(share) }
                }
                return connection
            } catch {
                connection.close()
                throw mapError(error)
            }
        }
        guard username.isEmpty, password.isEmpty else {
            return try await attempt(username.isEmpty ? nil : username, password.isEmpty ? nil : password)
        }
        // Some servers know a guest by name and some only without one. The
        // second try needs a connection of its own: the first one's login failed.
        do {
            return try await attempt("guest", "")
        } catch let error as SMBError where !error.isTransport {
            return try await attempt(nil, nil)
        }
    }

    private func drop(_ dead: Connection) {
        dead.close()
        // Another operation may have replaced it already.
        if connection === dead { connection = nil }
    }

    private func perform<T>(
        limit: Duration = SMBDirectClient.readLimit,
        _ operation: @escaping (SMBClient) async throws -> T
    ) async throws -> (value: T, on: Connection) {
        let started = invalidations
        let first = try await connected()
        do {
            return (try await first.run(limit: limit, operation), first)
        } catch {
            let mapped = Self.mapError(error)
            guard mapped.isTransport, !Task.isCancelled, started == invalidations else { throw mapped }
            drop(first)
        }
        let second = try await connected()
        do {
            return (try await second.run(limit: limit, operation), second)
        } catch {
            let mapped = Self.mapError(error)
            if mapped.isTransport { drop(second) }
            throw mapped
        }
    }

    // MARK: - Listing

    /// The server's shares: disks only, without the hidden administrative ones
    /// whose names end in `$`.
    func listShares() async throws -> [String] {
        try await perform { try await $0.listShares() }.value
            .filter { $0.type == .diskTree && !$0.name.hasSuffix("$") }
            .map(\.name)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Lists one directory. `path` is share-relative; entries come back with
    /// their full share-relative paths.
    func listDirectory(_ path: String) async throws -> [Entry] {
        let files = try await perform { try await $0.listDirectory(path: path) }.value
        let prefix = path.isEmpty ? "" : path + "/"
        return files
            .filter { !$0.isHidden && !$0.isSystem && !Self.isSkippedName($0.name) }
            .map { Entry(path: prefix + $0.name, isDirectory: $0.isDirectory, size: $0.size) }
    }

    /// Names that are never library content: hidden/system entries, NAS
    /// metadata directories, AppleDouble files.
    private static func isSkippedName(_ name: String) -> Bool {
        if name.hasPrefix(".") { return true }
        let lowered = name.lowercased()
        return lowered == "@eadir" || lowered == "#recycle"
            || lowered == "@recent" || lowered == "@recycle"
    }

    /// Recursively walks the share from `basePath` (share-relative), collecting
    /// audio files and the images filed beside them. Entry paths already
    /// include `basePath` — they are share-relative from the share root.
    ///
    /// One unreadable subfolder is skipped, not fatal; only a failure of the
    /// base folder fails the scan. Directory entries only — no file contents
    /// are downloaded during a scan.
    func listLibrary(basePath: String, maxFiles: Int = 10_000) async throws
        -> (audio: [Entry], images: [Entry])
    {
        var audio: [Entry] = []
        var images: [Entry] = []
        var stack = [basePath]
        var index = 0
        var visited = Set<String>()

        while index < stack.count && audio.count < maxFiles {
            try Task.checkCancellation()
            let dir = stack[index]
            index += 1
            let key = dir.lowercased()
            guard !visited.contains(key) else { continue }
            visited.insert(key)

            let entries: [Entry]
            do {
                entries = try await listDirectory(dir)
            } catch {
                // The base folder failing fails the scan; a subfolder that
                // cannot be read is skipped.
                if dir == basePath { throw error }
                continue
            }

            for entry in entries {
                if entry.isDirectory {
                    if !visited.contains(entry.path.lowercased()) {
                        stack.append(entry.path)
                    }
                } else if SMBClientConfig.isAudioFile(entry.path) {
                    audio.append(entry)
                } else if SMBClientConfig.isImageFile(entry.path) {
                    images.append(entry)
                }
            }
        }
        return (audio, images)
    }

    // MARK: - Random-access reads

    /// Opens a file for as many reads as one request needs.
    func open(_ path: String) async throws -> OpenFile {
        let (opened, connection) = try await perform { smb in
            let reader = smb.fileReader(path: path)
            return (reader, try await reader.fileSize)
        }
        #if SMB_DIRECT_TEST
        filesOpened += 1
        #endif
        return OpenFile(size: opened.1, reader: opened.0, connection: connection)
    }

    /// Reads `length` bytes at `offset`. A connection lost here takes the open
    /// file with it, so there is no second try: the engine asks again, from
    /// where it had got to, and that opens a new one.
    func read(_ file: OpenFile, offset: UInt64, length: UInt32) async throws -> Data {
        do {
            return try await file.connection.run(limit: Self.readLimit) { _ in
                try await file.reader.read(offset: offset, length: length)
            }
        } catch {
            let mapped = Self.mapError(error)
            if mapped.isTransport { drop(file.connection) }
            throw mapped
        }
    }

    func close(_ file: OpenFile) async {
        try? await file.connection.run(limit: Self.readLimit) { _ in try await file.reader.close() }
    }

    // MARK: - Error mapping

    /// Maps the package's errors onto sentences using NTSTATUS values and
    /// error types, never English description strings.
    private static func mapError(_ error: Error) -> SMBError {
        if let known = error as? SMBError { return known }
        if error is CancellationError { return .cancelled }
        // Server status answer: read the NTSTATUS code from the header.
        if let response = error as? ErrorResponse {
            // Account restricted, password expired, disabled, locked out. The
            // package has no names for these; they are answers, not lost
            // connections, and asking again would not help the account.
            let refusals: Set<UInt32> = [0xC000006E, 0xC0000071, 0xC0000072, 0xC0000234]
            if refusals.contains(response.header.status) { return .wrongPassword }
            return mapNTStatus(NTStatus(response.header.status))
        }
        // Transport-level failure from the package's own connection.
        if let connectionError = error as? ConnectionError {
            switch connectionError {
            case .cancelled:
                return .cancelled
            default:
                return .unreachable
            }
        }
        // Network framework / POSIX errors.
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            return ns.code == Int(ETIMEDOUT) ? .timedOut : .unreachable
        }
        if ns.domain == NSURLErrorDomain {
            if ns.code == NSURLErrorTimedOut { return .timedOut }
            return .unreachable
        }
        return .unreachable
    }

    private static func mapNTStatus(_ status: NTStatus) -> SMBError {
        switch status {
        case .logonFailure:
            return .wrongPassword
        case .badNetworkName:
            return .noSuchShare
        case .noSuchFile, .objectNameNotFound, .objectPathNotFound:
            return .noSuchFile
        case .accessDenied:
            // On a file or folder this is a permission problem, not a wrong
            // password — the session already authenticated.
            return .accessDenied
        case .notSupported, .invalidSMB:
            return .unsupportedServer
        case .userSessionDeleted, .networkSessionExpired, .networkNameDeleted:
            // The session is gone — treat as transport so the caller
            // reconnects once.
            return .unreachable
        default:
            return .unreachable
        }
    }
}

// MARK: - Transport classification

extension SMBError {
    /// Whether this error means the session is dead and a fresh connection
    /// is worth one retry. Server status answers (wrong password, no such
    /// share, no such file, access denied, unsupported) are final.
    var isTransport: Bool {
        switch self {
        case .unreachable, .timedOut, .cancelled:
            return true
        case .wrongPassword, .noSuchShare, .noSuchFile, .accessDenied, .unsupportedServer:
            return false
        }
    }
}

#endif
