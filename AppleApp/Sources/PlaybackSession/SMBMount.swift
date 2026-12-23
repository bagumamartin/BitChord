import Foundation

#if os(macOS)
import AppKit
import NetFS
import Darwin

/// Mounts an SMB share on macOS through NetFS, the same framework Finder uses.
///
/// `NetFSMountURLAsync` takes the credentials as separate arguments — they
/// never appear inside a logged URL — and `kNAUIOptionNoUI` in the open
/// options suppresses the system's own password panel, so a failed mount
/// fails into an error the app can show rather than popping a dialog over the
/// listener's music.
///
/// ## Mount once
///
/// The share is mounted once. When it is already mounted (EEXIST, or NetFS
/// returns an empty mountpoints array), the existing smbfs mount for that
/// host+share is found with `getmntinfo` and its path returned — "already
/// mounted" is success, not an error. The app never unmounts: the volume may
/// be in use by Finder or another app, and force-unmounting can lose data.
///
/// ## Error mapping
///
/// Positive return values are errno; negative values are OSStatus from
/// NetAuth. The constants below are checked against the SDK headers
/// (`sys/errno.h`, `NetFS.h`); anything unknown maps to unreachable, never to
/// "wrong password".
enum SMBMount {
    struct Result {
        let mountPath: String?
        let error: SMBError?
    }

    /// Mounts `smb://host[:port]/share` with the given credentials, or finds
    /// the existing mount. Returns the `/Volumes` path on success.
    static func mount(
        host: String,
        port: UInt16,
        share: String,
        username: String,
        password: String,
        domain: String?
    ) async -> Result {
        // Already mounted? Find the existing smbfs mount for this host+share.
        if let existing = findExistingMount(host: host, port: port, share: share) {
            return Result(mountPath: existing, error: nil)
        }

        return await withCheckedContinuation { continuation in
            let hostPart = host.contains(":") ? "[\(host)]" : host
            var urlString = "smb://\(hostPart)"
            if port != SMBClientConfig.defaultPort { urlString += ":\(port)" }
            // A share may be called "My Music"; a URL may not hold the space.
            let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
            urlString += "/" + (share.addingPercentEncoding(withAllowedCharacters: allowed) ?? share)
            guard let url = CFURLCreateWithString(nil, urlString as CFString, nil) else {
                continuation.resume(returning: Result(mountPath: nil, error: .unreachable))
                return
            }

            let openOptions = NSMutableDictionary()
            openOptions[kNAUIOptionKey as String] = kNAUIOptionNoUI
            if username.isEmpty && password.isEmpty {
                openOptions[kNetFSUseGuestKey as String] = kCFBooleanTrue
            }

            let user = username.isEmpty ? nil : username as CFString
            let pass = password.isEmpty ? nil : password as CFString

            let queue = DispatchQueue.global(qos: .utility)
            var requestID: UnsafeMutableRawPointer?
            let status = NetFSMountURLAsync(
                url,
                nil,
                user,
                pass,
                openOptions,
                nil,
                &requestID,
                queue,
                { status, _, mountpoints in
                    if status == 0 || status == EEXIST {
                        // Already mounted is success too, and then NetFS does
                        // not always say where.
                        let path = (mountpoints as? [String])?.first ?? findExistingMount(host: host, port: port, share: share)
                        continuation.resume(returning: Result(mountPath: path, error: path == nil ? .unreachable : nil))
                    } else {
                        continuation.resume(returning: Result(mountPath: nil, error: mapStatus(status)))
                    }
                }
            )
            if status != 0 {
                if status == Int32(EEXIST), let existing = findExistingMount(host: host, port: port, share: share) {
                    continuation.resume(returning: Result(mountPath: existing, error: nil))
                } else {
                    continuation.resume(returning: Result(mountPath: nil, error: mapStatus(status)))
                }
            }
        }
    }

    /// Finds the existing smbfs mount for a host+share using `getmntinfo`.
    ///
    /// Read from the kernel's mount table rather than guessed from the volume
    /// name: the mount's `f_mntfromname` carries `//host/share` for smbfs.
    static func findExistingMount(host: String, port: UInt16, share: String) -> String? {
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&entries, MNT_NOWAIT)
        guard count > 0, let entries else { return nil }

        for i in 0..<Int(count) {
            let info = entries[i]
            let fsType = withUnsafePointer(to: info.f_fstypename) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: info.f_fstypename)) {
                    String(cString: $0)
                }
            }
            guard fsType == "smbfs" else { continue }
            let fromName = withUnsafePointer(to: info.f_mntfromname) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: info.f_mntfromname)) {
                    String(cString: $0)
                }
            }
            if names(fromName, host: host, port: port, share: share) {
                let mountPath = withUnsafePointer(to: info.f_mntonname) { pointer in
                    pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: info.f_mntonname)) {
                        String(cString: $0)
                    }
                }
                return mountPath
            }
        }
        return nil
    }

    /// Whether a mount's source, `//host/share` or `//user@host/share` with the
    /// share percent-encoded, is this share. Exactly: "Music" is not "Music 2".
    static func names(_ mountSource: String, host: String, port: UInt16, share: String) -> Bool {
        let parts = mountSource.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 2 else { return false }
        let authority = parts[0].split(separator: "@").last.map(String.init) ?? parts[0]
        let (mountedHost, mountedPort) = SMBClientConfig.splitHostPort(authority)
        let mountedShare = parts[1].removingPercentEncoding ?? parts[1]
        return mountedPort == port
            && mountedHost.caseInsensitiveCompare(host) == .orderedSame
            && mountedShare.caseInsensitiveCompare(share) == .orderedSame
    }

    /// Maps a NetFS return code onto one of the sentences.
    ///
    /// Positive values are errno (checked against `sys/errno.h`); negative
    /// values are OSStatus from NetAuth (checked against `NetFS.h` comments).
    /// Anything unknown maps to unreachable — never to "wrong password".
    private static func mapStatus(_ status: Int32) -> SMBError {
        if status > 0 {
            // errno values from <sys/errno.h>
            switch status {
            case Int32(EAUTH):   // 80 — authentication error
                return .wrongPassword
            case Int32(EACCES):  // 13 — permission denied
                return .wrongPassword
            case Int32(EPERM):   // 1 — operation not permitted
                return .wrongPassword
            case Int32(ENOENT):  // 2 — no such file or directory
                return .noSuchShare
            default:
                return .unreachable
            }
        }
        // Negative OSStatus values documented in NetFS.h:
        //   ENETFSPWDNEEDSCHANGE  -5045, ENETFSPWDPOLICY  -5046,
        //   ENETFSACCOUNTRESTRICTED -5999, ENETFSNOSHARESAVAIL -5998,
        //   ENETFSNOAUTHMECHSUPP -5997, ENETFSNOPROTOVERSSUPP -5996,
        //   kNetAuthErrorInternal -6600, kNetAuthErrorMountFailed -6602,
        //   kNetAuthErrorNoSharesAvailable -6003,
        //   kNetAuthErrorGuestNotSupported -6004, kNetAuthErrorAlreadyClosed -6005
        switch status {
        case -5045, -5046, -5999:
            return .wrongPassword
        case -5998, -6003:
            return .noSuchShare
        case -5997, -5996, -6004:
            return .unsupportedServer
        default:
            return .unreachable
        }
    }
}

#endif
