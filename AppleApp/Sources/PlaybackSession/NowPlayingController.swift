import Foundation
import ImageIO
import Observation
#if os(macOS)
import AppKit
#else
import UIKit
import WidgetKit
#endif
import MediaPlayer
import BitChordShared
#if os(iOS)
import NowPlaying
import AVFoundation
#if DEBUG
import Synchronization
#endif
#endif

/// Publish policy for the explicit-content flag (#26/#27). A track change
/// always replaces the stored value — nil included, so a track whose catalogue
/// row makes no claim never inherits the previous track's flag. A same-track
/// update replaces it only when the caller passes a value, so re-publishes
/// that omit the flag (position/rate refreshes, the auxiliary re-publish)
/// keep it. Kept at file scope so the standalone checks can compile this
/// policy without the MediaPlayer/NowPlaying dependencies of the controller.
enum NowPlayingExplicitPolicy {
    static func resolved(stored: Bool?, incoming: Bool?, trackChanged: Bool) -> Bool? {
        if trackChanged || incoming != nil { return incoming }
        return stored
    }
}

/// Selects the rendition matching the system's requested artwork shape (#27).
/// For tall requests, honor the primary clip when it is distinct from the
/// square cover (preserving Spotify vs Apple priority), otherwise prefer the
/// dedicated backdrop clip before falling back to the square cover. Square
/// requests prefer the independent square cover.
enum NowPlayingCanvasPolicy {
    static func videoURL(primary: URL?, square: URL?, backdrop: URL?, tall: Bool) -> URL? {
        if tall {
            if let primary, primary != square { return primary }
            return backdrop ?? primary ?? square
        }
        return square ?? primary ?? backdrop
    }
}

/// Lock-screen / media-key / Bluetooth controls (spec §3.2 NowPlayingController).
/// iOS 27 uses NowPlaying; older iOS and macOS use MediaPlayer.
@MainActor
final class NowPlayingController {
    private var metadataKey: String?
    private var artwork: MPMediaItemArtwork?
    /// The picture bytes `artwork` was made from, when the track carries its own.
    private var artworkBytes: Data?
    /// What the system is to be told. Kept here because reading it back from
    /// the system waits until it has finished with the last cover, which held
    /// the main thread for most of a second on a skip.
    private var info: [String: Any]?
    private var publishWaiting = false
    /// URL that `artwork` was built from — not the in-flight request.
    private var artworkURL: String?
    private var lastRequestedURL: String?
    /// What the system was last told of the playhead, and when.
    private var told: (position: Double, at: Date, rate: Double)?
    private var handlers: [Any] = []
    /// Explicit-content flag from the catalogue, published to system surfaces.
    private var isExplicit: Bool?
    /// Canvas URLs for animated lock-screen artwork on iOS 27+.
    private var canvasURL: URL?
    private var canvasFallbackURL: URL?
    private var canvasSquareURL: URL?
    private var canvasBackdropURL: URL?
    private var canvasPrewarmTask: Task<Void, Never>?
    /// Last metadata published, so auxiliary updates (explicit flag, canvas
    /// arriving after the initial publish) can re-publish a consistent snapshot.
    private var lastTitle: String = ""
    private var lastArtist: String = ""
    private var lastDuration: Double = 0
    private var lastArtworkData: Data?
    private var lastThumbnailUrl: String?
    private var lastIsPlaying: Bool = false
    private var lastPosition: Double?
    /// Whether `update`/`prepareForPlayback` has published metadata for the
    /// current `metadataKey`. Auxiliary updates arriving before the first
    /// publish (fetchCanvas runs before nowPlaying.update in loadDidSucceed)
    /// must store their values without re-publishing stale metadata.
    private var hasPublishedMetadata = false
#if os(iOS)
    private var modern: AnyObject?
#endif

    init() {
#if os(iOS)
        NowPlayingActivityController.endLegacyActivities()
        if #available(iOS 27, *) {
            resetModernModel()
            // iOS 27+: metadata and commands live EXCLUSIVELY on the
            // MediaSession. Publishing this playback through
            // MPNowPlayingInfoCenter / MPRemoteCommandCenter alongside it is
            // undefined behavior per Apple ("Don't mix the Now Playing
            // framework with ... MPNowPlayingInfoCenter and
            // MPRemoteCommandCenter ... for local playback"). No MP handlers here.
            return
        }
        DispatchQueue.main.async {
            UIApplication.shared.beginReceivingRemoteControlEvents()
        }
#endif
        // MP path: macOS, and iOS versions without the NowPlaying framework.
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        handlers.append(center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPlay?() }
            return .success
        })
        center.pauseCommand.isEnabled = true
        handlers.append(center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPause?() }
            return .success
        })
        center.togglePlayPauseCommand.isEnabled = true
        handlers.append(center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onToggle?() }
            return .success
        })
        center.nextTrackCommand.isEnabled = true
        handlers.append(center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onNext?() }
            return .success
        })
        center.previousTrackCommand.isEnabled = true
        handlers.append(center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPrevious?() }
            return .success
        })
        center.changePlaybackPositionCommand.isEnabled = true
        handlers.append(center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in self?.onSeek?(position) }
            return .success
        })
    }

    var onPlay: (() -> Void)?
#if os(iOS)
    var onPlayAsync: (() async throws -> Void)?
#endif
    var onPause: (() -> Void)?
    var onToggle: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onSeek: ((Double) -> Void)?

#if os(iOS)
    @available(iOS 27, *)
    private func resetModernModel() {
        let model = ModernNowPlaying()
        model.delegate = self
        modern = model
    }
#if DEBUG
    func verifyModernObservation() -> [String: Bool] {
        if #available(iOS 27, *) { return ModernNowPlaying.verifyObservation() }
        return [:]
    }
#endif
#endif

    /// Called only for an explicit play intent, after activation and a paused
    /// engine load have succeeded, before engine.play().
    func prepareForPlayback(id: String, title: String, artist: String, duration: Double,
                            artworkData: Data?, thumbnailUrl: String?, position: Double,
                            canNext: Bool, canPrevious: Bool, canSeek: Bool,
                            isExplicit: Bool? = nil) {
        self.isExplicit = isExplicit
        told = nil
        rememberMetadata(id: id, title: title, artist: artist, duration: duration,
                         artworkData: artworkData, thumbnailUrl: thumbnailUrl,
                         isPlaying: false, position: position)
#if os(iOS)
        if #available(iOS 27, *), let model = modern as? ModernNowPlaying {
            model.prepare(id: id, title: title, artist: artist, duration: duration,
                          artworkData: artworkData, thumbnailUrl: thumbnailUrl, position: position,
                          canNext: canNext, canPrevious: canPrevious, canSeek: canSeek,
                          isExplicit: isExplicit, canvasURL: canvasURL, canvasFallbackURL: canvasFallbackURL,
                          canvasSquareURL: canvasSquareURL, canvasBackdropURL: canvasBackdropURL)
        }
#endif
    }

    func update(id: String, title: String, artist: String, duration: Double,
                artworkData: Data?, thumbnailUrl: String?, isPlaying: Bool,
                position: Double? = nil, isExplicit: Bool? = nil) {
        // Captured before rememberMetadata moves metadataKey to `id`. A new
        // track must not inherit the previous one's explicit flag, static
        // artwork or canvas — nil clears on track change. Same-track updates
        // that omit the flag keep the stored value.
        let trackChanged = metadataKey != id
        self.isExplicit = NowPlayingExplicitPolicy.resolved(
            stored: self.isExplicit, incoming: isExplicit, trackChanged: trackChanged
        )
        rememberMetadata(id: id, title: title, artist: artist, duration: duration,
                         artworkData: artworkData, thumbnailUrl: thumbnailUrl,
                         isPlaying: isPlaying, position: position)
        // iOS 27 publishes exclusively through the MediaSession (see init:
        // mixing in MPNowPlayingInfoCenter yields undefined behavior).
#if os(iOS)
        if #available(iOS 27, *), let model = modern as? ModernNowPlaying {
            model.update(id: id, title: title, artist: artist, duration: duration,
                         artworkData: artworkData, thumbnailUrl: thumbnailUrl,
                         isPlaying: isPlaying, position: position,
                         isExplicit: self.isExplicit, canvasURL: canvasURL, canvasFallbackURL: canvasFallbackURL,
                         canvasSquareURL: canvasSquareURL, canvasBackdropURL: canvasBackdropURL)
            return
        }
#endif
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(PlatformSettings.shared.getFloat(key: "playback_speed", default: 1)) : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let explicit = self.isExplicit { info[MPMediaItemPropertyIsExplicit] = NSNumber(value: explicit) }
        if let position {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        } else if let old = self.info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = old
        }
        if lastRequestedURL != thumbnailUrl { lastRequestedURL = nil }
        if let item = artworkFromBytes(artworkData) {
            info[MPMediaItemPropertyArtwork] = item
            artworkURL = thumbnailUrl
            lastRequestedURL = thumbnailUrl
        } else if let artwork, artworkURL == thumbnailUrl {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        publish(info)
        if let thumbnailUrl, !thumbnailUrl.isEmpty, artworkData == nil,
           artworkURL != thumbnailUrl, lastRequestedURL != thumbnailUrl {
            fetchArtwork(
                id: id, url: thumbnailUrl, title: title, artist: artist,
                duration: duration, isPlaying: isPlaying
            )
        }
    }

    /// Push explicit-content and canvas metadata that arrives after the initial
    /// `update` — the canvas lookup is asynchronous, and the explicit flag is
    /// known from the queue entry. Re-publishes a consistent snapshot using the
    /// last metadata given to `update`/`prepareForPlayback`. When no metadata
    /// has been published yet for the current track, values are stored and the
    /// next `update` picks them up.
    func updateAuxiliaryMetadata(isExplicit: Bool?, canvasURL: URL?, canvasFallbackURL: URL?,
                                 canvasSquareURL: URL? = nil, canvasBackdropURL: URL? = nil) {
        let explicitChanged = isExplicit != nil && isExplicit != self.isExplicit
        let canvasChanged = canvasURL != self.canvasURL || canvasFallbackURL != self.canvasFallbackURL
            || canvasSquareURL != self.canvasSquareURL || canvasBackdropURL != self.canvasBackdropURL
        if isExplicit != nil { self.isExplicit = isExplicit }
        self.canvasURL = canvasURL
        self.canvasFallbackURL = canvasFallbackURL
        self.canvasSquareURL = canvasSquareURL
        self.canvasBackdropURL = canvasBackdropURL
        if canvasChanged { prewarmLockScreenCanvas() }
        guard hasPublishedMetadata, explicitChanged || canvasChanged,
              let key = metadataKey else { return }
        // Re-publish through the same path `update` uses, so both the MP and
        // iOS 27 surfaces see a single consistent snapshot.
        update(id: key, title: lastTitle, artist: lastArtist, duration: lastDuration,
               artworkData: lastArtworkData, thumbnailUrl: lastThumbnailUrl,
               isPlaying: lastIsPlaying, position: lastPosition)
    }

    private func prewarmLockScreenCanvas() {
        canvasPrewarmTask?.cancel()
        canvasPrewarmTask = nil
#if os(iOS)
        guard #available(iOS 27, *) else { return }
        // Speculative downloads/transcodes are the first work to shed when
        // the device is already hot; on-demand Lock Screen video requests
        // still resolve normally through the same cache.
        let thermalState = ProcessInfo.processInfo.thermalState
        guard thermalState != .serious, thermalState != .critical else { return }
        let compatible = AnimatedArtwork.compatibleAspectRatios
        let preferTall = compatible.isEmpty || compatible.contains(.tall)
        let targetRatio: CGFloat = preferTall ? 3.0 / 4.0 : 1.0
        guard let selected = NowPlayingCanvasPolicy.videoURL(
            primary: canvasURL, square: canvasSquareURL, backdrop: canvasBackdropURL, tall: preferTall
        ) else { return }
        let fallback = canvasFallbackURL
        canvasPrewarmTask = Task.detached(priority: .background) {
            // Rapid skipping must not kick off wasted downloads and
            // transcodes: let the track settle before any speculative work,
            // and abandon it entirely if a newer track cancelled this task.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if await CanvasFileCache.shared.cachedLockScreenVideo(
                for: selected, aspectRatio: targetRatio
            ) != nil {
                return
            }
            if let fallback, fallback != selected {
                _ = await CanvasFileCache.shared.cachedLockScreenVideo(
                    for: fallback, aspectRatio: targetRatio
                )
            }
        }
#endif
    }

    private func rememberMetadata(id: String, title: String, artist: String, duration: Double,
                                  artworkData: Data?, thumbnailUrl: String?,
                                  isPlaying: Bool, position: Double?) {
        // Preparation can establish the new ID before the first update.
        // Clear the old track's assets before either path advances the ID.
        if metadataKey != id {
            hasPublishedMetadata = false
            artwork = nil
            artworkBytes = nil
            artworkURL = nil
            lastRequestedURL = nil
            canvasURL = nil
            canvasFallbackURL = nil
            canvasSquareURL = nil
            canvasBackdropURL = nil
            canvasPrewarmTask?.cancel()
            canvasPrewarmTask = nil
        }
        metadataKey = id
        lastTitle = title
        lastArtist = artist
        lastDuration = duration
        lastArtworkData = artworkData
        lastThumbnailUrl = thumbnailUrl
        lastIsPlaying = isPlaying
        lastPosition = position
        hasPublishedMetadata = true
    }

    func updateCommands(canNext: Bool, canPrevious: Bool, canSeek: Bool) {
#if os(iOS)
        if #available(iOS 27, *), let model = modern as? ModernNowPlaying {
            model.canNext = canNext
            model.canPrevious = canPrevious
            model.canSeek = canSeek
            return
        }
#endif
        let commands = MPRemoteCommandCenter.shared()
        commands.nextTrackCommand.isEnabled = canNext
        commands.previousTrackCommand.isEnabled = canPrevious
        commands.changePlaybackPositionCommand.isEnabled = canSeek
    }

    /// The playhead on a tick. The system runs its own clock from the last
    /// position and rate it was given, so it is only told when that has gone
    /// wrong: telling it four times a second sent the cover again each time.
    func follow(position: Double, rate: Double) {
        if let told, abs(told.position + Date().timeIntervalSince(told.at) * told.rate - position) < 0.75, told.rate == rate { return }
        update(position: position)
        told = (position, Date(), rate)
    }

    func update(position: Double) {
        told = nil
#if os(iOS)
        if #available(iOS 27, *), let model = modern as? ModernNowPlaying {
            model.updatePosition(position)
            return
        }
#endif
        guard var info else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        publish(info)
    }

    func updateRate(_ rate: Double, position: Double? = nil) {
        told = nil
#if os(iOS)
        if #available(iOS 27, *), let model = modern as? ModernNowPlaying {
            model.updateRate(rate, position: position)
            return
        }
#endif
        guard var info else { return }
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        if let position {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        }
        publish(info)
    }

    /// Hands the system the newest description. Starting a song updates it
    /// several times within a few milliseconds, and the system converts the
    /// cover again for each one it is given, so it is given the last.
    private func publish(_ info: [String: Any]) {
        self.info = info
        guard !publishWaiting else { return }
        publishWaiting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.publishWaiting = false
            guard let info = self.info else { return }
            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = info
#if os(macOS)
            center.playbackState = (info[MPNowPlayingInfoPropertyPlaybackRate] as? Double ?? 0) > 0 ? .playing : .paused
#endif
        }
    }

    /// Called after audio activation and engine playback have succeeded.
    func playbackDidStart() {
#if os(iOS)
        if #available(iOS 27, *), let model = modern as? ModernNowPlaying {
            model.playbackDidStart()
        }
#endif
        requestPrimaryIfPossible(reason: "playback")
    }

    func requestPrimaryIfPossible(reason: String = "foreground") {
#if os(iOS)
        if #available(iOS 27, *), let model = modern as? ModernNowPlaying {
            model.requestPrimaryIfPossible(reason: reason)
        }
#endif
    }

    func audioSessionUnavailable() {
#if os(iOS)
        if #available(iOS 27, *), let model = modern as? ModernNowPlaying {
            model.suspendClaims()
        }
#endif
    }

    func stop() {
#if os(iOS)
        if #available(iOS 27, *), let model = modern as? ModernNowPlaying {
            model.stop()
            // A suspended framework call can retain the old representation.
            // It must never observe metadata or deliver commands for new play.
            resetModernModel()
            isExplicit = nil
            canvasURL = nil
            canvasFallbackURL = nil
            canvasSquareURL = nil
            canvasBackdropURL = nil
            canvasPrewarmTask?.cancel()
            canvasPrewarmTask = nil
            metadataKey = nil
            hasPublishedMetadata = false
            return
        }
#endif
        lastRequestedURL = nil
        isExplicit = nil
        canvasURL = nil
        canvasFallbackURL = nil
        canvasSquareURL = nil
        canvasBackdropURL = nil
        canvasPrewarmTask?.cancel()
        canvasPrewarmTask = nil
        metadataKey = nil
        hasPublishedMetadata = false
        info = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
#if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
#endif
    }

    private func artworkFromBytes(_ data: Data?) -> MPMediaItemArtwork? {
        guard let data else { return nil }
        if let artwork, artworkBytes == data { return artwork }
        guard let image = Self.cover(data) else { return nil }
        artworkBytes = data
        let item = Self.item(image)
        artwork = item
        return item
    }

    /// The cover at the largest size the system shows it, decoded once.
    nonisolated private static func cover(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 600,
        ] as CFDictionary)
    }

    /// Asked for several sizes on a queue of the system's own, so it hands
    /// over the decoded picture and draws nothing.
    nonisolated private static func item(_ image: CGImage) -> MPMediaItemArtwork {
        let size = CGSize(width: image.width, height: image.height)
        return MPMediaItemArtwork(boundsSize: size) { requested in
#if os(iOS)
            UIImage(cgImage: image)
#else
            NSImage(cgImage: image, size: requested)
#endif
        }
    }

    /// Fetch the thumbnail off-main, then publish it. `lastRequestedURL` is
    /// the in-flight cache key so a later track cannot land artwork on this one.
    private func fetchArtwork(
        id: String, url: String, title: String, artist: String, duration: Double, isPlaying: Bool
    ) {
        lastRequestedURL = url
        let sized = SharedArtwork.sized(url, 544) ?? url
        let headers = LocalArtwork.isReference(sized) ? [:] : WebDavBridge.shared.playbackHeaders(fileUrl: sized)
        Task.detached(priority: .utility) { [weak self] in
            guard let data = await ArtworkRequests.shared.data(url: sized, headers: headers),
                  !data.isEmpty, let image = Self.cover(data) else { return }
            await MainActor.run { [weak self] in
                guard let self, self.metadataKey == id, self.lastRequestedURL == url else { return }
                let item = Self.item(image)
                self.artwork = item
                self.artworkURL = url
                guard var info = self.info else { return }
                info[MPMediaItemPropertyArtwork] = item
                self.publish(info)
            }
        }
    }
}

#if os(iOS)
/// iOS 27 publishes an explicit media session, including its playback state.
/// Keep it separate from the legacy MediaPlayer path: Apple says not to publish
/// the same local playback through both APIs.
@available(iOS 27, *)
@Observable
@MainActor
private final class ModernNowPlaying: MediaSessionRepresentable {
    let id = "bitchord-player-\(UUID().uuidString)"
    weak var delegate: NowPlayingController?
    var title = ""
    var artist = ""
    var duration: Double = 0
    @ObservationIgnored private var playback = NowPlayingPlaybackState()
    // Observe the actual framework value. Getters must not mutate diagnostic
    // state or accidentally make command availability depend on playback.
    private(set) var playbackSnapshot: MediaPlaybackSnapshot?
    var position: Double { playback.position }
    var rate: Double { playback.rate }
    var preparing: Bool { playback.preparing }
    var artworkData: Data?
    var artworkURL: String?
    var isExplicit: Bool?
    var canvasURL: URL?
    var canvasFallbackURL: URL?
    var canvasSquareURL: URL?
    var canvasBackdropURL: URL?
    var canNext = false
    var canPrevious = false
    var canSeek = false
    var contentID: String?
    @ObservationIgnored private var lastSnapshotState: String?
    @ObservationIgnored private lazy var lifecycle = NowPlayingLifecycle(
        makeSession: { [weak self] in
            guard let self else { return nil }
            return ModernNowPlayingSession(MediaSession(self))
        },
        audioReady: { AudioSessionManager.isActive },
        // Control Center makes a foreground app inactive. It is still in the
        // foreground; native selection there must not be treated as background.
        foreground: { UIApplication.shared.applicationState != .background },
        log: { message in
            PlaybackDebugLog.shared.record(message)
            NSLog("[BitChord] %@", message)
        }
    )

    var content: (any MediaContentRepresentable)? {
        guard let contentID else { return nil }
        let imageData = artworkData
        let imageURL = artworkURL
        let artwork: Artwork? = (imageData != nil || imageURL != nil)
            ? Artwork(id: "\(contentID)|\(imageURL ?? "embedded")") { _ in
                if let imageData { return try ArtworkRepresentation(data: imageData) }
                guard let imageURL
                else { throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable }
                let sized = SharedArtwork.sized(imageURL, 544) ?? imageURL
                let headers = LocalArtwork.isReference(sized) ? [:] : WebDavBridge.shared.playbackHeaders(fileUrl: sized)
                guard let data = await ArtworkRequests.shared.data(url: sized, headers: headers)
                else { throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable }
                return try ArtworkRepresentation(data: data)
            }
            : nil
        // Animated lock-screen artwork from the Canvas lookup. The system can
        // request either square (1:1) or tall (3:4) expanded artwork, and both
        // preview images and local MP4 videos must match the requested aspect
        // ratio so iOS accepts and frames them cleanly.
        let animatedArtwork: AnimatedArtwork? = {
            let primary = canvasURL
            let fallback = canvasFallbackURL
            let canvasSquare = canvasSquareURL
            let canvasBackdrop = canvasBackdropURL
            let squareURL = NowPlayingCanvasPolicy.videoURL(
                primary: primary, square: canvasSquare, backdrop: canvasBackdrop, tall: false
            )
            let tallURL = NowPlayingCanvasPolicy.videoURL(
                primary: primary, square: canvasSquare, backdrop: canvasBackdrop, tall: true
            )
            guard squareURL != nil || tallURL != nil else { return nil }
            let compatible = AnimatedArtwork.compatibleAspectRatios
            var ratios: [AnimatedArtwork.AspectRatio] = []
            if squareURL != nil, compatible.isEmpty || compatible.contains(.square) {
                ratios.append(.square)
            }
            if tallURL != nil, compatible.isEmpty || compatible.contains(.tall) {
                ratios.append(.tall)
            }
            if ratios.isEmpty { ratios = [.square] }
            return AnimatedArtwork(
                id: "\(contentID)|canvas-v2|\(squareURL?.absoluteString ?? "")|\(tallURL?.absoluteString ?? "")",
                supportedAspectRatios: ratios,
                preview: { requestedSize, aspectRatio in
                    let targetRatio: CGFloat = aspectRatio == .tall ? 3.0 / 4.0 : 1.0
                    if let selected = NowPlayingCanvasPolicy.videoURL(
                        primary: primary, square: canvasSquare, backdrop: canvasBackdrop, tall: aspectRatio == .tall
                    ), let cachedVideo = await CanvasFileCache.shared.cachedLockScreenVideoIfPresent(
                        for: selected, aspectRatio: targetRatio
                    ), let frame = await CanvasPreviewImage.firstFrame(of: cachedVideo, aspectRatio: targetRatio) {
                        let message = "animated artwork preview ratio=\(aspectRatio) size=\(Int(requestedSize.width))x\(Int(requestedSize.height)) source=videoFrame frame=\(frame.width)x\(frame.height)"
                        PlaybackDebugLog.shared.record(message)
                        NSLog("[BitChord] %@", message)
                        return try ArtworkRepresentation(cgImage: frame)
                    }
                    let rawData: Data?
                    if let imageData {
                        rawData = imageData
                    } else if let imageURL {
                        let sized = SharedArtwork.sized(imageURL, 1080) ?? imageURL
                        let headers = LocalArtwork.isReference(sized) ? [:] : WebDavBridge.shared.playbackHeaders(fileUrl: sized)
                        rawData = await ArtworkRequests.shared.data(url: sized, headers: headers)
                    } else {
                        rawData = nil
                    }
                    guard let rawData, !rawData.isEmpty else {
                        throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable
                    }
                    if let cropped = CanvasPreviewImage.centerCropped(from: rawData, aspectRatio: targetRatio) {
                        let message = "animated artwork preview ratio=\(aspectRatio) size=\(Int(requestedSize.width))x\(Int(requestedSize.height)) source=coverCropped frame=\(cropped.width)x\(cropped.height)"
                        PlaybackDebugLog.shared.record(message)
                        NSLog("[BitChord] %@", message)
                        return try ArtworkRepresentation(cgImage: cropped)
                    }
                    return try ArtworkRepresentation(data: rawData)
                },
                video: { requestedSize, aspectRatio in
                    let targetRatio: CGFloat = aspectRatio == .tall ? 3.0 / 4.0 : 1.0
                    guard let selected = NowPlayingCanvasPolicy.videoURL(
                        primary: primary, square: canvasSquare, backdrop: canvasBackdrop, tall: aspectRatio == .tall
                    ) else {
                        throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable
                    }
                    if let rendition = await CanvasFileCache.shared.cachedLockScreenVideo(
                        for: selected, aspectRatio: targetRatio, requestedSize: requestedSize
                    ), rendition.isFileURL {
                        let message = "animated artwork video ratio=\(aspectRatio) size=\(Int(requestedSize.width))x\(Int(requestedSize.height)) local=true host=\(selected.host ?? "local") file=\(rendition.lastPathComponent)"
                        PlaybackDebugLog.shared.record(message)
                        NSLog("[BitChord] %@", message)
                        return rendition
                    }
                    if let fallback, fallback != selected,
                       let rendition = await CanvasFileCache.shared.cachedLockScreenVideo(
                           for: fallback, aspectRatio: targetRatio, requestedSize: requestedSize
                       ), rendition.isFileURL {
                        let message = "animated artwork video fallback-rendition ratio=\(aspectRatio) size=\(Int(requestedSize.width))x\(Int(requestedSize.height)) local=true host=\(fallback.host ?? "local") file=\(rendition.lastPathComponent)"
                        PlaybackDebugLog.shared.record(message)
                        NSLog("[BitChord] %@", message)
                        return rendition
                    }
                    let message = "animated artwork video unavailable ratio=\(aspectRatio) size=\(Int(requestedSize.width))x\(Int(requestedSize.height)) host=\(selected.host ?? "unknown")"
                    PlaybackDebugLog.shared.record(message)
                    NSLog("[BitChord] %@", message)
                    throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable
                }
            )
        }()
        var music: MusicContent
        // The animated initializer requires a nonoptional poster.
        if let animatedArtwork, let artwork {
            music = MusicContent(
                id: contentID, songTitle: title, artistName: artist,
                albumName: "", type: .audio,
                duration: duration > 0 ? .finite(duration) : nil,
                artwork: artwork, animatedArtwork: animatedArtwork
            )
        } else {
            music = MusicContent(
                id: contentID, songTitle: title, artistName: artist,
                albumName: "", type: .audio,
                duration: duration > 0 ? .finite(duration) : nil,
                artwork: artwork
            )
        }
        music.isExplicit = isExplicit
        return music
    }

    private func publishPlayback(_ value: NowPlayingPlaybackState) {
        playback = value
        guard contentID != nil else {
            playbackSnapshot = nil
            return
        }
        let state = value.preparing ? "buffering" : (value.rate > 0 ? "playing" : "paused")
        let snapshot = MediaPlaybackSnapshot(
            state: value.preparing ? .buffering : (value.rate > 0 ? .playing(rate: Float(value.rate)) : .paused),
            elapsedTime: value.position, timestamp: value.timestamp
        )
        if playbackSnapshot != snapshot { playbackSnapshot = snapshot }
        if lastSnapshotState != state {
            lastSnapshotState = state
            record("snapshot published state=\(state) position=\(value.position)")
        }
    }

    var commands: [MediaCommand] {
        return [
            .play { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.performPlay()
            },
            .pause { [weak self] in try self?.perform("pause", action: self?.delegate?.onPause) },
            .next { [weak self] in try self?.perform("next", action: self?.delegate?.onNext) }.enabled(canNext),
            .previous { [weak self] in try self?.perform("previous", action: self?.delegate?.onPrevious) }.enabled(canPrevious),
            .seekToPosition { [weak self] seconds in
                guard let self else { throw CancellationError() }
                try self.perform("seek position=\(seconds)", action: self.delegate?.onSeek.map { seek in { seek(seconds) } })
            }.enabled(canSeek),
        ]
    }

    private func performPlay() async throws {
        guard let contentID, let action = delegate?.onPlayAsync else {
            throw CancellationError()
        }
        record("command received play")
        do {
            try await NowPlayingCommandCompletion.perform(action: action) {
                self.contentID == contentID && self.rate > 0 && !self.preparing
            }
            record("command completed play")
        } catch {
            record("command failed play: \(error)")
            throw error
        }
    }

    private func perform(_ command: String, action: (() -> Void)?) throws {
        guard contentID != nil, let action else {
            record("command rejected \(command): inactive session or missing handler")
            throw CancellationError()
        }
        record("command received \(command)")
        action()
        record("command dispatched \(command)")
    }

    private func record(_ event: String) {
        let message = "Now Playing \(event) session=\(id) content=\(contentID ?? "none") "
            + "rate=\(rate) preparing=\(preparing) appState=\(UIApplication.shared.applicationState.rawValue)"
        PlaybackDebugLog.shared.record(message)
        NSLog("[BitChord] %@", message)
    }

    func prepare(id: String, title: String, artist: String, duration: Double,
                 artworkData: Data?, thumbnailUrl: String?, position: Double,
                 canNext: Bool, canPrevious: Bool, canSeek: Bool,
                 isExplicit: Bool? = nil, canvasURL: URL? = nil, canvasFallbackURL: URL? = nil,
                 canvasSquareURL: URL? = nil, canvasBackdropURL: URL? = nil) {
        update(id: id, title: title, artist: artist, duration: duration,
               artworkData: artworkData, thumbnailUrl: thumbnailUrl,
               isPlaying: false, position: position,
               isExplicit: isExplicit, canvasURL: canvasURL, canvasFallbackURL: canvasFallbackURL,
               canvasSquareURL: canvasSquareURL, canvasBackdropURL: canvasBackdropURL)
        self.canNext = canNext
        self.canPrevious = canPrevious
        self.canSeek = canSeek
        // Ordinary resume keeps the published paused snapshot until playback
        // actually starts. A buffering snapshot is only needed for registration.
        publishPlayback(playback.updating(preparing: !lifecycle.hasSession))
        lifecycle.prepare()
    }

    func playbackDidStart() {
        publishPlayback(playback.updating(preparing: false))
        lifecycle.update(contentID: contentID, playing: rate > 0)
        record("audio playback started")
    }

    func update(id: String, title: String, artist: String, duration: Double,
                artworkData: Data?, thumbnailUrl: String?, isPlaying: Bool,
                position: Double?, isExplicit: Bool? = nil,
                canvasURL: URL? = nil, canvasFallbackURL: URL? = nil,
                canvasSquareURL: URL? = nil, canvasBackdropURL: URL? = nil) {
        let elapsed = position ?? (contentID == id ? nil : 0)
        // Every write below invalidates the observed `content`, which makes
        // iOS mediaserverd re-fetch Artwork/AnimatedArtwork. Routine
        // position/rate refreshes re-pass identical metadata, so guard each
        // write with an equality check: nil still clears on a track change
        // (the controller passes its already-resolved values, nil included),
        // but a no-op update publishes nothing.
        if contentID != id { contentID = id }
        if title != self.title { self.title = title }
        if artist != self.artist { self.artist = artist }
        if duration != self.duration { self.duration = duration }
        if artworkData != self.artworkData { self.artworkData = artworkData }
        if thumbnailUrl != self.artworkURL { self.artworkURL = thumbnailUrl }
        if isExplicit != self.isExplicit { self.isExplicit = isExplicit }
        if canvasURL != self.canvasURL { self.canvasURL = canvasURL }
        if canvasFallbackURL != self.canvasFallbackURL { self.canvasFallbackURL = canvasFallbackURL }
        if canvasSquareURL != self.canvasSquareURL { self.canvasSquareURL = canvasSquareURL }
        if canvasBackdropURL != self.canvasBackdropURL { self.canvasBackdropURL = canvasBackdropURL }
        let speed = Double(PlatformSettings.shared.getFloat(key: "playback_speed", default: 1))
        updateRate(isPlaying ? speed : 0, position: elapsed)
    }

    func updateRate(_ rate: Double, position: Double? = nil) {
        let validRate = rate.isFinite ? max(0, rate) : 0
        // One write publishes a consistent state/time pair. Unchanged metadata
        // keeps the original timestamp instead of restarting native progress.
        publishPlayback(playback.updating(rate: validRate, position: position))
        lifecycle.update(contentID: contentID, playing: self.rate > 0)
    }

    func updatePosition(_ position: Double) {
        publishPlayback(playback.updating(position: position))
    }

    func requestPrimaryIfPossible(reason: String) {
        lifecycle.request(reason: reason)
    }

    func suspendClaims() {
        lifecycle.suspend()
    }

    func stop() {
        lifecycle.stop()
        playback = NowPlayingPlaybackState()
        playbackSnapshot = nil
        title = ""
        contentID = nil
        isExplicit = nil
        canvasURL = nil
        canvasFallbackURL = nil
        canvasSquareURL = nil
        canvasBackdropURL = nil
    }

#if DEBUG
    /// Exercise the actual SDK adapter's observation dependencies, without
    /// creating another media session or touching the user's audio session.
    static func verifyObservation() -> [String: Bool] {
        let model = ModernNowPlaying()
        model.update(id: "observation-fixture", title: "Fixture", artist: "Fixture", duration: 40,
                     artworkData: nil, thumbnailUrl: nil, isPlaying: true, position: 2)
        let snapshotChanged = Mutex(false)
        let commandsChanged = Mutex(false)
        withObservationTracking { _ = model.playbackSnapshot } onChange: {
            snapshotChanged.withLock { $0 = true }
        }
        withObservationTracking { _ = model.commands } onChange: {
            commandsChanged.withLock { $0 = true }
        }
        model.updateRate(0, position: 2)
        var checks = [
            "observation.pauseSnapshot": snapshotChanged.withLock { $0 },
            "observation.pauseKeepsCommands": !commandsChanged.withLock { $0 },
            "observation.pausedValue": model.playbackSnapshot == MediaPlaybackSnapshot(
                state: .paused, elapsedTime: 2, timestamp: model.playback.timestamp)
        ]
        let positionChangedCommands = Mutex(false)
        withObservationTracking { _ = model.commands } onChange: {
            positionChangedCommands.withLock { $0 = true }
        }
        model.updatePosition(3)
        checks["observation.positionKeepsCommands"] = !positionChangedCommands.withLock { $0 }
        let resumedSnapshot = Mutex(false)
        withObservationTracking { _ = model.playbackSnapshot } onChange: {
            resumedSnapshot.withLock { $0 = true }
        }
        model.updateRate(1, position: 3)
        checks["observation.resumeSnapshot"] = resumedSnapshot.withLock { $0 }
        checks["observation.playingValue"] = model.playbackSnapshot == MediaPlaybackSnapshot(
            state: .playing(), elapsedTime: 3, timestamp: model.playback.timestamp)
        checks["observation.noPublication"] = !model.lifecycle.hasSession
        return checks
    }
#endif
}

/// Keep framework-specific observation and errors outside the tested policy.
@available(iOS 27, *)
@MainActor
private final class ModernNowPlayingSession: NowPlayingSessionDriver {
    private let session: MediaSession<ModernNowPlaying>
    private var observing = false
    private var lastEligibility = false
    private var lastApplicationPrimary = false
    private var eligibilityChanged: (@MainActor () -> Void)?

    init(_ session: MediaSession<ModernNowPlaying>) { self.session = session }
    var canBecomeApplicationPrimary: Bool { session.canBecomeApplicationPrimary }
    var isApplicationPrimary: Bool { session.isApplicationPrimary }
    var isSystemPrimary: Bool { session.isSystemPrimary }
    func publish() async throws { try await session.requestToBecomeApplicationPrimary() }
    func promote() async throws { try await session.requestToBecomeSystemPrimary() }

    func classify(_ error: Error) -> NowPlayingClaimFailure {
        switch error as? MediaSessionError {
        case .sessionInvalidated: return .invalidated
        case .invalidState: return .ineligible
        default: return .transient
        }
    }

    func observeEligibility(_ changed: @escaping @MainActor () -> Void) {
        observing = true
        lastEligibility = canBecomeApplicationPrimary
        lastApplicationPrimary = isApplicationPrimary
        eligibilityChanged = changed
        observe()
    }

    func stopObserving() {
        observing = false
        eligibilityChanged = nil
    }

    private func observe() {
        guard observing else { return }
        withObservationTracking {
            _ = session.canBecomeApplicationPrimary
            _ = session.isApplicationPrimary
            _ = session.isSystemPrimary
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observing else { return }
                let eligible = self.canBecomeApplicationPrimary
                let applicationPrimary = self.isApplicationPrimary
                let message = "Now Playing status session=\(self.session.id) eligible=\(eligible) "
                    + "applicationPrimary=\(applicationPrimary) systemPrimary=\(self.isSystemPrimary)"
                PlaybackDebugLog.shared.record(message)
                NSLog("[BitChord] %@", message)
                // A superseded uncancellable request can steal application
                // primary from the new session. Recover on that status edge;
                // system prominence changes alone never trigger takeover.
                let needsPublication = eligible && (!self.lastEligibility
                    || (self.lastApplicationPrimary && !applicationPrimary))
                self.lastEligibility = eligible
                self.lastApplicationPrimary = applicationPrimary
                self.observe()
                if needsPublication { self.eligibilityChanged?() }
            }
        }
    }
}
#endif

/// Publishes the widget snapshot into the App Group container
/// (spec §3.2 WidgetStatePublisher / §9): ready-to-play semantics, no
/// position, last-played fallback handled widget-side. Artwork crosses as a
/// file (the spec's "size-capped artwork file"), and the whole publish runs
/// off the main thread — preference writes to a group container can stall on
/// container resolution and must never block the UI.
@MainActor
final class WidgetStatePublisher {
    func publish(entry: QueueEntry?, isPlaying: Bool, canNext: Bool, canPrevious: Bool) {
        guard let entry else { return }
        let group = "group.app.bitchord.BitChord"
        // Unprovisioned App Groups hang cfprefsd on write — skip when the
        // container is missing rather than compiling DEBUG out entirely.
        guard Self.ownsGroup, FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: group
        ) != nil else { return }
        let title = entry.title
        let artist = entry.artist
        let artwork = entry.artworkData
        let isExplicit = entry.isExplicit ?? false
        let artworkURL = Self.artworkFileURL()
        DispatchQueue.global(qos: .utility).async {
            guard let defaults = UserDefaults(suiteName: group) else { return }
            defaults.set(title, forKey: "widget.title")
            defaults.set(artist, forKey: "widget.artist")
            defaults.set(isPlaying, forKey: "widget.playing")
            defaults.set(canNext, forKey: "widget.canNext")
            defaults.set(canPrevious, forKey: "widget.canPrevious")
            defaults.set(isExplicit, forKey: "widget.explicit")
            if let artwork {
                if let url = artworkURL {
                    try? artwork.write(to: url, options: .atomic)
                    defaults.set(url.path, forKey: "widget.artworkPath")
                }
            } else {
                defaults.removeObject(forKey: "widget.artworkPath")
            }
            // Control Center controls read the same keys; tell the system to
            // re-read them. iOS 18+ only — macOS needs 26 for ControlWidget.
            #if os(iOS)
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadControls(ofKind: "BitChordPlaybackControl")
                ControlCenter.shared.reloadControls(ofKind: "BitChordNextControl")
            }
            #endif
        }
    }

    /// Whether this copy is signed as a member of the group. macOS hands out the
    /// container's address either way, and then asks the listener to allow
    /// "access to data from other apps" when a copy that is not one, like the
    /// Mac download, writes there. Its widget could not read it anyway.
    private static let ownsGroup: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil)
        return (groups as? [String])?.isEmpty == false
        #else
        return true
        #endif
    }()

    nonisolated private static func artworkFileURL() -> URL? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.app.bitchord.BitChord"
        ) else { return nil }
        return container.appendingPathComponent("widget-artwork.jpg")
    }
}
