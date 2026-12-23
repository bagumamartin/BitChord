import AVFoundation
import Foundation

/// The Recap story's own music: a piece of a song for each page, from the part
/// people replay most, fading from one to the next.
///
/// It plays beside the app's player, never through it, so the listener's queue,
/// their place in it and their history stay as they were.
@MainActor @Observable
final class RecapMusic {
    /// The song being heard, by video id.
    private(set) var playing: String?
    var muted = false {
        didSet { player?.setVolume(muted ? 0 : level, fadeDuration: 0.25) }
    }

    /// Called as the first note plays, for the listener's own music to stop.
    @ObservationIgnored var onStart: (() -> Void)?

    private struct Excerpt: Sendable {
        let file: URL
        /// Evens out quiet and loud masters, as the player's own does.
        let level: Float
    }

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var level: Float = 1
    @ObservationIgnored private var wanted: String?
    @ObservationIgnored private var held = false
    @ObservationIgnored private var excerpts: [String: Task<Excerpt?, Never>] = [:]
    @ObservationIgnored private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recap-music-\(UUID().uuidString)", isDirectory: true)

    /// Fetches a page's music ahead of it.
    func prepare(_ videoId: String) {
        guard excerpts[videoId] == nil else { return }
        let folder = folder
        excerpts[videoId] = Task(priority: .userInitiated) { await Self.fetch(videoId, into: folder) }
    }

    /// Fades to a song once its music is here; what plays goes on until then.
    func play(_ videoId: String) {
        wanted = videoId
        guard playing != videoId else { return }
        prepare(videoId)
        Task {
            guard let excerpt = await excerpts[videoId]?.value, wanted == videoId, playing != videoId,
                  (try? await AudioSessionManager.activate()) != nil, wanted == videoId,
                  let next = try? AVAudioPlayer(contentsOf: excerpt.file) else { return }
            onStart?()
            fadeOut(over: 0.7)
            level = excerpt.level
            next.numberOfLoops = -1
            next.volume = 0
            next.prepareToPlay()
            player = next
            playing = videoId
            guard !held else { return }
            next.play()
            next.setVolume(muted ? 0 : level, fadeDuration: 0.9)
        }
    }

    /// The app went to the background, or came back.
    func hold(_ hold: Bool) {
        guard hold != held else { return }
        held = hold
        if hold { player?.pause() } else {
            player?.play()
            player?.setVolume(muted ? 0 : level, fadeDuration: 0.4)
        }
    }

    func stop() {
        wanted = nil
        playing = nil
        excerpts.values.forEach { $0.cancel() }
        excerpts = [:]
        fadeOut(over: 0.6)
        let folder = folder
        Task.detached { try? await Task.sleep(for: .seconds(1)); try? FileManager.default.removeItem(at: folder) }
    }

    private func fadeOut(over seconds: Double) {
        guard let old = player else { return }
        player = nil
        old.setVolume(0, fadeDuration: seconds)
        Task { try? await Task.sleep(for: .seconds(seconds + 0.1)); old.stop() }
    }

    // MARK: - Fetching

    private nonisolated static func fetch(_ videoId: String, into folder: URL) async -> Excerpt? {
        do {
            let stream = try await InnertubeStreamResolver.shared.resolve(videoId: videoId, codecPreference: "AAC")
            guard stream.mimeType.contains("mp4"), let url = URL(string: stream.url) else { return nil }
            let index = try await VideoIndexCache.shared.index(source: url, headers: stream.headers)
            let duration = index.segments.reduce(0) { $0 + $1.seconds }
            // A third in is usually past the introduction.
            let start = await BestPart.start(of: videoId, duration: duration, within: 3) ?? duration * 0.33
            let pieces = RecapExcerpt.pieces(of: index, from: start)
            guard let first = pieces.first, let last = pieces.last else { return nil }
            let source = index.location.flatMap(URL.init(string:)) ?? url
            async let head = bytes(source, 0, index.initEnd, stream.headers)
            async let body = bytes(source, first.offset, last.offset + last.size, stream.headers)
            let song = try await RecapExcerpt.file(head: head, fragments: body)
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("\(videoId).m4a")
            try song.write(to: file)
            let loud = max(0, stream.loudnessDb ?? 0)
            return Excerpt(file: file, level: Float(pow(10, -loud / 20)))
        } catch {
            if !Task.isCancelled { PlaybackDebugLog.shared.record("recap music: none for \(videoId), \(error)") }
            return nil
        }
    }

    private nonisolated static func bytes(_ url: URL, _ from: Int64, _ to: Int64, _ headers: [String: String]) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 15)
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.setValue("bytes=\(from)-\(to - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await GuardedHTTP.shared.response(to: request)
        guard (response as? HTTPURLResponse)?.statusCode == 206, data.count == Int(to - from) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
