import CryptoKit
import Foundation
import BitChordShared

/// Lyrics timed on this device, kept between launches: a song is worth
/// listening through once. The key covers the source file's length, the chosen
/// provider, the exact lyric and what did the timing, so none of them can pick
/// up times made for another.
@MainActor
enum LyricsAlignmentCache {
    private static let capacity = 24
    private static let keptFiles = 1200
    private static var values: [String: [LyricLineDto]] = [:]
    private static var order: [String] = []
    /// Raised when the timing itself changes, so older results are made again.
    private static let version = 2

    static func key(trackId: String, provider: String?, durationSeconds: Double, lines: [LyricLineDto]) -> String {
        var hasher = SHA256()
        func add(_ text: String) { hasher.update(data: Data((text + "\u{1F}").utf8)) }
        add("\(version)|\(LyricModelFile.compiled != nil)|\(trackId)|\(provider ?? "")|\(Int(durationSeconds.rounded()))")
        for line in lines { describe(line, to: add) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func describe(_ line: LyricLineDto, to add: (String) -> Void) {
        add("\(line.timeMs)|\(line.sungUntilMs?.int64Value ?? -1)|\(line.text)")
        for word in line.words { add("\(word.startMs)|\(word.endMs)|\(word.text)") }
        if let background = line.background { describe(background, to: add) }
    }

    static func value(for key: String) -> [LyricLineDto]? {
        if let value = values[key] {
            order.removeAll { $0 == key }
            order.append(key)
            return value
        }
        guard let data = try? Data(contentsOf: file(key)),
              let saved = try? JSONDecoder().decode([Saved].self, from: data) else { return nil }
        let lines = saved.map(\.line)
        remember(lines, for: key)
        return lines
    }

    static func insert(_ lines: [LyricLineDto], for key: String) {
        remember(lines, for: key)
        write(lines.map(Saved.init), to: file(key))
    }

    // MARK: - By track

    /// A track's finished lyric, so that playing it again, or reaching it after
    /// it was prepared, asks nobody and waits for nothing.
    struct Finished {
        var label: String?
        var seconds: Double
        var coverage: LyricsAudioAligner.Coverage
        var lines: [LyricLineDto]
    }

    private struct SavedTrack: Codable {
        var label: String?, seconds: Double, timed: Int, total: Int, lines: [Saved]
    }

    private static var finished: [String: Finished] = [:]
    private static var finishedOrder: [String] = []

    /// `settings` is what chose the lyric: its sources, their order and the
    /// listener's own pick. A change to any of them looks again.
    private static func trackKey(_ id: String, settings: String) -> String {
        let name = "\(version)|\(LyricModelFile.compiled != nil)|\(id)|\(settings)"
        return "track-" + SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func finished(for id: String, settings: String) -> Finished? {
        let key = trackKey(id, settings: settings)
        if let known = finished[key] { return known }
        guard let data = try? Data(contentsOf: file(key)),
              let saved = try? JSONDecoder().decode(SavedTrack.self, from: data) else { return nil }
        let found = Finished(
            label: saved.label, seconds: saved.seconds,
            coverage: .init(timed: saved.timed, total: saved.total), lines: saved.lines.map(\.line)
        )
        keep(found, for: key)
        return found
    }

    static func finish(_ lyric: Finished, for id: String, settings: String) {
        let key = trackKey(id, settings: settings)
        keep(lyric, for: key)
        write(SavedTrack(
            label: lyric.label, seconds: lyric.seconds, timed: lyric.coverage.timed,
            total: lyric.coverage.total, lines: lyric.lines.map(Saved.init)
        ), to: file(key))
    }

    static func forget(_ id: String, settings: String) {
        let key = trackKey(id, settings: settings)
        finished[key] = nil
        finishedOrder.removeAll { $0 == key }
        try? FileManager.default.removeItem(at: file(key))
    }

    private static func keep(_ lyric: Finished, for key: String) {
        finished[key] = lyric
        finishedOrder.removeAll { $0 == key }
        finishedOrder.append(key)
        while finishedOrder.count > capacity { finished[finishedOrder.removeFirst()] = nil }
    }

    private static func write(_ value: some Encodable, to url: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            prune()
        }
    }

    private static func remember(_ lines: [LyricLineDto], for key: String) {
        values[key] = lines
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > capacity {
            values.removeValue(forKey: order.removeFirst())
        }
    }

    // MARK: - On disk

    nonisolated private static var folder: URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("BitChord/LyricTimes", isDirectory: true)
    }

    private static func file(_ key: String) -> URL { folder.appendingPathComponent(key + ".json") }

    nonisolated private static func prune() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey]
        ), files.count > keptFiles else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        for (old, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(files.count - keptFiles) {
            try? FileManager.default.removeItem(at: old)
        }
    }

    private final class Saved: Codable {
        let t: Int64, x: String, w: [[Int64]], s: [String], u: Int64?, b: Saved?, e: Bool

        init(_ line: LyricLineDto) {
            t = line.timeMs
            x = line.text
            w = line.words.map { [$0.startMs, $0.endMs] }
            s = line.words.map(\.text)
            u = line.sungUntilMs?.int64Value
            b = line.background.map(Saved.init)
            e = line.alignment == .end
        }

        var line: LyricLineDto {
            LyricLineDto(
                timeMs: t, text: x,
                words: zip(w, s).compactMap { time, text in
                    time.count == 2 ? LyricWordDto(startMs: time[0], endMs: time[1], text: text) : nil
                },
                sungUntilMs: u.map { KotlinLong(value: $0) }, background: b?.line, alignment: e ? .end : .start
            )
        }
    }
}
