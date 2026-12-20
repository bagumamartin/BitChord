import Foundation
import AVFoundation

// MARK: - DASH HLS Playlist Server
//
// Serves generated HLS playlists to AVPlayer via AVAssetResourceLoaderDelegate
// with a custom URL scheme (`dash-hls://`).
//
// WHY a custom scheme + resource loader delegate instead of temp files:
//
// 1. AVPlayer on both iOS 18 and macOS 15 fully supports AVAssetResourceLoaderDelegate
//    for HLS playlists. The delegate intercepts playlist requests and can respond
//    with in-memory data — no disk I/O, no cleanup needed.
// 2. Temp files would require managing their lifecycle (creation, deletion on
//    track change, cleanup on app background/terminate). A stale temp file
//    serving a previous track's playlist is a real bug class we avoid entirely.
// 3. The custom scheme cleanly separates "playlist requests" (intercepted,
//    served from memory) from "segment requests" (pass through to the original
//    https:// URLs untouched). Segments are never proxied — they go straight
//    to the CDN with whatever headers the source requires.
// 4. The resource loader delegate runs on a background queue, so playlist
//    serving never blocks the main thread.
//
// The master playlist references media playlists as `dash-hls://media/<id>.m3u8`.
// The media playlists reference segments as absolute https:// URLs (the
// original DASH segment URLs). AVPlayer fetches those directly.
//
// Headers/cookies required by the source are attached to segment requests
// via AVURLAsset's options dictionary (AVURLAssetHTTPHeaderFieldsKey), not
// through the resource loader — the resource loader only handles the custom
// scheme, and https:// requests bypass it entirely.

/// A registered DASH→HLS conversion, held in memory while the track plays.
private struct ServedPlaylist: Sendable {
    let masterPlaylist: String
    let mediaPlaylists: [String: String]
    let headers: [String: String]
}

/// AVAssetResourceLoaderDelegate that serves generated HLS playlists from
/// memory under the `dash-hls://` scheme.
///
/// Usage:
///   1. Call `DashHLSServer.shared.register(result:headers:)` with the
///      DashToHLSResult from `DashToHLS.convert(...)`.
///   2. Build an AVURLAsset with `DashHLSServer.shared.assetURL` and set
///      `DashHLSServer.shared` as its resourceLoader delegate.
///   3. Call `DashHLSServer.shared.unregister()` when playback stops.
@MainActor
final class DashHLSServer: NSObject, AVAssetResourceLoaderDelegate {
    static let shared = DashHLSServer()

    /// The custom URL scheme this server handles.
    static let scheme = "dash-hls"

    /// The URL to use for the AVURLAsset (the master playlist).
    var assetURL: URL {
        URL(string: "\(Self.scheme)://master.m3u8")!
    }

    private var served: ServedPlaylist?
    private let queue = DispatchQueue(label: "app.bitchord.dash-hls", qos: .userInitiated)

    private override init() {
        super.init()
    }

    // MARK: - Registration

    /// Register a converted DASH→HLS result for serving.
    func register(result: DashToHLSResult, headers: [String: String]) {
        queue.async { [weak self] in
            self?.served = ServedPlaylist(
                masterPlaylist: result.masterPlaylist,
                mediaPlaylists: result.mediaPlaylists,
                headers: headers
            )
        }
    }

    /// Remove the currently served playlists. Call when playback stops.
    func unregister() {
        queue.async { [weak self] in
            self?.served = nil
        }
    }

    // MARK: - AVAssetResourceLoaderDelegate

    nonisolated func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let url = loadingRequest.request.url,
              url.scheme == Self.scheme else {
            return false
        }

        queue.async { [weak self] in
            guard let self else { return }
            self.handleRequest(loadingRequest, url: url)
        }
        return true
    }

    nonisolated func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForRenewalOfRequestedResource renewalRequest: AVAssetResourceRenewalRequest
    ) -> Bool {
        // No renewal needed — playlists are static once generated.
        return false
    }

    // MARK: - Request Handling (background queue)

    private func handleRequest(_ loadingRequest: AVAssetResourceLoadingRequest, url: URL) {
        guard let served else {
            finishWithError(loadingRequest, code: NSURLErrorResourceUnavailable)
            return
        }

        let path = url.path
        let content: String?

        if path == "/master.m3u8" || url.host == "master.m3u8" {
            content = served.masterPlaylist
        } else if path.hasPrefix("/media/") || url.host == "media" {
            // Extract rendition ID from /media/<id>.m3u8
            let filename = (path as NSString).lastPathComponent
            let renditionID = (filename as NSString).deletingPathExtension
            content = served.mediaPlaylists[renditionID]
        } else {
            content = nil
        }

        guard let content else {
            finishWithError(loadingRequest, code: NSURLErrorFileDoesNotExist)
            return
        }

        guard let data = content.data(using: .utf8) else {
            finishWithError(loadingRequest, code: NSURLErrorCannotDecodeContentData)
            return
        }

        // contentType is a UTI, not a MIME type. Playlists are tiny and always
        // answered whole, so ranged access is not offered.
        loadingRequest.contentInformationRequest?.isByteRangeAccessSupported = false
        loadingRequest.contentInformationRequest?.contentType = "public.m3u-playlist"
        loadingRequest.contentInformationRequest?.contentLength = Int64(data.count)
        loadingRequest.dataRequest?.respond(with: data)
        loadingRequest.finishLoading()
    }

    private func finishWithError(_ loadingRequest: AVAssetResourceLoadingRequest, code: Int) {
        let error = NSError(
            domain: NSURLErrorDomain,
            code: code,
            userInfo: [NSLocalizedDescriptionKey: "DASH-HLS playlist not found"]
        )
        loadingRequest.finishLoading(with: error)
    }
}

// MARK: - AVURLAsset Construction Helper

extension DashHLSServer {
    /// Build an AVURLAsset configured to serve the registered DASH→HLS playlists.
    ///
    /// Segment requests (https://) bypass the resource loader and go directly
    /// to the origin. The `headers` dictionary is attached via
    /// AVURLAssetHTTPHeaderFieldsKey so the source's required auth headers
    /// travel with every segment fetch.
    @MainActor
    func makeAsset(headers: [String: String]) -> AVURLAsset {
        var options: [String: Any] = [:]
        if !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let asset = AVURLAsset(url: assetURL, options: options)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }
}


