import Foundation

/// Bounded head reads for preliminary music analysis.
///
/// ## Cache reuse (already in place)
///
/// The analyzer already reads from the local cached file rather than
/// re-downloading: `MusicUnderstandingAnalyzer.analyzeAndSeed(filePath:)` and
/// the native `planAutomix(outgoingPath:incomingPath:)` both take the local
/// file path the engine opened (`loadedSourcePath`) or the resolved cache path
/// from `StreamFileCache.path(for:)`. The native decoder
/// (`SymphoniaDecoder::open_available`) reads whatever bytes are on disk
/// without waiting for a download to finish. No zero-copy hard-link path is
/// needed — the direct path *is* the zero-copy path.
///
/// ## Bounded head reads (this type)
///
/// Preliminary analysis (a quick BPM/key probe before the full file arrives)
/// reads only the head of a growing file, bounded to avoid pulling a whole
/// track into memory for a hint:
/// - up to 4 MiB when the file size is unknown (still growing, no manifest)
/// - up to 16 MiB when the size is known (manifest present, file complete)
///
/// Full-track loudness and outro analysis still require complete files; the
/// existing `.grow`/`.complete` guards in `PlaybackController+LoadResults`
/// (`fileSettled`) and `AutomixOverlayCache.fingerprint(forFilePath:)` are
/// unchanged.
///
/// Duplicate in-flight reads for the same item are coalesced by
/// `MusicAnalysisQueue.perform(key:)` — callers pass a stable key (the file
/// path plus fingerprint) and overlapping requests share one flight.
enum AnalysisHeadReader {
    /// Maximum bytes read when the file size is unknown (still growing).
    static let unknownSizeLimit: Int = 4 * 1024 * 1024
    /// Maximum bytes read when the file size is known (complete file).
    static let knownSizeLimit: Int = 16 * 1024 * 1024

    /// Returns the bounded head-read limit for a file at `path`.
    ///
    /// A complete file (`.complete` marker present, or no `.grow` marker) with
    /// a readable size gets the larger known-size limit; a growing file gets
    /// the smaller unknown-size limit.
    static func headReadLimit(forPath path: String) -> Int {
        let fm = FileManager.default
        let isGrowing = fm.fileExists(atPath: path + ".grow")
            && !fm.fileExists(atPath: path + ".complete")
        if isGrowing { return unknownSizeLimit }
        // Size known: either complete or a local file with no grow marker.
        return knownSizeLimit
    }

    /// Reads up to `limit` bytes from the head of the file at `path`.
    /// Returns nil when the file cannot be opened or is empty.
    static func readHead(path: String, limit: Int? = nil) -> Data? {
        let byteLimit = limit ?? headReadLimit(forPath: path)
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        do {
            let data = try handle.read(upToCount: byteLimit) ?? Data()
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }
}
