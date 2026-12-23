import Foundation

/// SMB address parsing and stable track identity, shared by the Mac mount path
/// and the iOS direct-connect path.
///
/// ## Path convention
///
/// Every path everywhere is share-relative from the share root, using forward
/// slashes. The share record's `folder` is the library root within the share;
/// a scan lists from that folder and the entries it returns already carry the
/// full share-relative path. Nothing ever prepends `folder` again — not the
/// album builder, not the source resolver, not the loopback server.
///
/// ## Identity
///
/// A share record is identified by its own UUID. The stable track identity is
/// `smb://host[:port]/share/path` — the URL form a listener types and a queue
/// entry persists. The host comparison for resolving a source back to a share
/// record matches the full `host[:port]/share` prefix, so IPv6 literals
/// (`[fe80::1]`) and non-default ports are handled by prefix matching rather
/// than by splitting on colons. Credentials never ride in the URL — the
/// password lives in the Keychain under the share record's UUID.
enum SMBClientConfig {
    static let scheme = "smb"
    static let defaultPort: UInt16 = 445

    static let audioExtensions: Set<String> = [
        "mp3", "flac", "m4a", "mp4", "aac", "ogg", "opus", "wav", "aiff", "aif", "webm", "wma",
    ]
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]

    /// One parsed SMB address: the host, the port, the share and the folder
    /// within it. The folder is share-relative and uses forward slashes.
    struct Address: Equatable {
        let host: String
        let port: UInt16
        let share: String
        /// Share-relative folder, forward-slash separated. Empty for the root.
        let folder: String

        /// `smb://host[:port]/share/folder` — no credentials, ever.
        /// IPv6 hosts are bracketed.
        var url: String {
            let hostPart = host.contains(":") ? "[\(host)]" : host
            var s = "smb://\(hostPart)"
            if port != SMBClientConfig.defaultPort { s += ":\(port)" }
            s += "/\(share)"
            if !folder.isEmpty { s += "/\(folder)" }
            return s
        }

        /// The authority prefix used to match a source URL back to this
        /// address: `host[:port]/share`. IPv6 hosts are bracketed.
        var authorityPrefix: String {
            let hostPart = host.contains(":") ? "[\(host)]" : host
            var s = hostPart
            if port != SMBClientConfig.defaultPort { s += ":\(port)" }
            return "\(s)/\(share)"
        }
    }

    /// Parses `server`, `server:port`, `smb://server/share/folder`,
    /// `smb://[v6]:port/share/folder` or `\\\\server\\share\\folder`.
    ///
    /// A missing share returns an Address with an empty share — the sign-in
    /// sheet lists the server's shares and lets the listener pick one.
    static func parse(_ raw: String) -> Address? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if text.hasPrefix("smb://") { text = String(text.dropFirst(6)) }
        while text.hasPrefix("\\") { text = String(text.dropFirst()) }

        let authorityEnd = text.firstIndex(where: { $0 == "/" || $0 == "\\" }) ?? text.endIndex
        let authority = String(text[..<authorityEnd])
        var remainder = String(text[authorityEnd...])
        while remainder.hasPrefix("/") || remainder.hasPrefix("\\") {
            remainder = String(remainder.dropFirst())
        }

        let (host, port) = splitHostPort(authority)
        guard !host.isEmpty else { return nil }

        let segments = remainder
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .map(String.init)
        let share = segments.first ?? ""
        let folder = segments.dropFirst().joined(separator: "/")
        return Address(host: host, port: port, share: share, folder: folder)
    }

    /// `host`, `host:port` or `[v6]:port` — the port defaults to 445.
    ///
    /// Bracketed IPv6 keeps its colons; a bare IPv6 literal without brackets
    /// is taken whole as the host (no port). A single colon in a non-bracketed
    /// authority separates the port only when what follows is numeric.
    static func splitHostPort(_ raw: String) -> (host: String, port: UInt16) {
        let authority = raw.trimmingCharacters(in: .whitespaces)
        if authority.hasPrefix("[") {
            let host = authority.dropFirst().prefix(while: { $0 != "]" }).lowercased()
            let after = authority.dropFirst().drop(while: { $0 != "]" }).dropFirst()
            let port = after.hasPrefix(":") ? UInt16(after.dropFirst()) : nil
            return (String(host), validPort(port))
        }
        // A bare IPv6 literal has multiple colons and no brackets — take it whole.
        if authority.filter({ $0 == ":" }).count > 1 {
            return (authority.lowercased(), defaultPort)
        }
        if let colon = authority.lastIndex(of: ":") {
            let portStr = authority[authority.index(after: colon)...]
            if let port = UInt16(portStr) {
                return (String(authority[..<colon]).lowercased(), validPort(port))
            }
        }
        return (authority.lowercased(), defaultPort)
    }

    private static func validPort(_ port: UInt16?) -> UInt16 {
        guard let port, port > 0 else { return defaultPort }
        return port
    }

    /// Stable track id: `smb://host[:port]/share/path`. This is the source
    /// string a queue entry persists; it resolves to a loopback URL at load.
    static func trackSource(host: String, port: UInt16, share: String, path: String) -> String {
        let hostPart = host.contains(":") ? "[\(host)]" : host
        var s = "smb://\(hostPart)"
        if port != defaultPort { s += ":\(port)" }
        return "\(s)/\(share)/\(path)"
    }

    static func isSMBSource(_ source: String) -> Bool { source.hasPrefix("smb://") }

    /// Matches a source URL against a share's authority prefix and returns the
    /// share-relative path, or nil when the source belongs to a different
    /// server, port or share.
    ///
    /// Prefix matching rather than colon-splitting is what makes IPv6 literals
    /// and non-default ports work: the host part is compared as a whole.
    static func relativePath(_ source: String, host: String, port: UInt16, share: String) -> String? {
        guard source.hasPrefix("smb://") else { return nil }
        let hostPart = host.contains(":") ? "[\(host)]" : host
        var prefix = "smb://\(hostPart)"
        if port != defaultPort { prefix += ":\(port)" }
        prefix += "/\(share)/"
        guard source.hasPrefix(prefix) else { return nil }
        // Not a web address: `?` and `#` are ordinary characters in a file name.
        let path = String(source.dropFirst(prefix.count))
        return path.isEmpty ? nil : path
    }

    static func isAudioFile(_ name: String) -> Bool {
        let ext = name.split(separator: ".").last.map { String($0).lowercased() } ?? ""
        return audioExtensions.contains(ext)
    }

    static func isImageFile(_ name: String) -> Bool {
        let ext = name.split(separator: ".").last.map { String($0).lowercased() } ?? ""
        return imageExtensions.contains(ext)
    }
}

/// Why an SMB connection or read failed, as a sentence a listener can act on.
///
/// Each case maps to one short, plain message. The server's NTSTATUS codes and
/// the transport's error types are collapsed into these: a wrong password, an
/// unreachable host, a missing share, a missing file, a permission problem on
/// a file or folder, and a server that requires a newer kind of SMB are
/// different problems and different sentences.
enum SMBError: LocalizedError, Equatable {
    case wrongPassword
    case unreachable
    case noSuchShare
    case noSuchFile
    case accessDenied
    case unsupportedServer
    case cancelled
    case timedOut

    var errorDescription: String? {
        switch self {
        case .wrongPassword:
            String(localized: "The server did not accept that user name and password.")
        case .unreachable:
            String(localized: "Couldn’t reach that server.")
        case .noSuchShare:
            String(localized: "That share wasn’t found on the server.")
        case .noSuchFile:
            String(localized: "That file wasn’t found on the share.")
        case .accessDenied:
            String(localized: "You don’t have permission to read that.")
        case .unsupportedServer:
            String(localized: "That server requires a newer kind of SMB than this app supports.")
        case .cancelled:
            String(localized: "Cancelled.")
        case .timedOut:
            String(localized: "The server took too long to answer.")
        }
    }
}
