import Foundation

/// Pure library building and source resolution for direct SMB shares, kept
/// free of store and UI dependencies so the check script compiles it directly.
///
/// ## Path convention
///
/// Every path here is share-relative from the share root, forward slashes.
/// `listLibrary` returns entries whose paths already include the library
/// root folder; this builder uses them as-is and never prepends the folder
/// again. The loopback server likewise receives the full share-relative path
/// and has no basePath of its own.
///
/// ## Metadata from folders
///
/// With no tags read during a scan, the folders say what they can:
/// `Artist/Album/01 - Title.flac` gives album = parent folder, artist =
/// grandparent folder (when it exists below the library root), and a leading
/// track number is stripped from the title and used for ordering. Titles that
/// legitimately start with a number — "99 Problems", "7 rings" — keep it: a
/// number counts as a track number only when followed by a separator
/// (` `, `-`, `.`, `_`) and more text.
enum SMBDirectLibrary {

    /// One scanned audio file, before the store wraps it in an SMBTrack.
    struct ScannedTrack: Equatable {
        /// Share-relative path from the share root.
        let path: String
        let title: String
        let artist: String
        let album: String
        let trackNumber: UInt32
    }

    /// One folder's worth of tracks, with the cover filed beside them.
    struct ScannedAlbum: Equatable {
        /// The folder's share-relative path; empty for the library root.
        let id: String
        let name: String
        /// Share-relative path of a cover image filed in the folder.
        let coverPath: String?
        let songs: [ScannedTrack]
    }

    /// The result of a scan: albums and a total track count.
    struct ScanResult: Equatable {
        let albums: [ScannedAlbum]
        let trackCount: Int
    }

    /// One entry from a directory listing, share-relative.
    struct ListingEntry: Equatable {
        let path: String
        let isDirectory: Bool
        let size: UInt64
    }

    // MARK: - Metadata from paths

    /// Strips a leading track number from a file name.
    ///
    /// A number counts as a track number only when followed by a separator
    /// and more text. The separator rule:
    /// - `-`, `.` or `_` always mark a track number: "01 - Title", "01.Title",
    ///   "01_Title", "1 - Title" all strip.
    /// - A space only marks a track number when the number is zero-padded:
    ///   "01 Title" strips, but "99 Problems" and "7 rings" keep their number
    ///   because those numbers are part of the title, not a track index.
    static func splitTrackNumber(_ fileName: String) -> (title: String, trackNumber: UInt32) {
        // Patterns that unambiguously mark a track number:
        // "01 - Title", "01-Title", "01. Title", "01.Title", "01_Title",
        // "1 - Title" — dash, dot or underscore separator.
        // "01 Title" — zero-padded number followed by a space.
        let patterns = [
            #"^(\d{1,3})\s*[-._]\s*(.+)$"#,       // separator: dash, dot, underscore
            #"^(0\d)\s+(.+)$"#,                    // zero-padded + space: "01 Title"
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(
                   in: fileName,
                   range: NSRange(fileName.startIndex..., in: fileName)
               ),
               let numRange = Range(match.range(at: 1), in: fileName),
               let titleRange = Range(match.range(at: 2), in: fileName),
               let number = UInt32(fileName[numRange]) {
                let title = fileName[titleRange].trimmingCharacters(in: .whitespaces)
                if !title.isEmpty {
                    return (title, number)
                }
            }
        }
        return (fileName, 0)
    }

    /// Derives title, artist, album and track number from a share-relative
    /// path and the library root folder.
    ///
    /// `Artist/Album/01 - Title.flac` under a library root of `Music` gives
    /// album = "Album", artist = "Artist", title = "Title", track = 1. The
    /// artist is the grandparent folder only when it sits below the library
    /// root; at the root itself there is no artist to derive.
    static func metadata(for path: String, libraryRoot: String) -> (title: String, artist: String, album: String, trackNumber: UInt32) {
        let fileName = path.split(separator: "/").last.map(String.init) ?? path
        let baseName = fileName.split(separator: ".").dropLast().joined(separator: ".")
        let (title, trackNumber) = splitTrackNumber(
            baseName.isEmpty ? fileName : baseName
        )

        let components = path.split(separator: "/").map(String.init)
        let rootComponents = libraryRoot.isEmpty ? [] : libraryRoot.split(separator: "/").map(String.init)
        // Folders below the library root, excluding the file name. Convert to
        // Array: ArraySlice preserves the original indices, so subscripting it
        // with a count-derived offset would read out of bounds.
        let foldersBelowRoot = Array(components.dropLast().dropFirst(rootComponents.count))

        let album = foldersBelowRoot.last ?? ""
        let artist = foldersBelowRoot.count >= 2 ? foldersBelowRoot[foldersBelowRoot.count - 2] : ""

        return (
            title: title.isEmpty ? fileName : title,
            artist: artist,
            album: album,
            trackNumber: trackNumber
        )
    }

    // MARK: - Album building

    /// Builds albums from a flat list of share-relative audio paths and image
    /// paths. Albums are the parent folder; the library root folder takes the
    /// share's display name. Covers are the pictures filed beside the tracks,
    /// preferring names that say what they are.
    static func buildAlbums(
        audioPaths: [String],
        imagePaths: [String],
        libraryRoot: String,
        displayName: String
    ) -> ScanResult {
        guard !audioPaths.isEmpty else {
            return ScanResult(albums: [], trackCount: 0)
        }

        // Group images by their parent folder.
        var imagesByFolder: [String: [String]] = [:]
        for imagePath in imagePaths {
            let parent = imagePath.split(separator: "/").dropLast().joined(separator: "/")
            imagesByFolder[parent, default: []].append(imagePath)
        }

        // Group audio by parent folder.
        var folders: [String: [ScannedTrack]] = [:]
        var order: [String] = []
        for path in audioPaths {
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            if folders[parent] == nil { order.append(parent) }
            let meta = metadata(for: path, libraryRoot: libraryRoot)
            folders[parent, default: []].append(ScannedTrack(
                path: path,
                title: meta.title,
                artist: meta.artist.isEmpty ? String(localized: "Unknown artist") : meta.artist,
                album: meta.album,
                trackNumber: meta.trackNumber
            ))
        }

        let albums = order.map { parent -> ScannedAlbum in
            let songs = (folders[parent] ?? []).sorted { a, b in
                if a.trackNumber != b.trackNumber && a.trackNumber > 0 && b.trackNumber > 0 {
                    return a.trackNumber < b.trackNumber
                }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
            let isRoot = parent == libraryRoot
            let name = isRoot
                ? displayName
                : parent.split(separator: "/").last.map(String.init) ?? parent
            return ScannedAlbum(
                id: parent,
                name: name,
                coverPath: preferredCover(in: imagesByFolder[parent] ?? []),
                songs: songs
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        return ScanResult(albums: albums, trackCount: audioPaths.count)
    }

    /// The cover filed in a folder, when it filed one. Names that say what
    /// they are (`cover`, `folder`, `album`, `front`) win over an arbitrary
    /// picture; everything else is taken in reading order so the choice is
    /// stable between scans.
    static func preferredCover(in images: [String]) -> String? {
        guard !images.isEmpty else { return nil }
        let named = images.filter { image in
            let base = image.split(separator: "/").last.map {
                $0.split(separator: ".").dropLast().joined(separator: ".").lowercased()
            } ?? ""
            return ["cover", "folder", "album", "front", "albumart"].contains { base.contains($0) }
        }
        let pool = named.isEmpty ? images : named
        return pool.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.first
    }

    // MARK: - Source resolution

    /// A share record's identity for source matching: host, port, share and
    /// the library root folder within the share.
    struct ShareIdentity: Equatable {
        let recordID: String
        let host: String
        let port: UInt16
        let share: String
        let folder: String
    }

    /// Resolves a stable `smb://` source to the share record that owns it and
    /// the share-relative path within that share.
    ///
    /// The record whose folder contains the path wins: two records can point
    /// at the same share under different folders, and a source under one
    /// record's folder must resolve to that record, not the other. When
    /// folders overlap (one is a prefix of the other), the longer folder wins.
    static func resolve(
        source: String,
        shares: [ShareIdentity]
    ) -> (recordID: String, path: String)? {
        guard source.hasPrefix("smb://") else { return nil }

        var best: (recordID: String, path: String, folderLength: Int)?
        for share in shares {
            guard let path = SMBClientConfig.relativePath(
                source, host: share.host, port: share.port, share: share.share
            ) else { continue }
            // The path must be within this record's folder (or the folder is
            // the share root, which contains everything).
            if share.folder.isEmpty || path.hasPrefix(share.folder + "/") || path == share.folder {
                if best == nil || share.folder.count > best!.folderLength {
                    best = (share.recordID, path, share.folder.count)
                }
            }
        }
        guard let best else { return nil }
        return (best.recordID, best.path)
    }
}
