import Foundation
import AVFoundation
import AudioToolbox

/// Preserve E-AC-3/JOC for Apple's system renderer instead of downmixing it in Rust.
/// No account headers are handed to AVFoundation's automatic redirect handling.
///
/// Also serves as the generic AVPlayer renderer for DASH→HLS sources: callers
/// can pass a pre-built `AVURLAsset` (with a custom-scheme resource loader
/// delegate already attached) via `assetOverride`, plus a `formatFallback` for
/// codecs whose format descriptions HLS does not expose (FLAC, AAC in fMP4).
@MainActor
final class AppleDolbyRenderer {
    static var available: Bool { AVURLAsset.isPlayableExtendedMIMEType("audio/mp4; codecs=\"ec-3\"") }

    /// AC-4 format ID ('ac-4'). Recognised so an AC-4 track can be labelled
    /// correctly in diagnostics, but AVFoundation ships no AC-4 decoder —
    /// `available` never gates on it and `prepare` never claims to decode it.
    static let ac4FormatID: UInt32 = 0x61632D34 // 'ac-4'
    private var preparation: UInt64 = 0
    private(set) var isLiveBroadcast = false
    private(set) var player: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var observation: NSKeyValueObservation?
    private(set) var info: TrackInfoRec?
    /// Whether the last prepared source declared AC-4. AVFoundation cannot
    /// decode AC-4, so this is surfaced for accurate UI labelling only.
    private(set) var isAC4Source: Bool = false
    /// Optional cleanup invoked from stop() — used by DASH→HLS to unregister
    /// served playlists when the renderer tears down.
    private var stopCleanup: (() -> Void)?
    var onEnd: (() -> Void)?
    var onFailure: (() -> Void)?
    var volume: Float = 1 { didSet { player?.volume = volume } }
    var rate: Float = 1
    var position: Double { player.map { max(0, CMTimeGetSeconds($0.currentTime())) } ?? 0 }
    var duration: Double { info?.durationSeconds ?? 0 }
    var progressing: Bool { player?.timeControlStatus == .playing }

    enum Failure: LocalizedError {
        case unavailable, credentials, format
        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "Apple's Dolby playback renderer is unavailable for this source.")
            case .credentials: String(localized: "This Dolby source requires an authenticated transport.")
            case .format: String(localized: "The source did not contain playable Dolby audio.")
            }
        }
    }

    /// Metadata fallback for codecs whose ASBD HLS/fMP4 does not expose through
    /// CMAudioFormatDescriptionGetStreamBasicDescription (FLAC, AAC, etc.).
    struct FormatFallback: Sendable {
        let codec: String
        let sampleRate: UInt32
        let channels: UInt32
        let kbps: UInt32
    }

    func prepare(source: String, title: String, artist: String, codec: String?, headers: [String: String], startAt: Double, claimedKbps: UInt32,
                 assetOverride: AVURLAsset? = nil, formatFallback: FormatFallback? = nil,
                 stopCleanup: (() -> Void)? = nil) async throws -> TrackInfoRec {
        stop()
        self.stopCleanup = stopCleanup
        let revision = preparation
        guard headers.isEmpty else { throw Failure.credentials }
        let asset: AVURLAsset
        if let assetOverride {
            // Pre-built asset (e.g. DASH→HLS with custom-scheme resource loader).
            // The asset retains its resource loader delegate for its lifetime.
            asset = assetOverride
        } else {
            let url = source.hasPrefix("http") ? URL(string: source) : URL(fileURLWithPath: source)
            guard let url, url.user == nil, url.password == nil,
                  url.isFileURL || url.scheme == "https" else { throw Failure.unavailable }
            asset = AVURLAsset(url: url)
        }
        // AVPlayerItem validates the live manifest as it prepares. Avoid serial
        // asset probes and Dolby track discovery before starting a broadcast.
        let live = codec == "Live HLS"
        isLiveBroadcast = live
        if !live {
            guard try await asset.load(.isPlayable) else { throw Failure.unavailable }
        }
        try Task.checkCancellation()
        guard preparation == revision else { throw CancellationError() }
        let item = AVPlayerItem(asset: asset)
        if live { item.preferredForwardBufferDuration = 3 }
        let instance = AVPlayer(playerItem: item)
        instance.volume = volume
        instance.automaticallyWaitsToMinimizeStalling = true
        player = instance
        if !live, let group = try await asset.loadMediaSelectionGroup(for: .audible),
           let option = group.options.first(where: { option in
               option.mediaSubTypes.contains { $0.uint32Value == kAudioFormatEnhancedAC3 }
           }) {
            item.select(option, in: group)
        }
        for _ in 0..<(live ? 600 : 150) {
            try Task.checkCancellation()
            guard preparation == revision else { throw CancellationError() }
            if item.status != .unknown { break }
            try await Task.sleep(for: .milliseconds(live ? 25 : 100))
        }
        guard preparation == revision else { throw CancellationError() }
        guard item.status == .readyToPlay, player === instance else { throw Failure.unavailable }
        var tracks: [AVAssetTrack] = live ? [] : try await asset.loadTracks(withMediaType: .audio)
        if tracks.isEmpty && !live {
            instance.volume = 0
            instance.play()
            for _ in 0..<100 {
                try Task.checkCancellation()
            guard preparation == revision else { throw CancellationError() }
                tracks = item.tracks.compactMap { $0.assetTrack }.filter { $0.mediaType == .audio }
                if !tracks.isEmpty { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            instance.pause()
            await instance.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            instance.volume = volume
        }
        NSLog("[BitChord] Apple audio asset track count=%d", tracks.count)
        var format: AudioStreamBasicDescription?
        var bitrate = claimedKbps
        var detectedAC4 = false
        for track in tracks {
            let descriptions = try await track.load(.formatDescriptions)
            for description in descriptions {
                if let value = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                    NSLog("[BitChord] Apple audio asset format id=%u channels=%u rate=%.0f", value.mFormatID, value.mChannelsPerFrame, value.mSampleRate)
                }
                if let value = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                   value.mFormatID == kAudioFormatEnhancedAC3 || value.mFormatID == kAudioFormatAC3 {
                    format = value
                    bitrate = UInt32(max(0, try await track.load(.estimatedDataRate)) / 1000)
                    break
                }
                // Recognise AC-4 for accurate labelling only. The format is
                // recorded so the UI can say "AC-4 (no decoder)" rather than
                // mislabelling it as EAC3 or AC3, but it is never treated as
                // a playable Dolby format.
                if let value = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                   value.mFormatID == Self.ac4FormatID {
                    detectedAC4 = true
                }
            }
            if format != nil { break }
        }
        guard preparation == revision else { throw CancellationError() }
        let seconds = CMTimeGetSeconds(item.duration)
        let durationSeconds = seconds.isFinite ? max(0, seconds) : 0
        let isDeclaredAtmos = ["eac3-joc", "ec3-joc", "dolby-atmos"].contains(codec?.lowercased() ?? "")
        let isDeclaredAC4 = ["ac4", "ac-4"].contains(codec?.lowercased() ?? "")
        isAC4Source = isDeclaredAC4 || detectedAC4
        let result: TrackInfoRec
        if detectedAC4 && format == nil {
            // AC-4 was detected in the stream but AVFoundation has no decoder
            // for it. Report it honestly rather than falling through to a
            // generic error or mislabelling it as another codec.
            throw Failure.format
        } else if let format {
            result = TrackInfoRec(title: title, artist: artist, source: source,
                durationSeconds: durationSeconds,
                codec: isDeclaredAtmos && format.mFormatID == kAudioFormatEnhancedAC3 ? "EAC3-JOC" : (format.mFormatID == kAudioFormatEnhancedAC3 ? "EAC3" : "AC3"),
                sampleRate: UInt32(format.mSampleRate), bitDepth: 0, channels: format.mChannelsPerFrame, kbps: bitrate)
        } else if let fallback = formatFallback {
            // HLS/fMP4 may not expose an ASBD for the codec (FLAC, AAC, etc.).
            // Fall back to the rendition metadata the DASH manifest declared.
            // The codec string here already encodes Atmos vs non-Atmos
            // ("EAC3-JOC" only when JOC was declared in the MPD).
            result = TrackInfoRec(title: title, artist: artist, source: source,
                durationSeconds: durationSeconds,
                codec: fallback.codec,
                sampleRate: fallback.sampleRate, bitDepth: 0,
                channels: fallback.channels, kbps: fallback.kbps)
        } else {
            throw Failure.format
        }
        info = result
        if startAt > 0 { await instance.seek(to: CMTime(seconds: startAt, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self, weak instance] _ in
            Task { @MainActor in guard self?.player === instance else { return }; self?.onEnd?() }
        }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self, weak instance] _ in
            Task { @MainActor in guard self?.player === instance else { return }; self?.onFailure?() }
        }
        observation = item.observe(\.status, options: [.new]) { [weak self, weak instance] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in guard self?.player === instance else { return }; self?.onFailure?() }
        }
        return result
    }
    func play() { player?.playImmediately(atRate: rate) }
    func pause() { player?.pause() }
    func seek(_ seconds: Double) { player?.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600)) }
    func stop() {
        isLiveBroadcast = false
        preparation &+= 1
        player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        endObserver = nil; failureObserver = nil; observation = nil; info = nil; isAC4Source = false
        let cleanup = stopCleanup
        stopCleanup = nil
        cleanup?()
    }
    var nerd: NerdStatsRec? {
        guard let info else { return nil }
        // Apple's renderer owns the full decode→output path. BitChord's
        // native engine — including its bit-perfect exclusive output — is
        // completely bypassed, so the stats must say so plainly rather than
        // implying the native DAC status applies.
        return NerdStatsRec(codec: info.codec, sampleRate: info.sampleRate, bitDepth: 0,
            channels: info.channels, kbps: info.kbps, loudnessGainDb: nil, transitionMatchDb: nil, swapCorrelation: nil,
            activeStages: [String(localized: "Apple system rendering (native DSP and bit-perfect output bypassed)")], converterDelayFrames: 0,
            protectionReductionDb: 0, protectionInterventions: 0, buildRevision: "AVFoundation",
            decoderImplementation: "Apple AVFoundation", decodedLayout: String(localized: "\(Int(info.channels)) channels"),
            queuedTargetMs: 0, loudnessOrigin: String(localized: "System controlled"), singLevel: 0)
    }
}
