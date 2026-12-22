import Foundation
import AVFoundation
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - DASH→HLS Playback Integration
//
// When an external source (addon, module, custom source) returns a DASH
// manifest URL (.mpd / application/dash+xml), the Rust engine cannot play it
// — symphonia has no DASH demuxer. This extension detects DASH sources during
// resolution, converts the MPD to HLS playlists via DashToHLS, and routes
// playback through the existing AppleDolbyRenderer (a generic AVPlayer
// renderer) using the same load flow as the Dolby path — so transport
// controls, now-playing, nerd stats, ticks, and end/failure handling all work
// identically.
//
// The conversion happens at resolve time so the chosen rendition's codec,
// sample rate, channels and Atmos status are available for the source label
// and audio pipeline info before playback starts.

extension PlaybackController {

    /// A resolved source that has been detected as DASH and converted to HLS.
    struct DashResolvedSource: Sendable {
        let originalURL: String
        let headers: [String: String]
        let rendition: ResolvedDashRepresentation
        let allRenditions: [ResolvedDashRepresentation]
        let durationSec: Int?
    }

    /// Detect and convert a DASH manifest URL to an HLS-playable source.
    ///
    /// Returns nil if the URL is not a DASH manifest. Throws if the MPD
    /// cannot be fetched or parsed.
    ///
    /// Detection strategy:
    /// 1. `.mpd` extension → fetch and parse immediately.
    /// 2. Otherwise HEAD for Content-Type. If the MIME is definitively DASH,
    ///    fetch and parse. If HEAD fails or returns a non-definitive type
    ///    (application/octet-stream, text/plain, binary/octet-stream), fall
    ///    back to a ranged GET (bytes=0-1023) and sniff for `<MPD`.
    ///
    /// Only called for `.substitute`/`.other` external sources — never on the
    /// YouTube path — so first-play latency of normal tracks is unaffected.
    static func resolveDashIfNeeded(
        url: String,
        headers: [String: String],
        prefs: ResolvePrefs
    ) async throws -> DashResolvedSource? {
        guard let sourceURL = URL(string: url) else { return nil }

        let pathExtension = sourceURL.pathExtension.lowercased()
        let mightBeDash = pathExtension == "mpd" || url.lowercased().contains(".mpd")

        var fetchedData: Data?
        var mimeType: String?

        if mightBeDash {
            (fetchedData, mimeType) = try await fetchManifest(url: sourceURL, headers: headers)
        } else {
            mimeType = try? await fetchMIMEType(url: sourceURL, headers: headers)
            if let mimeType, isDefinitiveDashMIME(mimeType) {
                (fetchedData, _) = try await fetchManifest(url: sourceURL, headers: headers)
            } else if mimeType == nil || isNonDefinitiveMIME(mimeType!) {
                // HEAD failed or returned a generic type — sniff with a
                // ranged GET so we only pull the first 1 KB.
                if let (data, sniffedMIME) = try? await fetchRangedPrefix(url: sourceURL, headers: headers) {
                    mimeType = sniffedMIME ?? mimeType
                    if DashToHLS.isDashManifest(url: sourceURL, mimeType: mimeType, contentPrefix: data) {
                        // Sniff matched — fetch the full manifest for parsing.
                        (fetchedData, _) = try await fetchManifest(url: sourceURL, headers: headers)
                    }
                }
            }
        }

        let isDash = DashToHLS.isDashManifest(
            url: sourceURL,
            mimeType: mimeType,
            contentPrefix: fetchedData
        )
        guard isDash, let data = fetchedData else { return nil }

        let manifest = try DashManifest.parse(data: data)

        let preference = dashRenditionPreference()

        let routeKind = AudioRouteState.shared.kind
        let maxSampleRate: Int? = LosslessRoute.permitsLossless(routeKind: routeKind)
            ? nil
            : 48000

        let result = try DashToHLS.convert(
            manifest: manifest,
            documentURL: sourceURL,
            preference: preference,
            maxSampleRate: maxSampleRate,
            maxBitDepth: nil
        )

        await DashHLSServer.shared.register(result: result, headers: headers)

        return DashResolvedSource(
            originalURL: url,
            headers: headers,
            rendition: result.selectedRendition,
            allRenditions: result.allRenditions,
            durationSec: manifest.mediaPresentationDuration.map(Int.init)
        )
    }

    /// Load and play a DASH source through the existing AppleDolbyRenderer,
    /// mirroring the loadDolby flow exactly so onEnd/onFailure/now-playing/
    /// loadDidSucceed/transport all behave identically.
    @MainActor
    func loadDash(
        _ dash: DashResolvedSource,
        entry: QueueEntry,
        index: Int,
        start: Double,
        generation: UInt64
    ) async throws {
        guard playGeneration == generation else { return }
        let renderer = AppleDolbyRenderer()
        renderer.volume = targetOutputGain
        renderer.rate = Float(playbackRate)
        dolbyRenderer = renderer
        applySpatialPreference()
        do {
            let asset = await DashHLSServer.shared.makeAsset(headers: dash.headers)

            // AC-4 renditions are filtered out during selection (AVFoundation
            // has no AC-4 decoder), but guard here too so a manifest that
            // offers nothing but AC-4 fails with a clear error rather than
            // handing the renderer an undecodable stream.
            if dash.rendition.isDolbyAC4 {
                throw AppleDolbyRenderer.Failure.format
            }

            // Codec string for the renderer: "eac3-joc" only when JOC was
            // actually declared in the MPD — plain ec-3 stays "eac3".
            let codecString: String
            if dash.rendition.isDolbyAtmos {
                codecString = "eac3-joc"
            } else if dash.rendition.isDolbyDigitalPlus {
                codecString = "eac3"
            } else if dash.rendition.isDolbyDigital {
                codecString = "ac3"
            } else {
                codecString = dash.rendition.codecs ?? "aac"
            }

            // Display codec label for TrackInfoRec / nerd stats.
            let codecLabel: String
            if dash.rendition.isDolbyAtmos {
                codecLabel = "EAC3-JOC"
            } else if dash.rendition.isDolbyDigitalPlus {
                codecLabel = "EAC3"
            } else if dash.rendition.isDolbyDigital {
                codecLabel = "AC3"
            } else if dash.rendition.isDolbyAC4 {
                codecLabel = "AC-4"
            } else if dash.rendition.isLossless {
                codecLabel = (dash.rendition.codecs ?? "FLAC").uppercased()
            } else {
                codecLabel = (dash.rendition.codecs ?? "AAC").uppercased()
            }

            let fallback = AppleDolbyRenderer.FormatFallback(
                codec: codecLabel,
                sampleRate: UInt32(dash.rendition.audioSamplingRate ?? 44100),
                channels: UInt32(dash.rendition.channels ?? 2),
                kbps: UInt32(max(0, dash.rendition.bandwidth / 1000))
            )

            let info = try await renderer.prepare(
                source: dash.originalURL,
                title: entry.title,
                artist: entry.artist,
                codec: codecString,
                headers: [:],
                startAt: start,
                claimedKbps: UInt32(max(0, dash.rendition.bandwidth / 1000)),
                assetOverride: asset,
                formatFallback: fallback,
                stopCleanup: {
                    Task { @MainActor in
                        DashHLSServer.shared.unregister()
                    }
                }
            )
            guard playGeneration == generation, dolbyRenderer === renderer else { renderer.stop(); return }
            renderer.onEnd = { [weak self, weak renderer] in
                guard let self, self.playGeneration == generation, self.dolbyRenderer === renderer else { return }
                self.handleTrackEnded(.natural, source: dash.originalURL)
            }
            renderer.onFailure = { [weak self, weak renderer] in
                guard let self, self.playGeneration == generation, self.dolbyRenderer === renderer else { return }
                self.pausePlayback()
                self.lastError = String(localized: "The DASH source stopped serving playable audio.")
            }
            prepareNowPlayingForPlayback(entry: entry, duration: info.durationSeconds, position: start)
            let hold = holdAfterLoad
            if !hold { renderer.play() }
            loadDidSucceed(entry: entry, index: index, info: info, startAt: start, headers: [:])
            if hold { settleHeldLoad() }

            PlaybackDebugLog.shared.record(
                "DASH→HLS: selected \(dash.rendition.displayLabel) " +
                "(\(dash.rendition.audioSamplingRate.map { "\($0)" } ?? "?") Hz, " +
                "\(dash.rendition.channels ?? 0)ch, " +
                "Atmos=\(dash.rendition.isDolbyAtmos)) from \(dash.allRenditions.count) rendition(s)",
                about: entry.id
            )
        } catch {
            renderer.stop()
            if dolbyRenderer === renderer { dolbyRenderer = nil }
            await DashHLSServer.shared.unregister()
            throw error
        }
    }

    // MARK: - Private Helpers

    private static func isDefinitiveDashMIME(_ mimeType: String) -> Bool {
        let lower = mimeType.lowercased()
        return lower.contains("dash+xml") || lower.contains("application/dash")
    }

    private static func isNonDefinitiveMIME(_ mimeType: String) -> Bool {
        let lower = mimeType.lowercased()
        return lower.contains("octet-stream") || lower == "text/plain" ||
               lower.contains("binary") || lower.isEmpty
    }

    private static func fetchManifest(url: URL, headers: [String: String]) async throws -> (Data, String?) {
        var request = URLRequest(url: url)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let session = ProxyTransport.shared.session(for: request.url!) else {
            throw URLError(.badServerResponse)
        }
        let (data, response) = try await session.data(for: request)
        let mimeType = (response as? HTTPURLResponse)?.mimeType
        return (data, mimeType)
    }

    private static func fetchMIMEType(url: URL, headers: [String: String]) async throws -> String? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let session = ProxyTransport.shared.session(for: url) else {
            throw URLError(.badServerResponse)
        }
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.mimeType
    }

    /// Fetch only the first 1 KB of a resource for content sniffing.
    private static func fetchRangedPrefix(url: URL, headers: [String: String]) async throws -> (Data, String?) {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let session = ProxyTransport.shared.session(for: url) else {
            throw URLError(.badServerResponse)
        }
        let (data, response) = try await session.data(for: request)
        let mimeType = (response as? HTTPURLResponse)?.mimeType
        return (data, mimeType)
    }

    private static func dashRenditionPreference() -> DashRenditionPreference {
        let raw = PlatformSettings.shared.getString(key: "dash_rendition_preference", default: "ATMOS_FIRST")
        return DashRenditionPreference(rawValue: raw) ?? .atmosFirst
    }
}
