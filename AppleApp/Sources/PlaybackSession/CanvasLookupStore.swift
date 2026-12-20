import Foundation

/// The validated result of a canvas lookup, mirroring the JSON payload the
/// shared Kotlin CanvasBridge returns. The `candidate*` fields carry the
/// provider's own metadata for the clip so the Swift-side
/// [CanvasCandidateMatcher] can validate it before it is shown; they are
/// optional so payloads encoded before they existed still decode.
struct CanvasLookupPayload: Codable, Equatable {
    var url: String
    var source: String
    var fallbackUrl: String?
    var squareUrl: String?
    var backdropUrl: String?
    var candidateTitle: String?
    var candidateArtist: String?
    var candidateAlbum: String?
    var candidateDurationMs: Double?
    var candidateTrackId: String?
}

/// Caches canvas lookup results per track identity and coalesces identical
/// in-flight lookups.
///
/// Positive results live for [positiveTTL] (a resolved clip rarely stops
/// existing), negative results only for [negativeTTL] (a provider miss is
/// often temporary). The cache is an in-memory dictionary backed by a small
/// on-disk JSON index in the caches directory so a relaunch does not re-hit
/// every provider for the currently playing track.
@MainActor
final class CanvasLookupStore {
    static let shared = CanvasLookupStore()

    enum CachedResult {
        case hit(CanvasLookupPayload)
        /// A cached negative result: don't re-query yet.
        case miss
        case absent
    }

    private struct Entry: Codable {
        /// nil payload = cached negative result.
        var payload: CanvasLookupPayload?
        var expires: TimeInterval
    }

    private let positiveTTL: TimeInterval = 7 * 24 * 60 * 60
    private let negativeTTL: TimeInterval = 10 * 60
    private let capacity = 200

    private var memory: [String: Entry] = [:]
    private var inFlight: [String: Task<CanvasLookupPayload?, Never>] = [:]
    private var diskLoaded = false

    private var indexURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("canvas-lookup-index.json")
    }

    // MARK: - reading

    func result(for key: String) -> CachedResult {
        loadDiskIfNeeded()
        guard let entry = memory[key] else { return .absent }
        guard entry.expires > Date().timeIntervalSince1970 else {
            memory.removeValue(forKey: key)
            return .absent
        }
        if let payload = entry.payload { return .hit(payload) }
        return .miss
    }

    // MARK: - writing

    /// Records the outcome of a lookup. A nil payload caches a negative
    /// result with the shorter TTL.
    func store(_ payload: CanvasLookupPayload?, for key: String) {
        loadDiskIfNeeded()
        let ttl = payload == nil ? negativeTTL : positiveTTL
        memory[key] = Entry(payload: payload, expires: Date().timeIntervalSince1970 + ttl)
        evictIfNeeded()
        saveDisk()
    }

    /// Runs [work] once for concurrent callers asking about the same key;
    /// everyone awaits the same task.
    func coalesced(key: String, work: @escaping () async -> CanvasLookupPayload?) async -> CanvasLookupPayload? {
        if let existing = inFlight[key] {
            return await existing.value
        }
        let task = Task { @MainActor () async -> CanvasLookupPayload? in
            await work()
        }
        inFlight[key] = task
        defer { inFlight.removeValue(forKey: key) }
        return await task.value
    }

    // MARK: - disk index

    private func loadDiskIfNeeded() {
        guard !diskLoaded else { return }
        diskLoaded = true
        guard let data = try? Data(contentsOf: indexURL),
              var decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else { return }
        let now = Date().timeIntervalSince1970
        // Drop expired entries while loading so the file stays small.
        decoded = decoded.filter { $0.value.expires > now }
        // Memory wins over disk for keys both sides hold.
        for (key, entry) in decoded where memory[key] == nil {
            memory[key] = entry
        }
    }

    private func saveDisk() {
        guard let data = try? JSONEncoder().encode(memory) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private func evictIfNeeded() {
        guard memory.count > capacity else { return }
        // Evict the soonest-to-expire entries first.
        let sorted = memory.sorted { $0.value.expires < $1.value.expires }
        for (key, _) in sorted.prefix(memory.count - capacity) {
            memory.removeValue(forKey: key)
        }
    }
}
