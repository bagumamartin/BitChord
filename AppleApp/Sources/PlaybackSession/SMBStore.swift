import Foundation
import Observation
#if os(macOS)
import AppKit
import Darwin
#else
import UIKit
#endif

/// The audio extensions a share scan accepts — the local scanner's list plus
/// `wma`, which the shared module's remote listing also accepts.
private let smbAudioExtensions: Set<String> = [
    "mp3", "flac", "m4a", "mp4", "aac", "ogg", "opus", "wav", "aiff", "aif", "webm", "wma",
]

/// What counts as a cover filed beside the tracks.
private let smbImageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]

/// How a share reaches the app.
///
/// - `mounted`: the system already reads it — Finder mounted it under
///   `/Volumes` on Mac, or the listener picked it in the Files app on iOS.
/// - `direct`: the app connected to the server itself. On Mac the share is
///   mounted through NetFS and then reads as `mounted`; on iPhone and iPad,
///   where apps cannot mount, the app speaks SMB directly and serves files to
///   the engine over a loopback HTTP listener.
enum SMBShareKind: Equatable {
    case mounted
    case direct(host: String, port: UInt16, share: String, folder: String, username: String, domain: String?)
}

/// One scanned audio file on a network share.
struct SMBTrack: Identifiable, Hashable {
    /// The display path and stable id. A local path for `mounted` shares, an
    /// `smb://host[:port]/share/path` URL for `direct` shares.
    let path: String
    /// What the engine opens. Equals [path] for `mounted` shares; for
    /// `direct` shares this is the stable `smb://` URL that `resolveSource`
    /// turns into a loopback URL at load time.
    let source: String
    /// The share record's own UUID, for resolving direct shares.
    let shareRecordID: String?
    var title: String
    var artist: String
    var album: String
    var durationSeconds: Double
    var trackNumber: UInt32 = 0
    let dateAdded: Date?
    let dateModified: Date?
    var artworkURL: String? = nil

    var id: String { path }

    init(path: String, source: String? = nil, shareRecordID: String? = nil, title: String,
         artist: String, album: String, durationSeconds: Double, trackNumber: UInt32 = 0,
         dateAdded: Date?, dateModified: Date?, artworkURL: String? = nil) {
        self.path = path
        self.source = source ?? path
        self.shareRecordID = shareRecordID
        self.title = title
        self.artist = artist
        self.album = album
        self.durationSeconds = durationSeconds
        self.trackNumber = trackNumber
        self.dateAdded = dateAdded
        self.dateModified = dateModified
        self.artworkURL = artworkURL
    }
}

/// One folder's worth of tracks on a share, with the cover filed beside them.
struct SMBAlbum: Identifiable, Equatable {
    let id: String
    let name: String
    let coverPath: String?
    let coverReference: String?
    let songs: [SMBTrack]
}

/// A network share the listener has added, as one observable value.
struct SMBShare: Identifiable, Equatable {
    enum State: Equatable {
        case loading
        case empty
        case loaded
        case failed(String)
    }

    /// The share record's own UUID. Clients, the Keychain password and the
    /// loopback server registration are all keyed by this — never by
    /// `smb:host/share`, because a listener can add two folders of one share
    /// or the same share under two users.
    let id: String
    var name: String
    var kind: SMBShareKind
    /// The folder as last resolved — a `/Volumes` path on Mac, a
    /// security-scoped Files URL on iOS, or the share-relative library root
    /// folder for a direct connection.
    var folderPath: String
    var state: State = .loading
    var albums: [SMBAlbum] = []
    var trackCount = 0

    var stateLabel: String {
        switch state {
        case .loading: String(localized: "Scanning…")
        case .empty: String(localized: "No audio files")
        case .loaded: trackCount == 1 ? String(localized: "1 track") : String(localized: "\(trackCount) tracks")
        case .failed: String(localized: "Not reachable")
        }
    }
}

/// A share mounted by the system that is not yet added as a library.
struct SMBMountedVolume: Identifiable {
    let name: String
    let url: URL
    var id: String { url.path }
}

/// The SMB libraries, as one observable value.
///
/// ## Identity
///
/// Every share record has its own UUID. The Keychain password, the SMB client
/// and the loopback server registration are keyed by that UUID — removing one
/// record clears only its own password and connection, never another record
/// that happens to point at the same server and share.
///
/// ## Paths
///
/// Every path in a direct share is share-relative from the share root. The
/// record's `folder` is the library root within the share; scans list from
/// there and the entries already carry the full share-relative path. Nothing
/// prepends `folder` again.
///
/// ## Restore
///
/// A saved direct share is registered with the loopback server immediately at
/// restore, connecting lazily — pressing play right after launch works. The
/// first actual connection happens on first use, not at restore.
@MainActor
@Observable
final class SMBStore {
    static let shared = SMBStore()

    private(set) var shares: [SMBShare] = []

    var isConfigured: Bool { !shares.isEmpty }

    private var bookmarks: [String: String] = [:]
    private var leases: [String: SecurityScopedResourceLease] = [:]
    private var scanTasks: [String: Task<Void, Never>] = [:]
    private var restored = false

    /// Direct-connection clients, keyed by share record UUID. iOS only.
    #if os(iOS)
    private var directClients: [String: SMBDirectClient] = [:]
    private var loopbackServer: SMBLoopbackServer?
    private var loopbackStartTask: Task<Void, Never>?
    #endif

    private static let defaultsKey = "smb_shares_v1"
    private static let directDefaultsKey = "smb_direct_shares_v1"

    private struct PersistedShare: Codable {
        let id: String
        let name: String
        let path: String
        let bookmark: String
    }

    private struct PersistedDirectShare: Codable {
        let id: String
        let name: String
        let host: String
        let port: UInt16
        let share: String
        let folder: String
        let username: String
        let domain: String?
    }

    init() {
        restore()
    }

    // MARK: - Persistence

    func restore() {
        guard !restored else { return }
        restored = true

        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let records = try? JSONDecoder().decode([PersistedShare].self, from: data) {
            for record in records {
                guard let bookmark = Data(base64Encoded: record.bookmark),
                      let resolved = Self.resolve(bookmark)
                else { continue }
                let id = record.id
                bookmarks[id] = record.bookmark
                leases[id] = SecurityScopedResourceLease(url: resolved.url)
                shares.append(SMBShare(
                    id: id, name: record.name, kind: .mounted,
                    folderPath: resolved.url.path
                ))
                if resolved.stale { refreshBookmark(for: id, url: resolved.url) }
                scan(shareID: id)
            }
        }

        if let data = UserDefaults.standard.data(forKey: Self.directDefaultsKey),
           let records = try? JSONDecoder().decode([PersistedDirectShare].self, from: data) {
            for record in records {
                let kind = SMBShareKind.direct(
                    host: record.host, port: record.port, share: record.share,
                    folder: record.folder, username: record.username, domain: record.domain
                )
                shares.append(SMBShare(
                    id: record.id, name: record.name, kind: kind,
                    folderPath: record.folder
                ))
                // Register immediately, connect lazily: the client is created
                // now but the TCP connection happens on first use, so pressing
                // play right after launch resolves a working loopback URL.
                #if os(iOS)
                registerDirect(recordID: record.id)
                scan(shareID: record.id)
                #else
                // Until it is mounted there is no path to scan.
                Task { await connectDirect(shareID: record.id) }
                #endif
            }
        }
    }

    private func persist() {
        let mounted = shares.compactMap { share -> PersistedShare? in
            guard share.kind == .mounted, let bookmark = bookmarks[share.id] else { return nil }
            return PersistedShare(
                id: share.id, name: share.name, path: share.folderPath, bookmark: bookmark
            )
        }
        if let data = try? JSONEncoder().encode(mounted) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }

        let direct = shares.compactMap { share -> PersistedDirectShare? in
            guard case .direct(let host, let port, let shareName, let folder, let username, let domain) = share.kind
            else { return nil }
            return PersistedDirectShare(
                id: share.id, name: share.name, host: host, port: port,
                share: shareName, folder: folder, username: username, domain: domain
            )
        }
        if let data = try? JSONEncoder().encode(direct) {
            UserDefaults.standard.set(data, forKey: Self.directDefaultsKey)
        }
    }

    private static func bookmark(for url: URL) -> Data? {
        #if os(macOS)
        if let data = try? url.bookmarkData(options: [.withSecurityScope]) { return data }
        #endif
        return try? url.bookmarkData(options: [])
    }

    private static func resolve(_ data: Data) -> (url: URL, stale: Bool)? {
        var stale = false
        #if os(macOS)
        if let url = try? URL(
            resolvingBookmarkData: data, options: [.withSecurityScope],
            relativeTo: nil, bookmarkDataIsStale: &stale
        ) {
            return (url, stale)
        }
        stale = false
        #endif
        guard let url = try? URL(
            resolvingBookmarkData: data, options: [],
            relativeTo: nil, bookmarkDataIsStale: &stale
        ) else { return nil }
        return (url, stale)
    }

    private func refreshBookmark(for id: String, url: URL) {
        guard let data = Self.bookmark(for: url) else { return }
        bookmarks[id] = data.base64EncodedString()
    }

    // MARK: - Adding and removing shares

    func addShare(url: URL) {
        let standardized = url.standardizedFileURL
        guard !shares.contains(where: { $0.folderPath == standardized.path }) else { return }
        let id = UUID().uuidString
        let name = standardized.lastPathComponent.isEmpty ? "Share" : standardized.lastPathComponent
        leases[id] = SecurityScopedResourceLease(url: standardized)
        refreshBookmark(for: id, url: standardized)
        shares.append(SMBShare(
            id: id, name: name, kind: .mounted, folderPath: standardized.path
        ))
        persist()
        scan(shareID: id)
    }

    /// Adds a direct-connection share. The password is stored in the Keychain
    /// under the share record's own UUID.
    ///
    /// On a failed FIRST add, the share, its password and its record are all
    /// removed again — the sheet stays open showing the reason, and retrying
    /// must not make duplicates.
    func addDirectShare(
        address: SMBClientConfig.Address,
        username: String,
        password: String,
        domain: String?
    ) async -> SMBError? {
        // Duplicate check compares the .direct kind values, not folderPath —
        // on Mac, folderPath is overwritten with the mounted path after a
        // successful mount, so comparing it would never match.
        let duplicate = shares.contains { share in
            guard case .direct(let h, let p, let s, let f, let u, let d) = share.kind else { return false }
            return h == address.host && p == address.port && s == address.share
                && f == address.folder && u == username && d == domain
        }
        if duplicate { return nil }

        let id = UUID().uuidString
        let name: String = address.folder.isEmpty
            ? address.share
            : address.folder.split(separator: "/").last.map(String.init) ?? address.share

        // Store the password under the record's own UUID.
        if !password.isEmpty {
            Keychain.put("smb_password_\(id)", password)
        }

        let kind = SMBShareKind.direct(
            host: address.host, port: address.port, share: address.share,
            folder: address.folder, username: username, domain: domain
        )
        shares.append(SMBShare(
            id: id, name: name, kind: kind, folderPath: address.folder
        ))
        persist()

        let error = await connectDirect(shareID: id)
        if let error {
            // Failed first add: remove the share, its password and its record.
            removeShare(id: id)
            return error
        }
        return nil
    }

    /// Creates and registers the client for a direct share record. Called at
    /// restore (connecting lazily) and after a successful add.
    private func registerDirect(recordID: String) {
        #if os(iOS)
        guard let share = shares.first(where: { $0.id == recordID }),
              case .direct(let host, let port, let shareName, _, let username, let domain) = share.kind
        else { return }
        let password = Keychain.get("smb_password_\(recordID)") ?? ""
        let client = SMBDirectClient(
            host: host, port: port, share: shareName,
            username: username, password: password, domain: domain
        )
        directClients[recordID] = client
        Task {
            await ensureLoopbackServer()
            loopbackServer?.register(recordID: recordID, client: client)
        }
        #endif
    }

    /// Connects a direct share: mounts on Mac, opens a client session on iOS,
    /// then scans. Returns nil on success or the reason it failed.
    ///
    /// The share row is looked up by id after every await — shares can be
    /// removed while an await is in flight, and holding an index across an
    /// await would read or write the wrong row.
    @discardableResult
    func connectDirect(shareID: String) async -> SMBError? {
        guard let share = shares.first(where: { $0.id == shareID }),
              case .direct(let host, let port, let shareName, let folder, let username, let domain) = share.kind
        else { return nil }

        let password = Keychain.get("smb_password_\(shareID)") ?? ""
        shares.firstIndex { $0.id == shareID }.map { shares[$0].state = .loading }

        #if os(macOS)
        let result = await SMBMount.mount(
            host: host, port: port, share: shareName,
            username: username, password: password, domain: domain
        )
        // Re-lookup after the await: the share may have been removed.
        guard let index = shares.indices.first(where: { shares[$0].id == shareID }) else {
            return nil
        }
        if let error = result.error {
            shares[index].state = .failed(error.localizedDescription)
            return error
        }
        guard let mountPath = result.mountPath else {
            shares[index].state = .failed(SMBError.unreachable.localizedDescription)
            return .unreachable
        }
        let folderURL = folder.isEmpty
            ? URL(fileURLWithPath: mountPath, isDirectory: true)
            : URL(fileURLWithPath: mountPath, isDirectory: true).appendingPathComponent(folder)
        shares[index].folderPath = folderURL.path
        leases[shareID] = SecurityScopedResourceLease(url: folderURL)
        persist()
        scan(shareID: shareID)
        return nil
        #else
        // iOS: the client was already registered at add/restore time. Test the
        // connection by listing the library root, then scan.
        guard let client = directClients[shareID] else {
            registerDirect(recordID: shareID)
            guard let client = directClients[shareID] else {
                return .unreachable
            }
            return await connectAndScan(shareID: shareID, client: client, folder: folder)
        }
        return await connectAndScan(shareID: shareID, client: client, folder: folder)
        #endif
    }

    #if os(iOS)
    private func connectAndScan(shareID: String, client: SMBDirectClient, folder: String) async -> SMBError? {
        do {
            _ = try await client.listDirectory(folder)
        } catch let error as SMBError {
            if let index = shares.indices.first(where: { shares[$0].id == shareID }) {
                shares[index].state = .failed(error.localizedDescription)
            }
            return error
        } catch {
            if let index = shares.indices.first(where: { shares[$0].id == shareID }) {
                shares[index].state = .failed(SMBError.unreachable.localizedDescription)
            }
            return .unreachable
        }
        // Re-lookup after the await.
        guard shares.contains(where: { $0.id == shareID }) else { return nil }
        scan(shareID: shareID)
        return nil
    }
    #endif

    #if os(macOS)
    func chooseShare() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a folder on your network share. Mount the share in Finder first (Go → Connect to Server).")
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addShare(url: url)
    }
    #endif

    /// Forgets a share and releases its grant. The files on the share are
    /// never touched — this only removes the app's access. On Mac the volume
    /// is NEVER unmounted: it may be in use by Finder or another app.
    func removeShare(id: String) {
        scanTasks[id]?.cancel()
        scanTasks.removeValue(forKey: id)

        if let share = shares.first(where: { $0.id == id }),
           case .direct = share.kind {
            // Clear only this record's own password and client.
            Keychain.clear("smb_password_\(id)")
            #if os(iOS)
            if let client = directClients.removeValue(forKey: id) {
                Task { await client.invalidate() }
            }
            loopbackServer?.unregister(recordID: id)
            #endif
        }

        leases.removeValue(forKey: id)
        bookmarks.removeValue(forKey: id)
        shares.removeAll { $0.id == id }
        persist()
    }

    func rescan(_ id: String) {
        guard let share = shares.first(where: { $0.id == id }) else { return }
        if case .direct = share.kind {
            Task { await connectDirect(shareID: id) }
            return
        }
        scan(shareID: id)
    }

    func rescanAll() {
        for share in shares { rescan(share.id) }
    }

    // MARK: - Mounted volumes (macOS)

    #if os(macOS)
    static func mountedSMBVolumes() -> [SMBMountedVolume] {
        let root = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        let volumes = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        )) ?? []
        return volumes.compactMap { url in
            var info = statfs()
            guard statfs(url.path, &info) == 0 else { return nil }
            var name = info.f_fstypename
            let capacity = MemoryLayout.size(ofValue: name)
            let type = withUnsafePointer(to: &name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            guard type == "smbfs" else { return nil }
            return SMBMountedVolume(name: url.lastPathComponent, url: url)
        }
    }

    func unaddedMountedVolumes() -> [SMBMountedVolume] {
        Self.mountedSMBVolumes().filter { volume in
            !shares.contains { share in
                share.folderPath == volume.url.path
                    || share.folderPath.hasPrefix(volume.url.path + "/")
            }
        }
    }
    #endif

    // MARK: - Loopback server (iOS)

    #if os(iOS)
    private func ensureLoopbackServer() async {
        if loopbackServer != nil { return }
        if let task = loopbackStartTask { await task.value; return }
        let task = Task {
            let server = SMBLoopbackServer()
            do {
                try await server.start()
                loopbackServer = server
                for share in shares {
                    guard case .direct = share.kind,
                          let client = directClients[share.id]
                    else { continue }
                    server.register(recordID: share.id, client: client)
                }
            } catch {
                NSLog("[BitChord] SMB loopback server failed to start: %@", error.localizedDescription)
            }
        }
        loopbackStartTask = task
        await task.value
        loopbackStartTask = nil
    }

    /// Resolves a stable `smb://` source to the loopback URL the engine can
    /// read, for the current launch. Uses the app's own resolver: the share
    /// record whose folder contains the path wins.
    func resolveLoopbackURL(for source: String) async -> String? {
        guard source.hasPrefix("smb://") else { return nil }
        await ensureLoopbackServer()
        guard let server = loopbackServer else { return nil }

        let identities = shares.compactMap { share -> SMBDirectLibrary.ShareIdentity? in
            guard case .direct(let host, let port, let shareName, let folder, _, _) = share.kind
            else { return nil }
            return SMBDirectLibrary.ShareIdentity(
                recordID: share.id, host: host, port: port,
                share: shareName, folder: folder
            )
        }
        guard let resolved = SMBDirectLibrary.resolve(source: source, shares: identities) else {
            return nil
        }
        return await server.url(for: resolved.recordID, path: resolved.path)
    }
    #endif

    // MARK: - Scanning

    private enum ScanOutcome {
        case loaded(albums: [SMBAlbum], trackCount: Int)
        case empty
        case failed(String)
    }

    private func scan(shareID: String) {
        guard let share = shares.first(where: { $0.id == shareID }) else { return }
        shares.firstIndex(where: { $0.id == shareID }).map { shares[$0].state = .loading }
        scanTasks[shareID]?.cancel()

        switch share.kind {
        case .mounted:
            scanMounted(shareID: shareID, share: share)
        case .direct:
            scanDirect(shareID: shareID, share: share)
        }
    }

    private func scanMounted(shareID: String, share: SMBShare) {
        let folder = URL(fileURLWithPath: share.folderPath).standardizedFileURL
        let shareName = share.name
        let access = leases[shareID]
        let work = Task.detached(priority: .utility) { () -> ScanOutcome in
            withExtendedLifetime(access) { Self.readShare(folder: folder, shareName: shareName) }
        }
        scanTasks[shareID] = Task { [weak self] in
            let outcome = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.apply(outcome, to: shareID)
        }
    }

    private func scanDirect(shareID: String, share: SMBShare) {
        #if os(macOS)
        scanMounted(shareID: shareID, share: share)
        #else
        guard case .direct(let host, let port, let shareName, let folder, _, _) = share.kind,
              let client = directClients[shareID]
        else {
            apply(.failed(SMBError.unreachable.localizedDescription), to: shareID)
            return
        }

        let recordID = shareID
        let displayName = share.name
        let work = Task.detached(priority: .utility) { () -> ScanOutcome in
            do {
                let (audio, images) = try await client.listLibrary(basePath: folder)
                let audioPaths = audio.map { $0.path }
                let imagePaths = images.map { $0.path }
                let result = SMBDirectLibrary.buildAlbums(
                    audioPaths: audioPaths,
                    imagePaths: imagePaths,
                    libraryRoot: folder,
                    displayName: displayName
                )
                guard !result.albums.isEmpty else { return .empty }

                // Wrap the pure scan result in the store's track/album types.
                let albums = result.albums.map { scanned -> SMBAlbum in
                    let songs = scanned.songs.map { track -> SMBTrack in
                        let source = SMBClientConfig.trackSource(
                            host: host, port: port, share: shareName, path: track.path
                        )
                        return SMBTrack(
                            path: source,
                            source: source,
                            shareRecordID: recordID,
                            title: track.title,
                            artist: track.artist,
                            album: track.album,
                            durationSeconds: 0,
                            trackNumber: track.trackNumber,
                            dateAdded: nil,
                            dateModified: nil
                        )
                    }
                    let coverSource = scanned.coverPath.map {
                        SMBClientConfig.trackSource(
                            host: host, port: port, share: shareName, path: $0
                        )
                    }
                    return SMBAlbum(
                        id: scanned.id,
                        name: scanned.name,
                        coverPath: coverSource,
                        coverReference: nil,
                        songs: songs
                    )
                }
                return .loaded(albums: albums, trackCount: result.trackCount)
            } catch let error as SMBError {
                return .failed(error.localizedDescription)
            } catch {
                return .failed(SMBError.unreachable.localizedDescription)
            }
        }
        scanTasks[shareID] = Task { [weak self] in
            let outcome = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.apply(outcome, to: shareID)
        }
        #endif
    }

    /// Applies a scan outcome. A failed rescan keeps the previously listed
    /// albums — the listener still sees what was there, with the error shown
    /// alongside, rather than losing the library because the server blinked.
    private func apply(_ outcome: ScanOutcome, to shareID: String) {
        guard let index = shares.indices.first(where: { shares[$0].id == shareID }) else { return }
        switch outcome {
        case .loaded(let albums, let trackCount):
            shares[index].albums = albums
            shares[index].trackCount = trackCount
            shares[index].state = .loaded
        case .empty:
            shares[index].albums = []
            shares[index].trackCount = 0
            shares[index].state = .empty
        case .failed(let message):
            // Keep the previously listed albums on a failed rescan.
            if shares[index].albums.isEmpty {
                shares[index].trackCount = 0
            }
            shares[index].state = .failed(message)
        }
    }

    func accessLease(for source: String?) -> SecurityScopedResourceLease? {
        guard let source else { return nil }
        return leases.values.first { $0.covers(source) }
    }

    // MARK: - Mounted share scanning (unchanged)

    nonisolated private static func readShare(folder: URL, shareName: String) -> ScanOutcome {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: folder.path),
              let enumerator = fm.enumerator(
                  at: folder,
                  includingPropertiesForKeys: [.isRegularFileKey],
                  options: [.skipsHiddenFiles, .skipsPackageDescendants]
              )
        else {
            return .failed(
                String(localized: "The share isn’t reachable. Mount it again in Finder or reconnect it in the Files app, then rescan.")
            )
        }

        var audioPaths: [String] = []
        var imagesByFolder: [String: [String]] = [:]
        for url in enumerator.compactMap({ $0 as? URL }) {
            if Task.isCancelled { break }
            let ext = url.pathExtension.lowercased()
            if smbAudioExtensions.contains(ext) {
                audioPaths.append(url.path)
            } else if smbImageExtensions.contains(ext) {
                let parent = url.deletingLastPathComponent().path
                imagesByFolder[parent, default: []].append(url.path)
            }
        }

        var tracks: [SMBTrack] = []
        for path in audioPaths.sorted() {
            if Task.isCancelled { break }
            let fileName = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let dates = fileDates(at: path)
            if let meta = readTrackMetadataSummary(path: path) {
                tracks.append(SMBTrack(
                    path: path,
                    title: meta.title.isEmpty ? fileName : meta.title,
                    artist: meta.artist.isEmpty ? String(localized: "Unknown artist") : meta.artist,
                    album: meta.album,
                    durationSeconds: meta.durationSeconds,
                    trackNumber: meta.trackNumber,
                    dateAdded: dates.added,
                    dateModified: dates.modified,
                    artworkURL: LocalArtwork.reference(path: path)
                ))
            } else {
                tracks.append(SMBTrack(
                    path: path,
                    title: fileName,
                    artist: String(localized: "Unknown artist"),
                    album: "",
                    durationSeconds: 0,
                    dateAdded: dates.added,
                    dateModified: dates.modified
                ))
            }
        }

        guard !tracks.isEmpty else { return .empty }

        let root = folder.standardizedFileURL.path
        var folders: [String: [SMBTrack]] = [:]
        var order: [String] = []
        for track in tracks {
            let parent = URL(fileURLWithPath: track.path).deletingLastPathComponent().path
            if folders[parent] == nil { order.append(parent) }
            folders[parent, default: []].append(track)
        }

        let albums = order.map { parent -> SMBAlbum in
            let songs = (folders[parent] ?? []).sorted {
                localTrackComesBefore(
                    trackNumber: $0.trackNumber, path: $0.path,
                    trackNumber: $1.trackNumber, path: $1.path
                )
            }
            let name = parent == root
                ? shareName
                : URL(fileURLWithPath: parent).lastPathComponent
            return SMBAlbum(
                id: parent,
                name: name,
                coverPath: preferredCover(in: imagesByFolder[parent] ?? []),
                coverReference: songs.first?.artworkURL,
                songs: songs
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        return .loaded(albums: albums, trackCount: tracks.count)
    }

    nonisolated private static func fileDates(at path: String) -> (added: Date?, modified: Date?) {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return (nil, nil) }
        return (values.creationDate, values.contentModificationDate)
    }

    nonisolated private static func preferredCover(in images: [String]) -> String? {
        guard !images.isEmpty else { return nil }
        let named = images.filter { image in
            let base = URL(fileURLWithPath: image)
                .deletingPathExtension().lastPathComponent.lowercased()
            return ["cover", "folder", "album", "front", "albumart"].contains { base.contains($0) }
        }
        let pool = named.isEmpty ? images : named
        return pool.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.first
    }
}

extension QueueEntry {
    static func from(_ track: SMBTrack) -> QueueEntry {
        let isDirect = track.source.hasPrefix("smb://")
        return QueueEntry(
            id: track.path,
            title: track.title.isEmpty
                ? URL(fileURLWithPath: track.path).deletingPathExtension().lastPathComponent
                : track.title,
            artist: track.artist,
            source: track.source,
            thumbnailUrl: track.artworkURL,
            durationText: track.durationSeconds > 0 ? formatDuration(track.durationSeconds) : nil,
            albumName: track.album.isEmpty ? nil : track.album,
            artworkData: nil,
            isLocal: !isDirect
        )
    }
}
