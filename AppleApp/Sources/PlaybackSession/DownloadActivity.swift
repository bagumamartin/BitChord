import Foundation
import Observation

/// Each row observes its own activity; byte updates do not republish the queue.
@MainActor @Observable
final class DownloadActivity {
    enum Phase { case queued, waitingForNetwork, waitingForWiFi, resolving, transferring, verifying, saved, failed, cancelled }
    var phase: Phase = .queued
    var received: Int64 = 0
    var total: Int64? = nil
    var detail: String? = nil
    private var lastPublishedAt: TimeInterval = 0

    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(total)))
    }
    var label: String {
        switch phase {
        case .queued: return String(localized: "Queued")
        case .waitingForNetwork: return String(localized: "Waiting for network")
        case .waitingForWiFi: return String(localized: "Waiting for Wi-Fi")
        case .resolving: return String(localized: "Finding audio")
        case .verifying: return String(localized: "Verifying recording")
        case .transferring:
            return fraction.map { String(localized: "Downloading \(Int($0 * 100))%") } ?? String(localized: "Downloading")
        case .saved: return String(localized: "Downloaded")
        case .failed: return String(localized: "Download failed")
        case .cancelled: return String(localized: "Download cancelled")
        }
    }
    func update(received: Int64, total: Int64?) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPublishedAt >= 0.2 || (total.map { received >= $0 } ?? false) || phase != .transferring else { return }
        lastPublishedAt = now
        self.received = max(0, received)
        self.total = total.flatMap { $0 > 0 ? $0 : nil }
        phase = .transferring
    }
}

typealias DownloadProgressHandler = @Sendable (Int64, Int64?) -> Void

protocol DownloadBackend: Sendable {
    func lookupLyrics(for entry: QueueEntry, videoId: String, completion: @escaping @Sendable (String?, String?) -> Void)
    func resolve(_ entry: QueueEntry, quality: String) async throws -> String
    func resolve(_ entry: QueueEntry, quality: String, youtubeFallback: Bool) async throws -> String
    func transfer(id: String, url: String, headers: [String: String], progress: @escaping DownloadProgressHandler) async throws -> String
    func restoreTransfer(id: String, progress: @escaping DownloadProgressHandler) async throws -> String?
    func hasCompletedTransfer(id: String) -> Bool
    func cancel(id: String)
    func pause(id: String)
    func finish(id: String)
    func verify(path: String, entry: QueueEntry, provider: String) async throws
    func artwork(for entry: QueueEntry) async -> Data?
}
extension DownloadBackend {
    func lookupLyrics(for entry: QueueEntry, videoId: String, completion: @escaping @Sendable (String?, String?) -> Void) { completion(nil, nil) }
    func resolve(_ entry: QueueEntry, quality: String, youtubeFallback: Bool) async throws -> String { try await resolve(entry, quality: quality) }
    func restoreTransfer(id: String, progress: @escaping DownloadProgressHandler) async throws -> String? { nil }
    func hasCompletedTransfer(id: String) -> Bool { false }
    func pause(id: String) { cancel(id: id) }
    func finish(id: String) {}
    func verify(path: String, entry: QueueEntry, provider: String) async throws {}
    func artwork(for entry: QueueEntry) async -> Data? { entry.artworkData }
}
