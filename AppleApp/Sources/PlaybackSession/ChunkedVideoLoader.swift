import AVFoundation
import Foundation
import UniformTypeIdentifiers
import BitChordShared

/// Feeds the picture player a googlevideo rendition in bounded byte ranges.
///
/// AVFoundation asks the CDN for open-ended ranges (`bytes=N-`), which
/// googlevideo slows to playback speed: a 1080p picture took about 20 s to
/// become ready, and once playing it ran short of frames and held one still
/// while its clock went on. Bounded 1 MiB ranges arrive at line rate (the
/// engine's `fetch_loop` and the aligner fetch the same way). The asset is
/// opened under a private scheme so every request comes here instead.
///
/// For a side with several renditions the loader also serves a master
/// playlist whose variants are per-rendition media playlists, each built
/// lazily from `VideoIndexCache` when AVFoundation asks for it. The first
/// frame is therefore small and quick, and the player climbs by itself.
final class ChunkedVideoLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "bitchord-chunked"
    /// The playlists `VideoSegmentIndex` builds, served from here.
    static let hlsScheme = "bitchord-hls"
    static let playlistURL = URL(string: "\(hlsScheme)://picture/playlist.m3u8")!
    static let masterPlaylistURL = URL(string: "\(hlsScheme)://picture/master.m3u8")!
    static func variantURL(height: Int) -> URL {
        URL(string: "\(hlsScheme)://picture/variant-\(height).m3u8")!
    }
    private static let chunkBytes: Int64 = 1 << 20
    private static let parallel: Int64 = 4

    let queue = DispatchQueue(label: "app.bitchord.video-loader")
    private let source: URL
    private let headers: [String: String]
    private let renditions: [VideoRendition]
    private let maxHeight: Int?
    /// The listener's held quality: when set, that variant is listed first in
    /// the master playlist; nil is Automatic (closest to 480p first).
    private let heldHeight: Int?
    private let lock = NSLock()
    private var totalLength: Int64?
    private var moved: URL?
    /// Touched only on `queue`, where AVFoundation calls the delegate.
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(source: URL, headers: [String: String], renditions: [VideoRendition] = [], maxHeight: Int? = nil, heldHeight: Int? = nil) {
        self.source = source
        self.headers = headers
        self.renditions = renditions
        self.maxHeight = maxHeight
        self.heldHeight = heldHeight
    }

    deinit {
        tasks.values.forEach { $0.cancel() }
    }

    /// The source's URL under the private scheme, for `AVURLAsset`.
    var assetURL: URL? {
        var components = URLComponents(url: source, resolvingAgainstBaseURL: false)
        components?.scheme = Self.scheme
        return components?.url
    }

    /// The variants the master playlist offers, in play order: within the cap
    /// (the smallest rendition when none fits). A held height lists that
    /// variant first with the lower ones after as fallback; Automatic lists
    /// the one closest to 480p first so the first frame is small, then climbs.
    static func variants(renditions: [VideoRendition], maxHeight: Int?, heldHeight: Int? = nil) -> [VideoRendition] {
        ResolvedVideoSide.orderedVariants(renditions, maxHeight: maxHeight, heldHeight: heldHeight)
    }

    func variants() -> [VideoRendition] {
        Self.variants(renditions: renditions, maxHeight: maxHeight, heldHeight: heldHeight)
    }

    /// The master playlist over `renditions`: one variant per rendition, with
    /// the bandwidth, resolution and codecs AVFoundation needs to choose.
    static func masterPlaylist(renditions: [VideoRendition], maxHeight: Int?, heldHeight: Int? = nil) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7"]
        for variant in variants(renditions: renditions, maxHeight: maxHeight, heldHeight: heldHeight) {
            var attributes = ["BANDWIDTH=\(max(1, variant.bitrate ?? 0))"]
            attributes.append("RESOLUTION=\(variant.width)x\(variant.height)")
            if let codecs = variant.codecs, !codecs.isEmpty {
                attributes.append("CODECS=\"\(codecs)\"")
            }
            lines.append("#EXT-X-STREAM-INF:" + attributes.joined(separator: ","))
            // Relative: resolved against the master playlist's own URL, so the
            // request comes back to this loader.
            lines.append("variant-\(variant.height).m3u8")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let id = ObjectIdentifier(loadingRequest)
        let request = UncheckedRequest(value: loadingRequest)
        tasks[id] = Task { [weak self] in
            await self?.serve(request.value)
            self?.queue.async { self?.tasks[id] = nil }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        tasks.removeValue(forKey: ObjectIdentifier(loadingRequest))?.cancel()
    }

    private func serve(_ request: AVAssetResourceLoadingRequest) async {
        if request.request.url?.scheme == Self.hlsScheme {
            let path = request.request.url?.path ?? ""
            if path == "/master.m3u8" {
                await serveMaster(request)
                return
            }
            if path.hasPrefix("/variant-") {
                await serveVariant(request, path: path)
                return
            }
            await servePlaylist(request)
            return
        }
        do {
            let total = try await length()
            if let info = request.contentInformationRequest {
                info.contentType = UTType.mpeg4Movie.identifier
                info.contentLength = total
                info.isByteRangeAccessSupported = true
            }
            if let data = request.dataRequest {
                let started = Date()
                let first = data.currentOffset
                var offset = first
                let end = data.requestsAllDataToEndOfResource
                    ? total
                    : min(total, data.requestedOffset + Int64(data.requestedLength))
                // Logged on the way out, cancelled or not: how fast the picture fills is
                // the one number that says why it took long to show.
                defer {
                    if offset - first >= Self.chunkBytes {
                        PlaybackDebugLog.shared.record(String(
                            format: "video load: %.1f MB from %.1f MB in %.1fs (of %.1f MB)",
                            Double(offset - first) / 1_048_576, Double(first) / 1_048_576,
                            Date().timeIntervalSince(started), Double(total) / 1_048_576
                        ))
                    }
                }
                // A few ranges in flight at once, answered in order: one range
                // at a time leaves most of the line idle between round trips.
                try await VideoRangeDelivery.stream(from: offset, to: end,
                    chunkBytes: Self.chunkBytes, parallel: Int(Self.parallel),
                    fetch: { try await self.fetch(from: $0, through: $1) },
                    receive: { bytes in
                        data.respond(with: bytes)
                        offset += Int64(bytes.count)
                    })
            }
            if !Task.isCancelled { request.finishLoading() }
        } catch is CancellationError {
            // AVFoundation cancelled it; nothing to answer.
        } catch {
            if !Task.isCancelled { request.finishLoading(with: error) }
        }
    }

    /// The master playlist: metadata only, so it answers immediately; the
    /// variant media playlists build their segment indexes lazily.
    private func serveMaster(_ request: AVAssetResourceLoadingRequest) async {
        let ordered = variants()
        let playlist = Data(Self.masterPlaylist(renditions: renditions, maxHeight: maxHeight, heldHeight: heldHeight).utf8)
        respond(playlist, to: request)
        PlaybackDebugLog.shared.record("video load: master playlist with \(ordered.count) variants, first \(ordered.first.map { "\($0.height)p" } ?? "none")")
    }

    /// One rendition's media playlist, its segment index fetched on first ask.
    private func serveVariant(_ request: AVAssetResourceLoadingRequest, path: String) async {
        let height = Int(path.dropFirst("/variant-".count).dropLast(".m3u8".count))
        guard let height, let rendition = renditions.first(where: { $0.height == height }),
              let url = URL(string: rendition.url) else {
            if !Task.isCancelled { request.finishLoading(with: URLError(.badURL)) }
            return
        }
        await serveIndex(request, source: url, label: "\(height)p")
    }

    /// The head of the file, read until its segment index is complete, as
    /// an HLS playlist whose segments AVFoundation fetches itself: each is a
    /// bounded range, which googlevideo serves at line rate.
    private func servePlaylist(_ request: AVAssetResourceLoadingRequest) async {
        await serveIndex(request, source: source, label: "playlist")
    }

    private func serveIndex(_ request: AVAssetResourceLoadingRequest, source: URL, label: String) async {
        let started = Date()
        do {
            let index = try await VideoIndexCache.shared.index(source: source, headers: headers)
            try Task.checkCancellation()
            let playlist = Data(index.playlist(url: index.location ?? source.absoluteString).utf8)
            respond(playlist, to: request)
            PlaybackDebugLog.shared.record(String(
                format: "video load: %@ of %d segments (init %d KB) in %.1fs",
                label, index.segments.count, Int(index.initEnd / 1024), Date().timeIntervalSince(started)
            ))
        } catch {
            PlaybackDebugLog.shared.record("video load: no \(label): reason \((error as? URLError)?.errorCode ?? 0)")
            if !Task.isCancelled { request.finishLoading(with: error) }
        }
    }

    private func respond(_ playlist: Data, to request: AVAssetResourceLoadingRequest) {
        if let info = request.contentInformationRequest {
            info.contentType = "public.m3u-playlist"
            info.contentLength = Int64(playlist.count)
            info.isByteRangeAccessSupported = false
        }
        request.dataRequest?.respond(with: playlist)
        request.finishLoading()
    }

    /// The rendition's size, from the first range's `Content-Range` total.
    private func length() async throws -> Int64 {
        if let known = lock.withLock({ totalLength }) { return known }
        let (_, response) = try await get(range: "bytes=0-0")
        guard let range = response.value(forHTTPHeaderField: "Content-Range"),
              let total = range.split(separator: "/").last.flatMap({ Int64($0) }) else {
            throw URLError(.badServerResponse)
        }
        lock.withLock { totalLength = total }
        return total
    }

    private func fetch(from start: Int64, through end: Int64) async throws -> Data {
        try await get(range: "bytes=\(start)-\(end)").0
    }

    private func get(range: String) async throws -> (Data, HTTPURLResponse) {
        let address = lock.withLock { moved } ?? source
        var request = URLRequest(url: address)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(range, forHTTPHeaderField: "Range")
        // Route through ProxyTransport so a configured proxy is honoured on
        // the video chunk path; a broken route fails here rather than
        // connecting direct.
        // YouTube's servers pass a video on to one another with a redirect;
        // later ranges go straight to where the last one led.
        let (data, http) = try await GuardedHTTP.shared.response(to: request)
        guard http.statusCode == 206 || http.statusCode == 200 else {
            lock.withLock { moved = nil }
            throw URLError(.badServerResponse)
        }
        if let url = http.url, url != address { lock.withLock { moved = url } }
        return (data, http)
    }
}

/// AVFoundation's loading requests are not marked Sendable; each is answered
/// by exactly one task.
private struct UncheckedRequest: @unchecked Sendable {
    let value: AVAssetResourceLoadingRequest
}
