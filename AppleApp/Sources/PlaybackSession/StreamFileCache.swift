import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import BitChordShared

/// Disk LRU of completed stream files — Apple stand-in for upstream `AudioCache`
/// + `DynamicLruCacheEvictor`. Keyed by video id, ceiling from Settings
/// (512 MB–10 GB). Whole files rather than Media3 spans: the easy path on
/// Apple, and it never evicts a track's opening while keeping its tail.
actor StreamFileCache {
    static let shared = StreamFileCache()

    private let directory: URL?
    private var verifiedFiles: [String: (bytes: Int64, modified: Date, hash: String)] = [:]
    private var aliases: [String: [URL]]?
    private var verifiedSources: [String: (hash: String, mediaID: String)] = [:]
    private var rememberedEntries: [String: QueueEntry] = [:]
    private var artworkTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var cacheGeneration = CacheGeneration()
    private var pendingClearPaths: Set<String> = []
    private let artworkStore: OfflineArtworkStore
    init(directory: URL? = nil, artworkStore: OfflineArtworkStore = .shared) { self.directory = directory; self.artworkStore = artworkStore }

    private static let defaultLimit: Int64 = 512 * 1024 * 1024
    private static let extensions = ["m4a", "mp4", "webm", "m4v", "aac", "flac", "ogg", "opus", "mp3", "wav", "aiff"]

    struct Manifest: Codable {
        var version: Int = 1
        var codec: String
        var kbps: Int
        var quality: String
        var sourceIdentity: String
        var recordingIdentity: String
        var complete: Bool
        var bytes: Int64
        var sha256: String
        var youtubeVideoId: String? = nil
        var relativeLoudnessDb: Double? = nil
        var durationSeconds: Int? = nil
        var playbackMediaId: String? = nil
        var recordingVerified: Bool? = nil
        var entry: QueueEntry? = nil
    }
    private var inFlight: [String: (path: String, quality: String, kbps: Int, loudnessDb: Double?, youtubeVideoId: String?, durationSeconds: Int?)] = [:]
    nonisolated static var qualityIdentity: String {
        let wifi = PlatformSettings.shared.getString(key: "audio_quality_wifi", default: "LOSSLESS")
        let cellular = PlatformSettings.shared.getString(key: "audio_quality_cellular", default: "HIGH")
        let musicOnly = PlatformSettings.shared.getBoolean(key: "prefer_music_only", default: false)
        let codec = PlatformSettings.shared.getString(key: "ytm_codec_preference", default: "AUTO")
        // Added only when on, so what is already cached stays good without it.
        let premium = PlatformSettings.shared.getBoolean(key: "youtube_premium_audio", default: false) ? "|premium" : ""
        return "\(wifi)|\(cellular)|\(musicOnly)|\(codec)\(premium)"
    }
    private func manifestURL(_ path: String) -> URL { URL(fileURLWithPath: path).appendingPathExtension("json") }
    private func hashFile(_ path: String) -> String? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        var hash = SHA256()
        do { while true { let data = try file.read(upToCount: 65536) ?? Data(); if data.isEmpty { break }; hash.update(data: data) } } catch { return nil }

        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    var folder: URL {
        if let directory { try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); return directory }
        return DiskCache.cachesSubfolder("audio")
    }

    private func verified(_ path: String, manifest: Manifest) -> Bool {
        guard manifest.version == 1, manifest.complete, manifest.bytes > 0,
              !FileManager.default.fileExists(atPath: path + ".failed"),
              !FileManager.default.fileExists(atPath: path + ".playback-cancelled"),
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let bytes = attributes[.size] as? NSNumber, bytes.int64Value == manifest.bytes,
              let modified = attributes[.modificationDate] as? Date else { return false }
        if let known = verifiedFiles[path], known.bytes == manifest.bytes,
           known.modified == modified, known.hash == manifest.sha256 { return true }
        guard hashFile(path) == manifest.sha256 else { verifiedFiles[path] = nil; return false }
        if verifiedFiles.count >= 256 { verifiedFiles.removeAll(keepingCapacity: true) }
        verifiedFiles[path] = (manifest.bytes, modified, manifest.sha256)
        return true
    }

    /// Network ceilings limit fetched bytes, not files already on disk. Keep the
    /// music-video and codec preferences separate so a preference change still
    /// takes effect. Identities saved before the codec preference existed carry
    /// three components; the missing codec rung reads as the default "AUTO".
    nonisolated static func compatiblePlaybackIdentity(_ saved: String, _ current: String) -> Bool {
        let old = saved.split(separator: "|"), new = current.split(separator: "|")
        guard old.count >= 3, new.count >= 3 else { return saved == current }
        let oldCodec = old.count >= 4 ? old[3] : "AUTO"
        let newCodec = new.count >= 4 ? new[3] : "AUTO"
        return old[2] == new[2] && oldCodec == newCodec
    }

    private func aliasedFiles(for id: String) -> [URL] {
        if aliases == nil {
            aliases = [:]
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "json" {
                if let data = try? Data(contentsOf: file), let manifest = try? JSONDecoder().decode(Manifest.self, from: data), manifest.recordingVerified == true, let id = manifest.playbackMediaId {
                    aliases?[id, default: []].append(file.deletingPathExtension())
                }
            }
        }
        return aliases?[id] ?? []
    }

    func path(for videoId: String, maxKbps: Int = Int.max, requireLossless: Bool = false, allowGrowing: Bool = true, allowQualityFallback: Bool = false, onlyOriginal: Bool = false) -> String? {
        purgeReleasedFiles()
        if allowGrowing, let active = inFlight[videoId],
           (active.quality == Self.qualityIdentity || (allowQualityFallback && Self.compatiblePlaybackIdentity(active.quality, Self.qualityIdentity))),
           FileManager.default.fileExists(atPath: active.path),
           !FileManager.default.fileExists(atPath: active.path + ".failed"),
           !FileManager.default.fileExists(atPath: active.path + ".playback-cancelled"),
           !requireLossless, active.kbps <= maxKbps,
           !onlyOriginal || active.youtubeVideoId == videoId { return active.path }
        let candidates = (onlyOriginal ? [] : aliasedFiles(for: videoId)) + Self.extensions.map { cachedURL(for: videoId, ext: $0) }
        for dest in candidates {
        guard !FileManager.default.fileExists(atPath: dest.path + ".failed"),
              !FileManager.default.fileExists(atPath: dest.path + ".playback-cancelled"),
              let data = try? Data(contentsOf: manifestURL(dest.path)),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.version == 1, manifest.complete, manifest.codec != "unknown",
              manifest.recordingIdentity == videoId || (manifest.playbackMediaId == videoId && manifest.recordingVerified == true),
              !onlyOriginal || manifest.youtubeVideoId == videoId,
              (manifest.quality == Self.qualityIdentity || (allowQualityFallback && Self.compatiblePlaybackIdentity(manifest.quality, Self.qualityIdentity))),
              manifest.kbps <= maxKbps,
              !requireLossless || ["FLAC", "ALAC", "PCM"].contains(manifest.codec),
              verified(dest.path, manifest: manifest) else { continue }
        // A legacy entry needs a fresh resolution: its quality and completion
        // cannot be established from a file extension. Keep its bytes for any
        // active reader while the new rendition is resolved.

        DiskCache.touch(manifestURL(dest.path))
        return dest.path
        }
        return nil
    }

    /// Downloads can adopt verified completed YouTube bytes, independent of
    /// streaming network ceilings. Substitute renditions need their own identity.
    func completedDownloadPath(videoId: String, requireLossless: Bool, minimumKbps: Int, maximumKbps: Int = Int.max) -> String? {
        for ext in Self.extensions {
            let dest = cachedURL(for: videoId, ext: ext)
            guard let data = try? Data(contentsOf: manifestURL(dest.path)),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                  manifest.complete, manifest.recordingIdentity == videoId,
                  manifest.youtubeVideoId == videoId, manifest.kbps >= minimumKbps, manifest.kbps <= maximumKbps,
                  !requireLossless || ["FLAC", "ALAC", "PCM"].contains(manifest.codec.uppercased()),
                  verified(dest.path, manifest: manifest) else { continue }
            return dest.path
        }
        return nil
    }

    private struct LoudnessCache: Codable {
        var sourceSHA256: String
        var measurementVersion: String
        var trackLufs: Double
        var truePeakDbtp: Double?
    }
    func measuredLoudness(at path: String) -> LoudnessMeasurement? {
        let url = URL(fileURLWithPath: path).appendingPathExtension("loudness.json")
        guard let data = try? Data(contentsOf: url), let entry = try? JSONDecoder().decode(LoudnessCache.self, from: data),
              entry.measurementVersion == "ebur128-0.1.10-stereo", entry.sourceSHA256 == hashFile(path) else { return nil }
        return LoudnessMeasurement(trackLufs: entry.trackLufs, albumLufs: nil, truePeakDbtp: entry.truePeakDbtp)
    }
    func storeMeasurement(_ measurement: LoudnessMeasurement, at path: String) {
        guard let hash = hashFile(path) else { return }
        let entry = LoudnessCache(sourceSHA256: hash, measurementVersion: "ebur128-0.1.10-stereo", trackLufs: measurement.trackLufs, truePeakDbtp: measurement.truePeakDbtp)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: URL(fileURLWithPath: path).appendingPathExtension("loudness.json"), options: .atomic)
    }

    func metadata(at path: String) -> Manifest? {
        if let data = try? Data(contentsOf: manifestURL(path)) {
            return try? JSONDecoder().decode(Manifest.self, from: data)
        }
        if let entry = inFlight.first(where: { $0.value.path == path }) {
            return Manifest(codec: "unknown", kbps: entry.value.kbps, quality: entry.value.quality, sourceIdentity: "growing", recordingIdentity: entry.key, complete: false, bytes: 0, sha256: "", youtubeVideoId: entry.value.youtubeVideoId, relativeLoudnessDb: entry.value.loudnessDb, durationSeconds: entry.value.durationSeconds)
        }
        return nil
    }

    /// The download has its first bytes. Later resolves of the same track must
    /// join this file instead of starting a second fetch at the handoff.
    /// Capture this before a stream transfer starts and pass it to
    /// `noteGrowing` and `store`. A clear advances the token without canceling
    /// a reader; work that started before that clear cannot republish afterward.
    func generationToken() -> UInt64 { cacheGeneration.value }

    func noteGrowing(videoId: String, path: String, kbps: Int = 0, quality: String? = nil, relativeLoudnessDb: Double? = nil, youtubeVideoId: String? = nil, durationSeconds: Int? = nil, generation: UInt64) {
        guard cacheGeneration.accepts(generation) else { return }
        guard !FileManager.default.fileExists(atPath: path + ".complete") else { return }
        inFlight[videoId] = (path, quality ?? Self.qualityIdentity, kbps, relativeLoudnessDb, youtubeVideoId, durationSeconds)
    }

    /// The download failed before it finished. Drop the pointer so the next
    /// resolve fetches again. The bytes already handed to a player stay put.
    func dropGrowing(videoId: String, path: String? = nil) {
        if path == nil || inFlight[videoId]?.path == path { inFlight.removeValue(forKey: videoId) }
    }

    func store(_ videoId: String, path: String, sourceIdentity: String = "unknown", codec: String = "unknown", kbps: Int = 0, quality: String? = nil, relativeLoudnessDb: Double? = nil, youtubeVideoId: String? = nil, durationSeconds: Int? = nil, generation: UInt64) {
        defer { if inFlight[videoId]?.path == path { inFlight.removeValue(forKey: videoId) } }
        guard cacheGeneration.accepts(generation) else { return }
        guard !FileManager.default.fileExists(atPath: path + ".failed"),
              !FileManager.default.fileExists(atPath: path + ".grow") || FileManager.default.fileExists(atPath: path + ".complete") else { return }
        let suppliedExtension = URL(fileURLWithPath: path).pathExtension.lowercased()
        let ext = Self.extensions.contains(suppliedExtension) ? suppliedExtension : (AudioDownloadContainer.fileExtension(at: path) ?? suppliedExtension)
        let dest = cachedURL(for: videoId, ext: ext)
        let fm = FileManager.default
        if dest.path != path {
            let staged = folder.appendingPathComponent(".incoming-" + UUID().uuidString)
            defer { try? fm.removeItem(at: staged) }
            do {
                try fm.copyItem(atPath: path, toPath: staged.path)
                if fm.fileExists(atPath: dest.path) { _ = try fm.replaceItemAt(dest, withItemAt: staged) }
                else { try fm.moveItem(at: staged, to: dest) }
            } catch { return }
            // Leave `path` in place: the decoder may still be reading that file.
        }
        DiskCache.allowLockedPlayback(dest)
        guard let bytes = (try? fm.attributesOfItem(atPath: dest.path)[.size]) as? NSNumber,
              let hash = hashFile(dest.path), bytes.int64Value > 0 else { return }
        let playbackMediaId = videoId.contains("#") ? String(videoId.prefix(while: { $0 != "#" })) : nil
        let cachedCodec = codec == "unknown" ? (AudioDownloadContainer.fileExtension(at: dest.path)?.uppercased() ?? codec) : codec
        let recordingVerified = playbackMediaId.map { $0.hasPrefix("src:") || $0.hasPrefix("saavn:") || (verifiedSources[videoId]?.hash == hash && verifiedSources[videoId]?.mediaID == $0) } ?? true
        let entry = rememberedEntries[playbackMediaId ?? videoId]
        let manifest = Manifest(codec: cachedCodec, kbps: kbps, quality: quality ?? Self.qualityIdentity, sourceIdentity: sourceIdentity, recordingIdentity: videoId, complete: true, bytes: bytes.int64Value, sha256: hash, youtubeVideoId: youtubeVideoId, relativeLoudnessDb: relativeLoudnessDb, durationSeconds: durationSeconds, playbackMediaId: playbackMediaId, recordingVerified: recordingVerified, entry: entry)
        guard let data = try? JSONEncoder().encode(manifest), (try? data.write(to: manifestURL(dest.path), options: .atomic)) != nil else { return }
        // A post-clear transfer can legitimately republish this same cache key.
        // Its new file replaces the old inode, so the old reader's deferred
        // cleanup marker must not later delete the fresh cache entry.
        pendingClearPaths = CacheClearPolicy.removingRepublishedPath(dest.path, from: pendingClearPaths)
        inFlight.removeValue(forKey: videoId)
        if let playbackMediaId { aliases?[playbackMediaId]?.removeAll { $0 == dest } }
        if let playbackMediaId, recordingVerified {
            _ = aliasedFiles(for: playbackMediaId)
            aliases?[playbackMediaId]?.removeAll { $0 == dest }
            aliases?[playbackMediaId, default: []].insert(dest, at: 0)
        }
        DiskCache.touch(manifestURL(dest.path))
        trim(keeping: videoId)
        if let entry { preserveArtwork(entry, path: dest.path, allowNetwork: true) }
    }

    /// Preserve names and covers even if listening history or the image LRU is cleared.
    func remember(_ entry: QueueEntry, allowNetwork: Bool = true) async {
        var metadata = entry; metadata.artworkData = nil
        if rememberedEntries.count >= 128, rememberedEntries[entry.id] == nil,
           let expired = rememberedEntries.keys.first(where: { id in !inFlight.keys.contains(where: { String($0.prefix(while: { $0 != "#" })) == id }) }) {
            rememberedEntries[expired] = nil
        }
        rememberedEntries[entry.id] = metadata
        if let bytes = entry.artworkData, let url = entry.thumbnailUrl {
            let headers = LocalArtwork.isReference(url) ? [:] : WebDavBridge.shared.playbackHeaders(fileUrl: url)
            await artworkStore.cache(data: bytes, url: url, headers: headers)
        }
        let candidates = aliasedFiles(for: entry.id) + Self.extensions.map { cachedURL(for: entry.id, ext: $0) }
        for file in Set(candidates) {
            guard var manifest = self.metadata(at: file.path), manifest.complete,
                  manifest.recordingIdentity == entry.id || (manifest.playbackMediaId == entry.id && manifest.recordingVerified == true),
                  FileManager.default.fileExists(atPath: file.path) else { continue }
            var saved = metadata
            if let url = saved.thumbnailUrl, LocalArtwork.isReference(url),
               let original = manifest.entry?.thumbnailUrl, !LocalArtwork.isReference(original) {
                saved.thumbnailUrl = original
            }
            manifest.entry = saved
            rememberedEntries[entry.id] = saved
            if let encoded = try? JSONEncoder().encode(manifest) { try? encoded.write(to: manifestURL(file.path), options: .atomic) }
            preserveArtwork(entry, path: file.path, allowNetwork: allowNetwork)
        }
    }
    private func preserveArtwork(_ entry: QueueEntry, path: String, allowNetwork: Bool) {
        artworkTasks[path]?.task.cancel()
        let id = UUID(), store = artworkStore
        let task = Task(priority: .utility) { [weak self] in
            await OfflineArtwork.preserve(entry, audioPath: path, store: store, allowNetwork: allowNetwork)
            await self?.finishedArtwork(path: path, id: id)
        }
        artworkTasks[path] = (id, task)
    }
    private func finishedArtwork(path: String, id: UUID) {
        if artworkTasks[path]?.id == id { artworkTasks[path] = nil }
    }

    func markRecordingVerified(mediaID: String, cacheKey: String, sourcePath: String) {
        guard !FileManager.default.fileExists(atPath: sourcePath + ".failed"), let hash = hashFile(sourcePath) else { return }
        if verifiedSources.count >= 128 { verifiedSources.removeAll(keepingCapacity: true) }
        verifiedSources[cacheKey] = (hash, mediaID)
        let cached = cachedURL(for: cacheKey)
        guard var manifest = metadata(at: cached.path), manifest.sha256 == hash else { return }
        manifest.recordingVerified = true; manifest.playbackMediaId = mediaID
        guard let data = try? JSONEncoder().encode(manifest), (try? data.write(to: manifestURL(cached.path), options: .atomic)) != nil else { return }
        _ = aliasedFiles(for: mediaID)
        aliases?[mediaID]?.removeAll { $0 == cached }
        aliases?[mediaID, default: []].insert(cached, at: 0)
    }

    func storeDuration(_ seconds: Int, at path: String) {
        guard seconds > 0, var manifest = metadata(at: path) else { return }
        manifest.durationSeconds = seconds
        if let data = try? JSONEncoder().encode(manifest) { try? data.write(to: manifestURL(path), options: .atomic) }
    }

    func clear() {
        cacheGeneration.advance()
        artworkTasks.values.forEach { $0.task.cancel() }; artworkTasks.removeAll()
        rememberedEntries.removeAll()
        inFlight.removeAll()
        verifiedFiles.removeAll()
        aliases = nil
        verifiedSources.removeAll()
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let audio = files.filter { Self.extensions.contains($0.pathExtension.lowercased()) }
        let audioPaths = Set(audio.map(\.path))
        let activeReaderPaths = Set(audio.filter { sourceHasPlaybackReaders(source: $0.path) }.map(\.path))
        let deferredPaths = CacheClearPolicy.pathsToDeferDeletion(audioPaths: audioPaths, activeReaderPaths: activeReaderPaths)
        for file in audio {
            if deferredPaths.contains(file.path) {
                pendingClearPaths.insert(file.path)
                try? FileManager.default.removeItem(at: manifestURL(file.path))
                try? FileManager.default.removeItem(at: file.appendingPathExtension("loudness.json"))
                try? FileManager.default.removeItem(at: OfflineArtworkStore.coverURL(audioPath: file.path))
                try? FileManager.default.removeItem(at: file.appendingPathExtension("artwork.json"))
            } else {
                try? FileManager.default.removeItem(at: file)
                for sidecar in [manifestURL(file.path), file.appendingPathExtension("loudness.json"), OfflineArtworkStore.coverURL(audioPath: file.path), file.appendingPathExtension("artwork.json")] {
                    try? FileManager.default.removeItem(at: sidecar)
                }
            }
        }
        for file in files where !audioPaths.contains(file.path) {
            try? FileManager.default.removeItem(at: file)
        }
        purgeReleasedFiles()
    }

    private func purgeReleasedFiles() {
        for path in Array(pendingClearPaths) where !sourceHasPlaybackReaders(source: path) {
            try? FileManager.default.removeItem(atPath: path)
            pendingClearPaths.remove(path)
        }
    }

    // MARK: - What is on disk

    /// One cached track, as the Cached Songs list needs it.
    struct CachedEntry: Identifiable, Sendable {
        let videoId: String
        let bytes: Int64
        let durationSeconds: Int?
        let codec: String
        let modified: Date
        var entry: QueueEntry? = nil
        var artworkReference: String? = nil

        var id: String { videoId }
    }

    /// Every finished track in the cache, newest first.
    ///
    /// The manifest is what says whether a file is a finished track or a
    /// half-written one, so a file without a readable manifest is not listed —
    /// it is not something the listener could play from the cache anyway.
    func entries() -> [CachedEntry] {
        purgeReleasedFiles()
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )) ?? []
        var out: [CachedEntry] = []
        for manifestFile in urls where manifestFile.pathExtension == "json" {
            guard let data = try? Data(contentsOf: manifestFile),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                  manifest.complete,
                  (!manifest.recordingIdentity.contains("#") && manifest.playbackMediaId == nil) || manifest.recordingVerified == true else { continue }
            let audio = manifestFile.deletingPathExtension()
            guard FileManager.default.fileExists(atPath: audio.path) else { continue }
            let values = try? audio.resourceValues(forKeys: Set(keys))
            out.append(CachedEntry(
                videoId: manifest.playbackMediaId ?? manifest.youtubeVideoId ?? manifest.recordingIdentity,
                bytes: Int64(values?.fileSize ?? 0),
                durationSeconds: manifest.durationSeconds,
                codec: manifest.codec,
                modified: values?.contentModificationDate ?? .distantPast,
                entry: manifest.entry,
                artworkReference: FileManager.default.fileExists(atPath: OfflineArtworkStore.coverURL(audioPath: audio.path).path) ? LocalArtwork.reference(path: audio.path) : nil
            ))
        }
        var seen: Set<String> = []
        return out.sorted { $0.modified > $1.modified }.filter { seen.insert($0.videoId).inserted }
    }

    /// Drops one track's cached audio and its manifest.
    func remove(_ videoId: String) {
        forget(videoId: videoId)
    }

    /// Drops everything cached for one track, and forgets where it was growing.
    ///
    /// The growing path has to go too, and not only the finished copy: a revert
    /// sends the track back to YouTube's own upload, and leaving the old file in
    /// `inFlight` means the next `path(for:)` finds it still there and hands
    /// back the exact copy the listener just rejected — so the revert appears to
    /// do nothing. Every extension is tried because the cached file's extension
    /// is whichever one the source offered, and the rejected copy is the one
    /// nobody remembers the extension of.
    func forget(videoId: String) {
        let growing = inFlight.removeValue(forKey: videoId)
        let fm = FileManager.default
        for file in aliasedFiles(for: videoId) {
            artworkTasks.removeValue(forKey: file.path)?.task.cancel()
            OfflineArtworkStore.remove(audioPath: file.path)
            try? fm.removeItem(at: file); try? fm.removeItem(at: manifestURL(file.path))
        }
        aliases?[videoId] = nil
        for ext in Self.extensions {
            let url = folder.appendingPathComponent("\(Self.sanitized(videoId)).\(ext)")
            if fm.fileExists(atPath: url.path) {
                artworkTasks.removeValue(forKey: url.path)?.task.cancel()
                try? fm.removeItem(at: url); try? fm.removeItem(at: manifestURL(url.path))
                OfflineArtworkStore.remove(audioPath: url.path)
            }
        }
        if let growing, growing.path != folder.path {
            try? fm.removeItem(atPath: growing.path)
        }
    }

    func trim(keeping videoId: String? = nil, limitBytes: Int64? = nil) {
        purgeReleasedFiles()
        let limit = limitBytes ?? PlatformSettings.shared.getLong(key: "audio_cache_limit_bytes", default: Self.defaultLimit)
        let files = FileManager.default
        let urls = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        var total = urls.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let audio = urls.filter { Self.extensions.contains($0.pathExtension) }.sorted {
            ((try? manifestURL($0.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < ((try? manifestURL($1.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for file in audio where total > limit {
            guard file.deletingPathExtension().lastPathComponent != videoId.map(Self.sanitized),
                  !sourceHasPlaybackReaders(source: file.path) else { continue }
            if let id = metadata(at: file.path)?.playbackMediaId {
                aliases?[id]?.removeAll { $0 == file }
                if aliases?[id]?.isEmpty == true { aliases?[id] = nil }
            }
            artworkTasks.removeValue(forKey: file.path)?.task.cancel()
            for part in [file, manifestURL(file.path), file.appendingPathExtension("loudness.json"), OfflineArtworkStore.coverURL(audioPath: file.path), file.appendingPathExtension("artwork.json")] {
                let bytes = Int64((try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                if (try? files.removeItem(at: part)) != nil { total -= bytes }
            }
            verifiedFiles[file.path] = nil
        }
    }

    private func cachedURL(for videoId: String, ext: String? = nil) -> URL {
        let safe = Self.sanitized(videoId)
        if let ext, !ext.isEmpty {
            return folder.appendingPathComponent("\(safe).\(ext)")
        }
        for e in Self.extensions {
            let url = folder.appendingPathComponent("\(safe).\(e)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return folder.appendingPathComponent("\(safe).m4a")
    }

    private static func sanitized(_ videoId: String) -> String {
        videoId.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }
}

/// Looping canvas clips, capped at 150 MB like upstream `CanvasCache`.
actor CanvasFileCache {
    static let shared = CanvasFileCache()
    private static let limit: Int64 = 150 * 1024 * 1024
    private struct InFlightDownload {
        let id: UUID
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<URL, Never>]
    }
    private var inFlight: [URL: InFlightDownload] = [:]
    private var renditionTasks: [URL: Task<URL?, Never>] = [:]
    private static let maxLockScreenBytes = 40 * 1024 * 1024

    var folder: URL { DiskCache.cachesSubfolder("canvas") }

    func cachedFile(for remote: URL) async -> URL {
        if remote.isFileURL { return remote }
        let ext = remote.pathExtension.lowercased()
        // AVPlayer must see an HLS playlist as a network resource so it can
        // resolve and fetch its media segments. Do not snapshot the playlist
        // into a local file, where its relative segment URLs would break.
        if ["m3u", "m3u8"].contains(ext) { return remote }
        // Keep the container extension on disk; AVPlayer uses it when opening
        // the downloaded movie as a local asset.
        guard ["mp4", "m4v", "mov", "webm"].contains(ext) else { return remote }
        let dest = folder.appendingPathComponent("\(DiskCache.hashName(remote.absoluteString)).\(ext)")
        if FileManager.default.fileExists(atPath: dest.path) {
            DiskCache.touch(dest)
            return dest
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: remote)
                    return
                }
                registerWaiter(continuation, id: waiterID, remote: remote, destination: dest)
            }
        } onCancel: {
            Task { await self.cancelWaiter(for: remote, waiterID: waiterID) }
        }
    }

    private func registerWaiter(
        _ continuation: CheckedContinuation<URL, Never>,
        id waiterID: UUID,
        remote: URL,
        destination: URL
    ) {
        if var flight = inFlight[remote] {
            flight.waiters[waiterID] = continuation
            inFlight[remote] = flight
            return
        }

        let operationID = UUID()
        inFlight[remote] = InFlightDownload(id: operationID, task: nil, waiters: [waiterID: continuation])
        let task = Task { [weak self] in
            guard let self else { return }
            let result = await self.download(remote, to: destination)
            await self.finishDownload(for: remote, operationID: operationID, result: result)
        }
        if var flight = inFlight[remote], flight.id == operationID {
            flight.task = task
            inFlight[remote] = flight
        }
    }

    private func cancelWaiter(for remote: URL, waiterID: UUID) {
        guard var flight = inFlight[remote],
              let continuation = flight.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(returning: remote)
        if flight.waiters.isEmpty {
            inFlight[remote] = nil
            flight.task?.cancel()
        } else {
            inFlight[remote] = flight
        }
    }

    private func finishDownload(for remote: URL, operationID: UUID, result: URL) {
        guard let flight = inFlight[remote], flight.id == operationID else { return }
        inFlight[remote] = nil
        for continuation in flight.waiters.values {
            continuation.resume(returning: result)
        }
    }

    private func download(_ remote: URL, to dest: URL) async -> URL {
        guard let session = ProxyTransport.shared.session(for: remote),
              let (data, response) = try? await session.data(for: CanvasMediaRequest.download(remote)),
              !data.isEmpty else { return remote }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            PlaybackDebugLog.shared.record("animated artwork download failed HTTP \(http.statusCode) host=\(remote.host ?? "unknown")")
            return remote
        }
        if let mimeType = response.mimeType?.lowercased(), mimeType.contains("mpegurl") {
            return remote
        }
        if let mimeType = response.mimeType?.lowercased(),
           mimeType.contains("text/") || mimeType.contains("json") { return remote }
        try? data.write(to: dest, options: .atomic)
        if FileManager.default.fileExists(atPath: dest.path) {
            DiskCache.allowLockedPlayback(dest)
            DiskCache.trimFolder(folder, limitBytes: Self.limit)
            return dest
        }
        return remote
    }

    /// Returns an already-cached Lock Screen video on disk without starting a
    /// download or export. Used by preview handlers to grab the exact first
    /// frame immediately when the clip is already warm.
    func cachedLockScreenVideoIfPresent(for remote: URL, aspectRatio: CGFloat) -> URL? {
        let dest = lockScreenURL(for: remote, aspectRatio: aspectRatio)
        if FileManager.default.fileExists(atPath: dest.path) {
            DiskCache.touch(dest)
            return dest
        }
        if !Self.isHLS(remote) {
            let ext = remote.pathExtension.lowercased()
            if ["mp4", "m4v", "mov"].contains(ext) {
                let raw = folder.appendingPathComponent("\(DiskCache.hashName(remote.absoluteString)).\(ext)")
                if FileManager.default.fileExists(atPath: raw.path), aspectRatio >= 0.95 {
                    DiskCache.touch(raw)
                    return raw
                }
            }
        }
        return nil
    }

    /// Resolves any canvas URL (direct MP4 or Apple/community HLS `.m3u8`) into
    /// a local `.mp4` on disk whose aspect ratio matches the system's request
    /// (1:1 for `.square`, 3:4 for `.tall`). Native matching clips are saved
    /// without re-encoding; mismatched ratios (e.g. 1:1 or 9:16 -> 3:4) are
    /// exported with an aspect-fill center crop so no black bars appear.
    func cachedLockScreenVideo(
        for remote: URL, aspectRatio: CGFloat, requestedSize: CGSize? = nil
    ) async -> URL? {
        let targetRatio = aspectRatio > 0 ? aspectRatio : 1.0
        let dest = lockScreenURL(for: remote, aspectRatio: targetRatio)
        if FileManager.default.fileExists(atPath: dest.path) {
            DiskCache.touch(dest)
            DiskCache.allowLockedPlayback(dest)
            return dest
        }
        if let existing = renditionTasks[dest] { return await existing.value }
        let task = Task { [weak self] () -> URL? in
            guard let self else { return nil }
            return await self.prepareLockScreenVideo(
                remote, to: dest, aspectRatio: targetRatio, requestedSize: requestedSize
            )
        }
        renditionTasks[dest] = task
        let result = await task.value
        renditionTasks[dest] = nil
        return result
    }

    private func lockScreenURL(for remote: URL, aspectRatio: CGFloat) -> URL {
        let ratioKey = aspectRatio < 1 ? "3x4" : "1x1"
        return folder.appendingPathComponent(
            "\(DiskCache.hashName(remote.absoluteString))-ls-v1-\(ratioKey).mp4"
        )
    }

    private static func isHLS(_ url: URL) -> Bool {
        ["m3u", "m3u8"].contains(url.pathExtension.lowercased())
    }

    private func prepareLockScreenVideo(
        _ remote: URL, to dest: URL, aspectRatio: CGFloat, requestedSize: CGSize?
    ) async -> URL? {
        let source: URL
        let ownsSource: Bool
        if Self.isHLS(remote) {
            guard let resolved = await downloadHLSToTemporaryMP4(
                remote, targetAspectRatio: aspectRatio, requestedSize: requestedSize
            ) else { return nil }
            source = resolved
            ownsSource = true
        } else {
            let local = await cachedFile(for: remote)
            guard local.isFileURL else { return nil }
            source = local
            ownsSource = false
        }
        defer {
            if ownsSource { try? FileManager.default.removeItem(at: source) }
        }

        let asset = AVURLAsset(url: source)
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).mp4")
        do {
            let playable = try await asset.load(.isPlayable)
            guard playable else { return nil }
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else { return nil }
            let naturalSize = try await track.load(.naturalSize)
            let preferred = try await track.load(.preferredTransform)
            let oriented = CGRect(origin: .zero, size: naturalSize).applying(preferred)
            let width = abs(oriented.width)
            let height = abs(oriented.height)
            guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
            let sourceRatio = width / height
            let nominalRate = try await track.load(.nominalFrameRate)
            let rateWithinLimit = !nominalRate.isFinite || nominalRate <= 60.5

            // Zero-transcode path: keep native matching clips intact.
            if abs(sourceRatio - aspectRatio) <= 0.05 && rateWithinLimit {
                if ownsSource {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: source, to: dest)
                    DiskCache.allowLockedPlayback(dest)
                    DiskCache.trimFolder(folder, limitBytes: Self.limit)
                    return dest
                }
                DiskCache.allowLockedPlayback(source)
                return source
            }

            let duration = try await asset.load(.duration)
            guard duration.isValid, !duration.isIndefinite, duration.seconds > 0 else { return nil }

            let composition = AVMutableComposition()
            guard let compositionTrack = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { return nil }
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration), of: track, at: .zero
            )

            let target = CanvasRenditionGeometry.targetSize(
                sourceWidth: width, sourceHeight: height, aspectRatio: aspectRatio
            )
            let transform = CanvasRenditionGeometry.aspectFillTransform(
                naturalSize: naturalSize, preferredTransform: preferred, targetSize: target
            )
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionTrack)
            layer.setTransform(transform, at: .zero)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
            instruction.layerInstructions = [layer]
            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = target
            // Cap the export at 30 fps: 60 fps doubles hardware H.264 encode
            // power and heat for Lock Screen motion nobody perceives at 60.
            let frameRate = nominalRate.isFinite && nominalRate > 0
                ? max(1, min(30, Int(nominalRate.rounded()))) : 30
            videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(frameRate))
            videoComposition.instructions = [instruction]

            // A cancelled rendition (track skipped, cache invalidated) must
            // not start a hardware encode that nobody will consume.
            guard !Task.isCancelled else { return nil }
            guard let exporter = AVAssetExportSession(
                asset: composition, presetName: AVAssetExportPresetHighestQuality
            ) else { return nil }
            exporter.videoComposition = videoComposition
            exporter.shouldOptimizeForNetworkUse = true
            try await exporter.export(to: temporary, as: .mp4)
            guard FileManager.default.fileExists(atPath: temporary.path) else {
                try? FileManager.default.removeItem(at: temporary)
                return nil
            }
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: temporary, to: dest)
            DiskCache.allowLockedPlayback(dest)
            DiskCache.trimFolder(folder, limitBytes: Self.limit)
            return dest
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            PlaybackDebugLog.shared.record(
                "animated artwork rendition error host=\(remote.host ?? "unknown") ratio=\(aspectRatio) err=\(error.localizedDescription)"
            )
            return nil
        }
    }

    private func downloadHLSToTemporaryMP4(
        _ playlistURL: URL, targetAspectRatio: CGFloat, requestedSize: CGSize?
    ) async -> URL? {
        guard let initialText = await fetchPlaylistText(playlistURL) else { return nil }
        let mediaURL: URL
        let mediaText: String
        let variants = CanvasHLSResolver.parseMaster(initialText, baseURL: playlistURL)
        if !variants.isEmpty {
            guard let picked = CanvasHLSResolver.selectVariant(
                from: variants, targetAspectRatio: targetAspectRatio, requestedSize: requestedSize
            ), let variantText = await fetchPlaylistText(picked.url) else { return nil }
            mediaURL = picked.url
            mediaText = variantText
        } else {
            mediaURL = playlistURL
            mediaText = initialText
        }

        guard let playlist = CanvasHLSResolver.parseMedia(mediaText, baseURL: mediaURL) else {
            PlaybackDebugLog.shared.record(
                "animated artwork HLS unsupported playlist host=\(playlistURL.host ?? "unknown")"
            )
            return nil
        }

        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).mp4")
        switch playlist {
        case .singleFile(let fileURL):
            guard let data = await fetchBinary(fileURL, byteRange: nil),
                  !data.isEmpty, data.count <= Self.maxLockScreenBytes else { return nil }
            do {
                try data.write(to: temporary, options: .atomic)
                return temporary
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                return nil
            }
        case .segmented(let initSegment, let segments):
            var combined = Data()
            if let initSegment {
                guard let part = await fetchBinary(initSegment.url, byteRange: initSegment.byteRange),
                      !part.isEmpty else { return nil }
                combined.append(part)
            }
            for segment in segments {
                guard let part = await fetchBinary(segment.url, byteRange: segment.byteRange),
                      !part.isEmpty else { return nil }
                if combined.count + part.count > Self.maxLockScreenBytes { return nil }
                combined.append(part)
            }
            guard !combined.isEmpty else { return nil }
            do {
                try combined.write(to: temporary, options: .atomic)
                return temporary
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                return nil
            }
        }
    }

    private func fetchPlaylistText(_ url: URL) async -> String? {
        guard let session = ProxyTransport.shared.session(for: url),
              let (data, response) = try? await session.data(for: CanvasMediaRequest.download(url)),
              !data.isEmpty else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            PlaybackDebugLog.shared.record(
                "animated artwork HLS HTTP \(http.statusCode) host=\(url.host ?? "unknown")"
            )
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func fetchBinary(_ url: URL, byteRange: CanvasHLSResolver.ByteRange?) async -> Data? {
        var request = CanvasMediaRequest.download(url)
        if let byteRange {
            let end = byteRange.offset + byteRange.length - 1
            request.setValue("bytes=\(byteRange.offset)-\(end)", forHTTPHeaderField: "Range")
        }
        guard let session = ProxyTransport.shared.session(for: url),
              let (data, response) = try? await session.data(for: request),
              !data.isEmpty else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            PlaybackDebugLog.shared.record(
                "animated artwork media HTTP \(http.statusCode) host=\(url.host ?? "unknown")"
            )
            return nil
        }
        if let mime = response.mimeType?.lowercased(),
           mime.contains("text/") || mime.contains("json") || mime.contains("mpegurl") {
            return nil
        }
        return data
    }

    func invalidate(_ remote: URL) {
        let prefix = DiskCache.hashName(remote.absoluteString)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil
        )) ?? []
        for url in urls where url.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: url)
        }
        let matching = renditionTasks.filter { $0.key.lastPathComponent.hasPrefix(prefix) }
        for (dest, task) in matching {
            task.cancel()
            renditionTasks[dest] = nil
        }
    }

    func clear() {
        for task in renditionTasks.values { task.cancel() }
        renditionTasks.removeAll()
        DiskCache.clearFolder(folder)
    }
}

/// Pure HLS playlist parser & variant selector for Lock Screen animated artwork.
/// Apple Music and community `.m3u8` playlists resolve to a single contiguous
/// fMP4 file per variant, allowing direct download without transcoding.
enum CanvasHLSResolver {
    struct Variant: Equatable {
        let url: URL
        let width: Int
        let height: Int
        let bandwidth: Int
        let codecs: String
        let isSDR: Bool

        var aspectRatio: CGFloat {
            guard height > 0 else { return 1 }
            return CGFloat(width) / CGFloat(height)
        }
        var maxDimension: Int { max(width, height) }
        var isH264: Bool { codecs.contains("avc1") }
        var isHEVC: Bool { codecs.contains("hvc1") || codecs.contains("hev1") }
    }

    struct ByteRange: Equatable {
        let length: Int
        let offset: Int
    }

    struct Segment: Equatable {
        let url: URL
        let byteRange: ByteRange?
    }

    enum MediaPlaylist: Equatable {
        case singleFile(URL)
        case segmented(initSegment: Segment?, segments: [Segment])
    }

    static func parseMaster(_ text: String, baseURL: URL) -> [Variant] {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var variants: [Variant] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                var uriIndex = i + 1
                while uriIndex < lines.count && (lines[uriIndex].isEmpty || lines[uriIndex].hasPrefix("#")) {
                    uriIndex += 1
                }
                if uriIndex < lines.count,
                   let resolved = URL(string: lines[uriIndex], relativeTo: baseURL)?.absoluteURL {
                    let (w, h) = parseResolution(attrs["RESOLUTION"])
                    let bw = Int(attrs["AVERAGE-BANDWIDTH"] ?? attrs["BANDWIDTH"] ?? "") ?? 0
                    let codecs = (attrs["CODECS"] ?? "").lowercased()
                    let range = (attrs["VIDEO-RANGE"] ?? "SDR").uppercased()
                    variants.append(Variant(
                        url: resolved, width: w, height: h, bandwidth: bw,
                        codecs: codecs, isSDR: range.isEmpty || range == "SDR"
                    ))
                    i = uriIndex
                }
            }
            i += 1
        }
        return variants
    }

    static func selectVariant(
        from variants: [Variant], targetAspectRatio: CGFloat, requestedSize: CGSize?
    ) -> Variant? {
        let supported = variants.filter { $0.codecs.isEmpty || $0.isH264 || $0.isHEVC }
        let pool = supported.isEmpty ? variants : supported
        guard !pool.isEmpty else { return nil }

        let sdr = pool.filter(\.isSDR)
        let colorPool = sdr.isEmpty ? pool : sdr

        let matchingRatio = colorPool.filter {
            $0.width > 0 && $0.height > 0 && abs($0.aspectRatio - targetAspectRatio) <= 0.08
        }
        let ratioPool = matchingRatio.isEmpty ? colorPool : matchingRatio

        // Cap around 1500px so Lock Screen picks crisp ~1080x1440 / 1080x1080
        // (~5–10 MB) rather than 2048x2732 (~60 MB).
        let requestedMax = requestedSize.map { Int(max($0.width, $0.height).rounded()) } ?? 1440
        let ceiling = max(1440, min(1500, requestedMax))
        let capped = ratioPool.filter { $0.maxDimension > 0 && $0.maxDimension <= ceiling }
        let sizedPool: [Variant]
        if !capped.isEmpty {
            let bestDim = capped.map(\.maxDimension).max() ?? 0
            // Keep variants within ~12% of the highest resolution under ceiling.
            let minDim = Int(Double(bestDim) * 0.88)
            sizedPool = capped.filter { $0.maxDimension >= minDim }
        } else {
            let smallestDim = ratioPool.map(\.maxDimension).filter { $0 > 0 }.min() ?? 0
            sizedPool = smallestDim > 0
                ? ratioPool.filter { $0.maxDimension == smallestDim }
                : ratioPool
        }

        // Prefer H.264 when available at reasonable bitrate, otherwise HEVC,
        // and favor moderate bandwidth (~3–6 Mbps) for fast downloads.
        let h264Reasonable = sizedPool.filter { $0.isH264 && ($0.bandwidth == 0 || $0.bandwidth <= 8_000_000) }
        let codecPool = h264Reasonable.isEmpty ? sizedPool : h264Reasonable
        let idealBandwidth = 4_500_000
        return codecPool.min { a, b in
            if a.maxDimension != b.maxDimension { return a.maxDimension > b.maxDimension }
            let da = abs((a.bandwidth > 0 ? a.bandwidth : idealBandwidth) - idealBandwidth)
            let db = abs((b.bandwidth > 0 ? b.bandwidth : idealBandwidth) - idealBandwidth)
            return da < db
        }
    }

    static func parseMedia(_ text: String, baseURL: URL) -> MediaPlaylist? {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var initSegment: Segment?
        var segments: [Segment] = []
        var pendingRange: ByteRange?
        var runningOffset = 0

        for line in lines {
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = attrs["URI"], let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    let range = attrs["BYTERANGE"].flatMap { parseByteRange($0, fallbackOffset: 0) }
                    initSegment = Segment(url: resolved, byteRange: range)
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let raw = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                if let range = parseByteRange(raw, fallbackOffset: runningOffset) {
                    pendingRange = range
                    runningOffset = range.offset + range.length
                }
            } else if !line.hasPrefix("#") {
                if let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                    segments.append(Segment(url: resolved, byteRange: pendingRange))
                }
                pendingRange = nil
            }
        }
        guard !segments.isEmpty else { return nil }

        var uniqueURLs: Set<URL> = Set(segments.map(\.url))
        if let initURL = initSegment?.url { uniqueURLs.insert(initURL) }

        if uniqueURLs.count == 1, let onlyURL = uniqueURLs.first {
            let ext = onlyURL.pathExtension.lowercased()
            guard ext != "ts" else { return nil }
            return .singleFile(onlyURL)
        }

        let allowed = Set(["m4s", "mp4", "m4v", "cmfv", ""])
        guard initSegment != nil, segments.count <= 40,
              segments.allSatisfy({ allowed.contains($0.url.pathExtension.lowercased()) }) else {
            return nil
        }
        return .segmented(initSegment: initSegment, segments: segments)
    }

    private static func parseAttributes(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var inKey = true
        var inQuotes = false
        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "=" && inKey && !inQuotes {
                inKey = false
            } else if ch == "," && !inQuotes {
                let k = key.trimmingCharacters(in: .whitespaces).uppercased()
                if !k.isEmpty { result[k] = value.trimmingCharacters(in: .whitespaces) }
                key = ""; value = ""; inKey = true
            } else if inKey {
                key.append(ch)
            } else {
                value.append(ch)
            }
        }
        let k = key.trimmingCharacters(in: .whitespaces).uppercased()
        if !k.isEmpty { result[k] = value.trimmingCharacters(in: .whitespaces) }
        return result
    }

    private static func parseResolution(_ raw: String?) -> (Int, Int) {
        guard let raw else { return (0, 0) }
        let parts = raw.lowercased().split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return (0, 0) }
        return (w, h)
    }

    private static func parseByteRange(_ raw: String, fallbackOffset: Int) -> ByteRange? {
        let parts = raw.split(separator: "@")
        guard let length = Int(parts[0]), length > 0 else { return nil }
        let offset = parts.count > 1 ? (Int(parts[1]) ?? fallbackOffset) : fallbackOffset
        return ByteRange(length: length, offset: offset)
    }
}

/// Pure geometry helpers for aspect-fill Lock Screen video exports.
enum CanvasRenditionGeometry {
    static func evenSize(_ size: CGSize) -> CGSize {
        func even(_ value: CGFloat) -> CGFloat { max(2, (value / 2).rounded(.down) * 2) }
        return CGSize(width: even(size.width), height: even(size.height))
    }

    /// Picks an even-dimensioned render size matching `aspectRatio` without
    /// upscaling beyond source density or exceeding 1080px on the long edge
    /// (still crisp for the iPhone Lock Screen, without heavy >1080p
    /// re-encodes). Export frame rate is separately capped at 30 fps.
    static func targetSize(
        sourceWidth: CGFloat, sourceHeight: CGFloat, aspectRatio: CGFloat, maxLongEdge: CGFloat = 1080
    ) -> CGSize {
        var targetWidth: CGFloat
        var targetHeight: CGFloat
        if sourceWidth / sourceHeight > aspectRatio {
            targetHeight = sourceHeight
            targetWidth = sourceHeight * aspectRatio
        } else {
            targetWidth = sourceWidth
            targetHeight = sourceWidth / aspectRatio
        }
        let longEdge = max(targetWidth, targetHeight)
        if longEdge > maxLongEdge {
            let scale = maxLongEdge / longEdge
            targetWidth *= scale
            targetHeight *= scale
        }
        return evenSize(CGSize(width: targetWidth, height: targetHeight))
    }

    /// Computes an aspect-fill transform that normalizes `preferredTransform`,
    /// scales to completely cover `targetSize`, and centers the crop so every
    /// frame fills edge-to-edge with zero black bars.
    static func aspectFillTransform(
        naturalSize: CGSize, preferredTransform: CGAffineTransform, targetSize: CGSize
    ) -> CGAffineTransform {
        let sourceRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let width = abs(sourceRect.width)
        let height = abs(sourceRect.height)
        guard width > 0, height > 0 else { return preferredTransform }
        let normalized = preferredTransform.concatenating(
            CGAffineTransform(translationX: -sourceRect.minX, y: -sourceRect.minY)
        )
        let scale = max(targetSize.width / width, targetSize.height / height)
        let tx = (targetSize.width - width * scale) / 2
        let ty = (targetSize.height - height * scale) / 2
        return normalized
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
    }
}

/// Aspect-matched preview image helpers for Lock Screen animated artwork.
enum CanvasPreviewImage {
    static func centerCropped(_ image: CGImage, aspectRatio: CGFloat) -> CGImage {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        guard w > 0, h > 0, aspectRatio > 0 else { return image }
        let current = w / h
        if abs(current - aspectRatio) <= 0.02 { return image }
        let cropRect: CGRect
        if current > aspectRatio {
            let newW = max(1, (h * aspectRatio).rounded())
            cropRect = CGRect(x: ((w - newW) / 2).rounded(), y: 0, width: newW, height: h)
        } else {
            let newH = max(1, (w / aspectRatio).rounded())
            cropRect = CGRect(x: 0, y: ((h - newH) / 2).rounded(), width: w, height: newH)
        }
        return image.cropping(to: cropRect) ?? image
    }

    static func centerCropped(from data: Data, aspectRatio: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return centerCropped(cgImage, aspectRatio: aspectRatio)
    }

    static func firstFrame(of localVideo: URL, aspectRatio: CGFloat) async -> CGImage? {
        let asset = AVURLAsset(url: localVideo)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        guard let (image, _) = try? await generator.image(at: .zero) else { return nil }
        return centerCropped(image, aspectRatio: aspectRatio)
    }
}

enum DiskCache {
    static func allowLockedPlayback(_ url: URL) {
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
    static func cachesSubfolder(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitChord/\(name)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if name == "audio" || name == "canvas" { allowLockedPlayback(dir) }
        return dir
    }

    static func hashName(_ raw: String) -> String {
        SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    static func trimFolder(_ folder: URL, limitBytes: Int64, keepingPrefix: String? = nil) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )) ?? []
        struct Item { var url: URL; var date: Date; var size: Int64 }
        var items: [Item] = urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { return nil }
            return Item(
                url: url,
                date: values?.contentModificationDate ?? .distantPast,
                size: Int64(values?.fileSize ?? 0)
            )
        }
        var total = items.reduce(Int64(0)) { $0 + $1.size }
        guard total > limitBytes else { return }
        items.sort { $0.date < $1.date }
        for item in items {
            if total <= limitBytes { break }
            if let keepingPrefix, item.url.deletingPathExtension().lastPathComponent == keepingPrefix {
                continue
            }
            try? FileManager.default.removeItem(at: item.url)
            total -= item.size
        }
    }

    static func clearFolder(_ folder: URL) {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}
