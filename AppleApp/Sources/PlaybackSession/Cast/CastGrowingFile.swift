import Foundation

/// A file on disk that may still be downloading. A streamed song is played
/// from its first range, with the downloader leaving notes beside it: `.grow`
/// while it writes, `.len` with the size it will reach, then `.complete`, or
/// `.failed` as well when it gave up.
struct CastGrowingFile: Sendable {
    let path: String

    /// How long a download may bring nothing before it counts as lost.
    static let patience: TimeInterval = 30

    private func has(_ note: String) -> Bool { FileManager.default.fileExists(atPath: path + note) }
    private var failed: Bool { has(".failed") }
    private var settled: Bool { has(".complete") || !has(".grow") }

    private var bytes: Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// The size the whole file has, or will have.
    func size() async throws -> Int64 {
        if !settled, let text = try? String(contentsOfFile: path + ".len", encoding: .utf8),
           let declared = Int64(text.trimmingCharacters(in: .whitespacesAndNewlines)), declared > 0 { return declared }
        try await wait(for: .max)
        return bytes
    }

    /// Return once the file holds more than `offset` bytes, or is whole.
    func wait(for offset: Int64) async throws {
        var last = bytes, since = Date()
        while last <= offset {
            if failed { throw CocoaError(.fileReadCorruptFile) }
            if settled { return }
            try await Task.sleep(for: .milliseconds(100))
            let now = bytes
            if now > last { (last, since) = (now, Date()) }
            else if Date().timeIntervalSince(since) > Self.patience { throw URLError(.timedOut) }
        }
    }
}
