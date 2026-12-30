import Foundation
import BitChordShared
import os
#if os(iOS)
import UIKit
#if DEBUG
import AVFoundation
#endif
#else
import AppKit
#endif

// Spotify Canvas lookups.
extension PlaybackController {
    /// Re-read the feature/network preferences and run the same lookup used
    /// when a track starts. Settings surfaces call this after changing a
    /// canvas preference.
    func refreshCanvasLookup() {
        guard let current else { return }
        fetchCanvas(for: current)
    }

    func fetchCanvas(for entry: QueueEntry) {
        let titleKey = entry.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let artistKey = entry.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let identity = "\(titleKey)|\(artistKey)"
        if canvasIdentity != identity {
            canvasURL = nil
            canvasFallbackURL = nil
            canvasSquareURL = nil
            canvasBackdropURL = nil
            canvasSource = nil
            canvasIdentity = identity
        }
        canvasLookupTask?.cancel()
        canvasLookupTask = nil
        canvasRetryTask?.cancel()
        canvasRetryTask = nil
        canvasLookupGeneration &+= 1
        let generation = canvasLookupGeneration
        guard NetworkQuality.shared.canvasAllowed,
              // A catalogue track can have a local downloaded file while
              // retaining its catalogue id. A true library file uses its
              // path as both id and source and has no catalogue lookup.
              !entry.isPodcast, !(entry.isLocal && entry.id == entry.source) else {
            canvasURL = nil
            canvasFallbackURL = nil
            canvasSquareURL = nil
            canvasBackdropURL = nil
            canvasSource = nil
            return
        }
        let query = Self.canvasQuery(for: entry)
        canvasLookupTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.runCanvasLookup(query: query, entryID: entry.id, identity: identity, generation: generation)
        }
        if entry.albumName == nil {
            // Album metadata often arrives a moment after the track starts;
            // retry once with it. The album is part of the cache key, so this
            // is a fresh lookup rather than the in-flight one above.
            canvasRetryTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(350))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.canvasLookupGeneration == generation,
                      let latest = self.current, latest.id == entry.id,
                      latest.albumName != nil else { return }
                self.canvasLookupGeneration &+= 1
                let retryGeneration = self.canvasLookupGeneration
                let retryQuery = Self.canvasQuery(for: latest)
                await self.runCanvasLookup(
                    query: retryQuery, entryID: latest.id, identity: identity,
                    generation: retryGeneration, afterAlbumMetadataArrived: true
                )
            }
        }
    }

    /// The playing track as the matcher sees it. Duration is only evidence
    /// when the source actually reported one.
    private static func canvasQuery(for entry: QueueEntry) -> CanvasTrackQuery {
        CanvasTrackQuery(
            title: entry.title,
            artist: entry.artist,
            album: entry.albumName,
            durationSeconds: entry.durationSeconds > 0 ? entry.durationSeconds : nil,
            trackId: nil
        )
    }

    /// Cache -> coalesced provider lookup -> candidate validation -> apply.
    /// Everything here runs on the main actor; the generation and identity
    /// guards keep a late result from a previous track from being applied.
    private func runCanvasLookup(
        query: CanvasTrackQuery,
        entryID: String,
        identity: String,
        generation: UInt64,
        afterAlbumMetadataArrived: Bool = false
    ) async {
        let key = CanvasCandidateMatcher.cacheKey(for: query)
        switch CanvasLookupStore.shared.result(for: key) {
        case .hit(let payload):
            applyCanvas(payload, query: query, entryID: entryID, identity: identity, generation: generation,
                        afterAlbumMetadataArrived: afterAlbumMetadataArrived)
            return
        case .miss:
            // Cached negative: provider misses are often temporary, but not
            // worth re-hitting every few seconds.
            PlaybackDebugLog.shared.record("cover: no animated artwork (looked up lately)", about: entryID)
            NSLog("[BitChord] no animated artwork for '%@' by '%@' (cached miss)", query.title, query.artist)
            return
        case .absent:
            break
        }
        let payload = await CanvasLookupStore.shared.coalesced(key: key) {
            await Self.lookupValidatedCanvas(query: query)
        }
        // The album arriving starts a second lookup. What this one found still
        // counts for the same song when that one has nothing better.
        let overtaken = canvasLookupGeneration != generation
        guard let active = current,
              active.id == entryID,
              canvasIdentity == identity,
              !overtaken || (canvasURL == nil && NetworkQuality.shared.canvasAllowed) else { return }
        if let payload {
            CanvasLookupStore.shared.store(payload, for: key)
            let generation = canvasLookupGeneration
            applyCanvas(payload, query: query, entryID: entryID, identity: identity, generation: generation,
                        afterAlbumMetadataArrived: afterAlbumMetadataArrived)
        } else {
            CanvasLookupStore.shared.store(nil, for: key)
            PlaybackDebugLog.shared.record("cover: no animated artwork found", about: entryID)
            NSLog("[BitChord] no animated artwork found for '%@' by '%@'%@",
                  query.title, query.artist,
                  afterAlbumMetadataArrived ? " after album metadata arrived" : "")
        }
    }

    /// Asks the shared bridge and validates the returned candidate against
    /// the playing track before it may be shown. Returns nil when the
    /// candidate is rejected or absent; the caller caches that as a negative.
    private static func lookupValidatedCanvas(query: CanvasTrackQuery) async -> CanvasLookupPayload? {
        let json = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            CanvasBridge.shared.lookup(
                title: query.title, artist: query.artist, album: query.album,
                callback: CanvasAdapter { continuation.resume(returning: $0) }
            )
        }
        guard let json, let data = json.data(using: .utf8),
              let payload = try? JSONDecoder().decode(CanvasLookupPayload.self, from: data),
              URL(string: payload.url) != nil else { return nil }
        let candidate = CanvasCandidateInfo(
            title: payload.candidateTitle,
            artist: payload.candidateArtist,
            album: payload.candidateAlbum,
            durationSeconds: payload.candidateDurationMs.map { $0 / 1000 },
            trackId: payload.candidateTrackId
        )
        let verdict = CanvasCandidateMatcher.evaluate(query: query, candidate: candidate)
        guard verdict.accepted else {
            NSLog("[BitChord] rejecting animated artwork candidate for '%@' by '%@': %@ (confidence %.2f)",
                  query.title, query.artist, verdict.reasons.joined(separator: ", "), verdict.confidence)
            return nil
        }
        return payload
    }

    private func applyCanvas(
        _ payload: CanvasLookupPayload,
        query: CanvasTrackQuery,
        entryID: String,
        identity: String,
        generation: UInt64,
        afterAlbumMetadataArrived: Bool
    ) {
        guard canvasLookupGeneration == generation,
              let active = current,
              active.id == entryID,
              canvasIdentity == identity,
              let url = URL(string: payload.url) else { return }
        canvasURL = url
        canvasFallbackURL = payload.fallbackUrl.flatMap(URL.init(string:))
        canvasSquareURL = payload.squareUrl.flatMap(URL.init(string:)) ?? url
        canvasBackdropURL = payload.backdropUrl.flatMap(URL.init(string:)) ?? url
        canvasSource = payload.source
        // Publish the resolved canvas to the lock screen so iOS 27 can
        // show animated artwork on the expanded Now Playing surface.
        nowPlaying.updateAuxiliaryMetadata(
            isExplicit: active.isExplicit,
            canvasURL: canvasURL,
            canvasFallbackURL: canvasFallbackURL,
            canvasSquareURL: canvasSquareURL,
            canvasBackdropURL: canvasBackdropURL
        )
        PlaybackDebugLog.shared.record("cover: animated artwork from \(payload.source)", about: entryID)
        NSLog("[BitChord] animated artwork source=%@ host=%@ for '%@'%@",
              payload.source, url.host ?? "unknown", query.title,
              afterAlbumMetadataArrived ? " after album metadata arrived" : "")
    }
}
