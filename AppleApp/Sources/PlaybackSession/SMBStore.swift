import Foundation
import Observation
#if os(macOS)
import AppKit
import Darwin
#endif

/// The audio extensions a share scan accepts — the local scanner's list plus
/// `wma`, which the shared module's remote listing also accepts.
private let smbAudioExtensions: Set<String> = [
    "mp3", "flac", "m4a", "mp4", "aac", "ogg", "opus", "wav", "aiff", "aif", "webm", "wma",
]

/// What counts as a cover filed beside the tracks, as in the shared module's
/// `WebDavConfig.imageExtensions`.
private let smbImageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]

/// One scanned audio file on a network share.
///
/// SMB on Apple platforms is a file-system question rather than a networking
/// one — the shared module's `RemoteArtReader` carries the note: upstream reads
/// `smb://` URLs through a JVM library this platform cannot run, and a share
/// mounted by Finder or connected in the Files app is a local library as far as
/// the app is concerned. A track here is therefore shaped like a [LocalTrack]
/// and plays through the same local-file path in the engine.
struct SMBTrack: Identifiable, Hashable {
    let path: String
    var title: String
    var artist: String
    var album: String
    var durationSeconds: Double
    var trackNumber: UInt32 = 0
    let dateAdded: Date?
    let dateModified: Date?
    /// The embedded cover, as a `LocalArtwork` reference so the shared artwork
    /// pipeline reads it off the file on demand rather than at scan time.
    var artworkURL: String? = nil

    var id: String { path }
}

/// One folder's worth of tracks on a share, with the cover filed beside them.
///
/// Albums are the parent folder, the same grouping the WebDAV library uses:
/// it is what turns a `Music/Artist/Album/track.flac` share into releases
/// without reading a single tag.
struct SMBAlbum: Identifiable, Equatable {
    /// The folder's path.
    let id: String
    /// The folder's name — the share's name for tracks at its root.
    let name: String
    /// An image file filed in the folder (`cover.jpg` and friends), when one
    /// exists. Read on demand by the view, never at scan time.
    let coverPath: String?
    /// The first track's embedded-cover reference, the fallback when no
    /// picture was filed beside the tracks.
    let coverReference: String?
    let songs: [SMBTrack]
}

/// A network share the listener has granted the app access to, as one
/// observable value.
struct SMBShare: Identifiable, Equatable {
    enum State: Equatable {
        case loading
        case empty
        case loaded
        case failed(String)
    }

    let id: String
    var name: String
    /// The folder as last resolved — a `/Volumes` path on Mac, a
    /// security-scoped Files URL on iOS.
    var folderPath: String
    var state: State = .loading
    var albums: [SMBAlbum] = []
    var trackCount = 0

    /// A short label for a shelf tile or a share row.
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
/// # Why the platform's own mounting, not a protocol client
///
/// Upstream talks SMB directly (`smb://` URLs through a JVM library). That
/// library cannot run on Darwin, and shipping a Java runtime to read files the
/// system already reads would be a worse answer than not having the feature.
/// So a share reaches the app the way the listener already reaches it:
///
/// - **Mac:** Finder mounts the share under `/Volumes` (Go → Connect to
///   Server). The app is unsandboxed there and reads it directly; the store
///   also lists mounted `smbfs` volumes so one tap adds one.
/// - **iPhone and iPad:** the Files app's connected servers appear in the
///   system document picker, and the picked folder arrives as a
///   security-scoped URL.
///
/// Either way the folder is persisted as a security-scoped bookmark and held
/// open with a [SecurityScopedResourceLease] for as long as the share is
/// configured, which is what lets the scan, the artwork reader and the
/// playback engine all open paths under it — the scope is process-wide, so the
/// Rust engine reading a path directly is covered by the same lease.
@MainActor
@Observable
final class SMBStore {
    static let shared = SMBStore()

    private(set) var shares: [SMBShare] = []

    /// Whether any share is configured — the landing shelf's condition.
    var isConfigured: Bool { !shares.isEmpty }

    /// Bookmarks and leases are kept beside the shares they belong to, keyed
    /// by share id, so removing a share releases exactly its own grant.
    private var bookmarks: [String: String] = [:]
    private var leases: [String: SecurityScopedResourceLease] = [:]
    private var scanTasks: [String: Task<Void, Never>] = [:]
    private var restored = false

    private static let defaultsKey = "smb_shares_v1"

    private struct PersistedShare: Codable {
        let id: String
        let name: String
        let path: String
        let bookmark: String
    }

    init() {
        restore()
    }

    // MARK: - Persistence

    /// Resolves the persisted bookmarks, takes the scopes out again and
    /// rescans. Runs once, on first access to the shared store: the landing
    /// page and the SMB page both touch it, so the grants are live before any
    /// share row can be drawn or played.
    ///
    /// A restored playback session that names an SMB path before the first
    /// access would still race this — the app delegate should call
    /// `SMBStore.shared.restore()` at startup next to
    /// `LocalLibrary.shared.restore()` to close that window.
    func restore() {
        guard !restored else { return }
        restored = true
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let records = try? JSONDecoder().decode([PersistedShare].self, from: data)
        else { return }
        for record in records {
            guard let bookmark = Data(base64Encoded: record.bookmark),
                  let resolved = Self.resolve(bookmark)
            else { continue }
            let id = record.id
            bookmarks[id] = record.bookmark
            leases[id] = SecurityScopedResourceLease(url: resolved.url)
            shares.append(SMBShare(id: id, name: record.name, folderPath: resolved.url.path))
            if resolved.stale { refreshBookmark(for: id, url: resolved.url) }
            scan(shareID: id)
        }
    }

    private func persist() {
        let records = shares.compactMap { share -> PersistedShare? in
            guard let bookmark = bookmarks[share.id] else { return nil }
            return PersistedShare(
                id: share.id, name: share.name, path: share.folderPath, bookmark: bookmark
            )
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }

    /// Security-scoped first: a folder picked through the system's open panel
    /// or document picker keeps its grant across launches only as a scoped
    /// bookmark. The unscoped form is the fallback for plain paths — a
    /// Finder-mounted volume in an unsandboxed Mac app needs no grant at all.
    private static func bookmark(for url: URL) -> Data? {
        #if os(macOS)
        if let data = try? url.bookmarkData(options: [.withSecurityScope]) { return data }
        #endif
        return try? url.bookmarkData(options: [])
    }

    /// Scoped resolution first, then the plain form, so bookmarks written by
    /// either path keep resolving.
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

    /// Adds a folder as a share: takes the security-scoped grant, persists the
    /// bookmark and scans. Safe to call with a folder that is already added.
    func addShare(url: URL) {
        let standardized = url.standardizedFileURL
        guard !shares.contains(where: { $0.folderPath == standardized.path }) else { return }
        let id = UUID().uuidString
        let name = standardized.lastPathComponent.isEmpty ? "Share" : standardized.lastPathComponent
        leases[id] = SecurityScopedResourceLease(url: standardized)
        refreshBookmark(for: id, url: standardized)
        shares.append(SMBShare(id: id, name: name, folderPath: standardized.path))
        persist()
        scan(shareID: id)
    }

    #if os(macOS)
    /// Prompts for a folder on a mounted share. Finder mounts SMB volumes
    /// under `/Volumes` (Go → Connect to Server), so the panel starts there.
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
    /// never touched — this only removes the app's access.
    func removeShare(id: String) {
        scanTasks[id]?.cancel()
        scanTasks.removeValue(forKey: id)
        leases.removeValue(forKey: id)
        bookmarks.removeValue(forKey: id)
        shares.removeAll { $0.id == id }
        persist()
    }

    func rescan(_ id: String) {
        scan(shareID: id)
    }

    func rescanAll() {
        for share in shares { scan(shareID: share.id) }
    }

    // MARK: - Mounted volumes (macOS)

    #if os(macOS)
    /// The SMB volumes Finder has mounted under `/Volumes`.
    ///
    /// Read with `statfs` rather than guessed from the volume name: a share
    /// called "Music" says nothing, and `smbfs` in the filesystem type is the
    /// one fact that says this volume is a network share.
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

    /// Mounted SMB volumes that are not already a share, or inside one.
    func unaddedMountedVolumes() -> [SMBMountedVolume] {
        Self.mountedSMBVolumes().filter { volume in
            !shares.contains { share in
                share.folderPath == volume.url.path
                    || share.folderPath.hasPrefix(volume.url.path + "/")
            }
        }
    }
    #endif

    // MARK: - Scanning

    private enum ScanOutcome {
        case loaded(albums: [SMBAlbum], trackCount: Int)
        case empty
        case failed(String)
    }

    private func scan(shareID: String) {
        guard let index = shares.indices.first(where: { shares[$0].id == shareID }) else { return }
        let share = shares[index]
        let folder = URL(fileURLWithPath: share.folderPath).standardizedFileURL
        let shareName = share.name
        shares[index].state = .loading
        scanTasks[shareID]?.cancel()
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
            shares[index].albums = []
            shares[index].trackCount = 0
            shares[index].state = .failed(message)
        }
    }

    /// The lease covering a path, for a player that wants to hold the scope
    /// itself — the same hook [LocalLibrary] exposes. The store already holds
    /// every share's lease for its own lifetime, so playback through the
    /// engine is covered without this; it is here for parity and for any
    /// reader that outlives a scan.
    func accessLease(for source: String?) -> SecurityScopedResourceLease? {
        guard let source else { return nil }
        return leases.values.first { $0.covers(source) }
    }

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
                // Untagged files parse fine but carry empty strings; give them
                // the same fallbacks as the unreadable path so rows never
                // render invisible zero-height text.
                tracks.append(SMBTrack(
                    path: path,
                    title: meta.title.isEmpty ? fileName : meta.title,
                    artist: meta.artist.isEmpty ? "Unknown artist" : meta.artist,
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
                    artist: "Unknown artist",
                    album: "",
                    durationSeconds: 0,
                    dateAdded: dates.added,
                    dateModified: dates.modified
                ))
            }
        }

        guard !tracks.isEmpty else { return .empty }

        // Albums are the parent folder. The root folder takes the share's name
        // rather than a path component nobody chose.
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

    /// The file's own dates, read once per file during the scan.
    nonisolated private static func fileDates(at path: String) -> (added: Date?, modified: Date?) {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return (nil, nil) }
        return (values.creationDate, values.contentModificationDate)
    }

    /// The cover filed in a folder, when it filed one. Names that say what
    /// they are (`cover`, `folder`, `album`, `front`) win over an arbitrary
    /// picture; everything else is taken in reading order so the choice is
    /// stable between scans.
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
    /// A share track plays like any local file: the engine opens the path
    /// directly, so playback, seek, gapless and crossfade all come from the
    /// same code path as On Device. The share's security-scoped lease is held
    /// by [SMBStore] for as long as the share is configured, which is what
    /// lets the engine read the path at all on iOS.
    static func from(_ track: SMBTrack) -> QueueEntry {
        QueueEntry(
            id: track.path,
            title: track.title.isEmpty
                ? URL(fileURLWithPath: track.path).deletingPathExtension().lastPathComponent
                : track.title,
            artist: track.artist,
            source: track.path,
            thumbnailUrl: track.artworkURL,
            durationText: track.durationSeconds > 0 ? formatDuration(track.durationSeconds) : nil,
            albumName: track.album.isEmpty ? nil : track.album,
            artworkData: nil,
            isLocal: true
        )
    }
}
