import Foundation
import BitChordShared

/// Where a song's moments fall in its music video, for the video toggle.
///
/// A music video is rarely the song's cut: "Money" opens 3.7 s earlier and
/// stops for an 11.6 s interlude at 1:23. One clock offset would put the
/// picture eleven seconds off for the second half. The engine's
/// `map_picture` finds every stretch of the song in it; this fetches the
/// video's audio, runs it once per pair and keeps the answer, so the picture
/// can follow the song's own audio through an intro and past an interlude.
actor VideoVersionAlignment {
    static let shared = VideoVersionAlignment()

    struct Map: Codable, Sendable, Equatable {
        struct Segment: Codable, Sendable, Equatable {
            let songStart: Double
            let songEnd: Double
            let offset: Double
        }
        /// In song order. A hole between two is a passage the video lacks.
        let segments: [Segment]
        let confident: Bool
        /// Of the song, how much is heard in the video.
        let covered: Double
        /// Which rule judged the match: one judged by an older rule is
        /// measured again, whatever it said.
        let rule: Int
        static let currentRule = 3
        var isCurrent: Bool { rule >= Self.currentRule }

        init(segments: [Segment], confident: Bool, covered: Double = 1) {
            rule = Self.currentRule
            self.segments = segments
            self.confident = confident
            self.covered = covered
        }

        /// Whether the video carries this moment of the song. Where it does
        /// not, it shows another scene, another song or its credits.
        func carries(_ song: Double) -> Bool {
            segments.contains { song >= $0.songStart && song < $0.songEnd }
                || (segments.last.map { song >= $0.songEnd && song < $0.songEnd + 0.5 } ?? true)
        }

        /// Video time for a song time. In a hole the picture waits where the
        /// next segment will need it; after the last, its offset holds.
        func videoTime(at song: Double) -> Double {
            let segment = segments.first { song < $0.songEnd } ?? segments.last
            return song + (segment?.offset ?? 0)
        }

        var summary: String {
            segments.map { String(format: "%.0f–%.0fs %+.2fs", $0.songStart, $0.songEnd, $0.offset) }
                .joined(separator: ", ")
        }
    }

    private var maps: [String: Map] = [:]
    private var mapOrder: [String] = []

    /// The map already measured for this pair (memory or disk), without
    /// measuring. Nil when no earlier play saved one: the picture plays with
    /// offset 0 until the measured map lands.
    func cachedMap(songId: String, videoId: String) -> Map? {
        let key = "\(songId)_\(videoId)"
        if let known = maps[key] { return known }
        let file = directory.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(Map.self, from: data),
              saved.isCurrent else { return nil }
        remember(saved, key: key)
        return saved
    }
    private struct Flight {
        let id: UUID
        let task: Task<Map?, Never>
        var waiters: Set<UUID>
    }
    private var inFlight: [String: Flight] = [:]

    private let directory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("BitChord/VersionAlignment", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// The map for this pair, measuring it if no earlier play did. Nil when the
    /// song never finished downloading or the video's audio could not be had.
    ///
    /// `paired`: YouTube Music itself ties this video to the song.
    /// `urgent`: the song is playing and its picture waits for this, so it does
    /// not queue behind the analyses of the songs to come.
    func map(songId: String, videoId: String, paired: Bool, urgent: Bool = false, videoAudioUrl: String? = nil) async -> Map? {
        guard !Task.isCancelled else { return nil }
        let key = "\(songId)_\(videoId)"
        if let known = maps[key] { return known }
        let file = directory.appendingPathComponent("\(key).json")
        if let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode(Map.self, from: data),
           saved.isCurrent {
            remember(saved, key: key)
            return saved
        }
        if var running = inFlight[key] {
            if urgent { hurry(running) }
            let waiter = UUID()
            running.waiters.insert(waiter); inFlight[key] = running
            return await wait(for: running, key: key, waiter: waiter)
        }
        let turn = UUID()
        let task = Task<Map?, Never> { [directory] in
            // Both recordings are fetched here, side by side and at full
            // speed: waiting for playback to finish downloading the song kept
            // the picture off screen for most of the track.
            // Different candidate pairs may share a song. Private work files
            // prevent one pair's download/cleanup from corrupting another's.
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("BitChordVideoAlignment-\(UUID().uuidString)")
            do { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true) }
            catch { return nil }
            let songAudio = work.appendingPathComponent("song.audio")
            let videoAudio = work.appendingPathComponent("video.audio")
            defer { try? FileManager.default.removeItem(at: work); MemoryRelief.soon() }
            let fetchStarted = Date()
            do {
                async let song: Void = Self.download(videoId: songId, to: songAudio, preResolvedUrl: nil)
                async let video: Void = Self.download(videoId: videoId, to: videoAudio, preResolvedUrl: videoAudioUrl)
                _ = try await (song, video)
            } catch {
                PlaybackDebugLog.shared.record("video align: the audio for \(videoId) failed: \(error)", about: songId)
                return nil
            }
            let songPath = songAudio.path
            guard !Task.isCancelled else { return nil }
            PlaybackDebugLog.shared.record(String(
                format: "video align: both recordings fetched in %.1fs", Date().timeIntervalSince(fetchStarted)
            ), about: songId)
            let started = Date()
            let analysisWork = Task.detached(priority: urgent ? .userInitiated : .utility) {
                await VideoAlignmentWorker.shared.align(song: songPath, video: videoAudio.path, turn: turn, urgent: urgent)
            }
            let outcome = await withTaskCancellationHandler {
                await analysisWork.value
            } onCancel: {
                analysisWork.cancel()
            }
            guard !Task.isCancelled else { return nil }
            guard case .measured(let found) = outcome else {
                PlaybackDebugLog.shared.record("video align: \(videoId) could not be decoded", about: songId)
                return nil
            }
            // Heard nowhere in it: as firm an answer as a map.
            let rec = found ?? PictureMapRec(stretches: [], exact: 0, covered: 0, correlation: 0,
                                              confident: false, confidentIfPaired: false)
            let accepted = rec.confident || (paired && rec.confidentIfPaired)
            let map = Map(
                segments: rec.stretches.map { .init(songStart: $0.songStart, songEnd: $0.songEnd, offset: $0.offset) },
                confident: accepted, covered: rec.covered
            )
            PlaybackDebugLog.shared.record(String(
                format: "video align: %@ %@ in %.1fs (same recording %.2f, song covered %.2f, correlation %.2f): %@",
                videoId, accepted ? "aligned" : "NOT this recording", Date().timeIntervalSince(started),
                rec.exact, rec.covered, rec.correlation, map.summary
            ), about: songId)
            if let data = try? JSONEncoder().encode(map) { try? data.write(to: file, options: .atomic) }
            return map
        }
        let waiter = UUID()
        let flight = Flight(id: turn, task: task, waiters: [waiter])
        inFlight[key] = flight
        if urgent { hurry(flight) }
        return await wait(for: flight, key: key, waiter: waiter)
    }

    /// The song is about to play, or has just been turned to.
    func hurry(songId: String) {
        for (key, flight) in inFlight where key.hasPrefix("\(songId)_") { hurry(flight) }
    }

    private func hurry(_ flight: Flight) {
        Task(priority: .userInitiated) { await AnalysisTurns.shared.hurry(flight.id) }
    }

    private func wait(for flight: Flight, key: String, waiter: UUID) async -> Map? {
        await withTaskCancellationHandler {
            let map = await flight.task.value
            release(key: key, id: flight.id, waiter: waiter, cancelled: false)
            guard !Task.isCancelled else { return nil }
            if let map { remember(map, key: key) }
            return map
        } onCancel: {
            Task { await self.release(key: key, id: flight.id, waiter: waiter, cancelled: true) }
        }
    }

    private func release(key: String, id: UUID, waiter: UUID, cancelled: Bool) {
        guard var flight = inFlight[key], flight.id == id else { return }
        flight.waiters.remove(waiter)
        if flight.waiters.isEmpty {
            if cancelled { flight.task.cancel() }
            inFlight[key] = nil
        } else { inFlight[key] = flight }
    }

    private func remember(_ map: Map, key: String) {
        mapOrder.removeAll { $0 == key }
        mapOrder.append(key); maps[key] = map
        while mapOrder.count > 32 { maps[mapOrder.removeFirst()] = nil }
    }

    /// googlevideo slows one open-ended request down to playback speed, so a
    /// whole song took minutes; bounded 1 MiB ranges arrive at line rate (the
    /// engine's `fetch_loop` does the same).
    private static func download(videoId: String, to destination: URL, preResolvedUrl: String?) async throws {
        if FileManager.default.fileExists(atPath: destination.path) { return }
        // Reuse only a verified completed recording with this exact YouTube
        // identity, never an unfinished or substituted playback rendition.
        if let cached = await StreamFileCache.shared.completedDownloadPath(videoId: videoId, requireLossless: false, minimumKbps: 0) {
            do { try FileManager.default.copyItem(atPath: cached, toPath: destination.path); return }
            catch { /* Cache eviction can race the copy; fetch normally. */ }
        }
        // Fast path: reuse the <=64 kbps audio URL already captured from the
        // player response that resolved this song or video side (0 ms RTT).
        let cachedUrlString = preResolvedUrl ?? PlayerBridge.shared.cachedAlignmentAudioUrl(videoId: videoId)
        if let cachedUrlString, let fastUrl = URL(string: cachedUrlString) {
            let started = Date()
            do {
                try await VideoAudioDownloader.download(source: fastUrl, headers: [:], to: destination)
                let bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber
                VideoThroughput.shared.record(bytes: bytes?.intValue ?? 0, seconds: Date().timeIntervalSince(started))
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try? FileManager.default.removeItem(at: destination)
            }
        }
        // Fallback: resolve a <=64 kbps audio stream (~4x smaller/faster
        // download with zero effect on video picture quality) and fall back to
        // an uncapped audio stream if the video has no low-bitrate rendition.
        let codecPref = PlatformSettings.shared.getString(key: "ytm_codec_preference", default: "AUTO")
        let stream = try await {
            do {
                return try await InnertubeStreamResolver.shared.resolve(
                    videoId: videoId,
                    maxKbps: 64,
                    // The small AAC is HE-AAC, which decodes about 40 ms late.
                    codecPreference: "OPUS"
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return try await InnertubeStreamResolver.shared.resolve(
                    videoId: videoId,
                    maxKbps: Int(Int32.max),
                    codecPreference: codecPref
                )
            }
        }()
        guard let url = URL(string: stream.url) else { throw URLError(.badURL) }
        let started = Date()
        try await VideoAudioDownloader.download(source: url, headers: stream.headers, to: destination)
        let bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber
        VideoThroughput.shared.record(bytes: bytes?.intValue ?? 0, seconds: Date().timeIntervalSince(started))
    }
}

/// Native alignment is synchronous and cannot be interrupted mid-call. Keep
/// one such call running at a time; cancelled queued jobs never start one.
private actor VideoAlignmentWorker {
    static let shared = VideoAlignmentWorker()
    enum Outcome: Sendable {
        case unreadable
        case measured(PictureMapRec?)
    }
    func align(song: String, video: String, turn: UUID, urgent: Bool) async -> Outcome {
        guard !Task.isCancelled else { return .unreadable }
        // Urgent alignment (~0.4 s, ~15 MB pure Rust onset math, no ML models)
        // runs immediately so the listener never waits 15-20 s behind an
        // in-flight Automix plan before the music video appears.
        if urgent {
            do { return .measured(try mapPicture(songPath: song, videoPath: video)) } catch { return .unreadable }
        }
        return await AnalysisTurns.take(id: turn) {
            guard !Task.isCancelled else { return .unreadable }
            do { return .measured(try mapPicture(songPath: song, videoPath: video)) } catch { return .unreadable }
        }
    }
}
