import AVFoundation
import Foundation
import Observation
import QuartzCore
#if os(iOS)
import UIKit
#endif

/// The clock the picture follows. The host supplies these from the audio player;
/// they are closures rather than the controller itself so this file stays out
/// of the engine and owns no audio state.
struct VideoClock {
    var position: @MainActor () -> Double
    var isPlaying: @MainActor () -> Bool
    /// 1.0 normally; the engine's pitch-preserving speed otherwise.
    var rate: @MainActor () -> Double = { 1 }
}

/// One muted, video-only `AVPlayer` that follows the audio engine's clock.
///
/// The audio engine is the only clock; this player never owns sound and never
/// tells the engine anything. Every 250 ms it compares the picture's position
/// with the engine's and either lets it run, nudges its rate by at most ±0.1,
/// seeks it when the drift is past 150 ms, or pauses it with the transport.
/// Any video failure is contained here: the state becomes `.failed`, the layer
/// disappears, and the artwork returns while the audio keeps playing.
///
/// A side with several renditions loads through a master playlist whose first
/// variant is the one closest to 480p (`startsOnFirstEligibleVariant`), so the
/// first frame is small and quick and the player climbs by itself; a failure
/// falls back to the best single segmented rendition, then the whole file.
/// The controller can also hold one parked item — a prepared side loaded on
/// this same player, paused and held out of the ready state so it never ticks,
/// never shows and never keeps the display awake — which `unpark` promotes so
/// a tap shows a picture at once.
///
/// A surface owns the `AVPlayerLayer`; this class only owns the player and the
/// policy. Nothing is wired to the player UI yet: the O9 surfaces pass a
/// `VideoClock` and call `attach`/`detach`.
@MainActor
@Observable
final class VideoSideController {
    enum State: Equatable {
        case idle
        case loading
        case ready
        /// The picture is not usable; the surface should show the artwork.
        case failed
    }

    /// How a side is loaded, in fallback order: the master playlist over every
    /// rendition, the best single segmented rendition, then the whole file.
    private enum LoadStage {
        case master
        case segmented
        case whole
    }

    private(set) var state: State = .idle
    /// The side currently attached, for the surface's aspect ratio and title.
    private(set) var side: ResolvedVideoSide?
    /// Song time to picture time, when the picture is another upload of the
    /// song with its own cut (an intro, an interlude). Nil: the same timeline.
    @ObservationIgnored private var timeMap: VideoVersionAlignment.Map? {
        didSet { if timeMap != oldValue { followCut() } }
    }
    /// The song is at a passage its video does not carry: the video is showing
    /// another scene there, so the artwork stands in until it comes back.
    private(set) var awayFromSong = false
    private func followCut() {
        let away = timeMap.map { !$0.segments.isEmpty && !$0.carries(clock.position()) } ?? false
        if away != awayFromSong { awayFromSong = away }
    }

    /// The most the automatic choice may open at: nil is uncapped, a height
    /// caps the master playlist's variants (the smallest rendition plays when
    /// none fits). Set by the owner from the listener's quality pick and the
    /// network's metered state; read once per load.
    var heightCap: Int?
    /// The listener's held quality: when set, the master playlist lists that
    /// variant first with the lower ones after as fallback. Nil is Automatic.
    var heldHeight: Int?
    /// Whether a surface would draw the picture if it were ready. The display
    /// stays awake only while a picture is really shown and playing.
    @ObservationIgnored var pictureVisible = false {
        didSet { updateDisplaySleep() }
    }
    /// The height on screen now, from the item's presentation size.
    private(set) var playingHeight: Int?
    /// Set while an un-parked item seeks to the current position before it is
    /// shown: the state stays .loading until that seek lands, so a parked item
    /// never shows its old frame.
    @ObservationIgnored private var holdReadyForSeek = false

    /// Replaced only when a picture that is mixing out takes the old one along.
    private(set) var player = VideoSideController.makePlayer()
    /// How large the picture is drawn, so it is never fetched and decoded
    /// larger than that.
    var pictureSize = PictureSize.small {
        didSet { if pictureSize != oldValue { applyLimits() } }
    }
    /// The height the picture is drawn at, in device pixels: 720p fills a
    /// phone's card and looks soft across a Mac's window. The last large size is
    /// kept, so a picture loading for a player that is opening knows it.
    var drawnPixels = 0 {
        didSet { if drawnPixels != oldValue { applyLimits() } }
    }
    /// Times the current picture ran out of frames to show.
    @ObservationIgnored private var stalls = 0
    @ObservationIgnored private var stallObserver: NSObjectProtocol?
    /// While a seek's frame waits for the song to reach it, nothing corrects it.
    @ObservationIgnored private var heldUntil: CFTimeInterval = 0
    /// Where the song stood when it was last at rest or told to move. The
    /// transport says "playing" before any sound is out, and a picture started
    /// then runs ahead of the song.
    @ObservationIgnored private var songRest: (at: Double, since: CFTimeInterval)?
    @ObservationIgnored private var soundWatch: Task<Void, Never>?
    @ObservationIgnored private var clock: VideoClock
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var presentationObservation: NSKeyValueObservation?
    @ObservationIgnored private var failedObserver: NSObjectProtocol?
    /// The asset's resource loader holds its delegate weakly.
    @ObservationIgnored private var loader: ChunkedVideoLoader?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var lastSeekAt: CFTimeInterval = 0
    /// The mapped target of the last seek issued, so a check can tell which
    /// time map a seek used.
    @ObservationIgnored private(set) var lastSeekTarget: Double?
    /// How long a seek on this picture takes to land, averaged: the policy
    /// aims that far ahead of a playing engine. Starts small and honest — the
    /// first measured seek replaces the guess within the first second.
    @ObservationIgnored private var seekLead: Double = 0.1
    @ObservationIgnored private var lastStatusLog: CFTimeInterval = 0
    /// The tap this load answers, for the elapsed-ms start logs.
    @ObservationIgnored private var startMark: CFTimeInterval?

    // The parked item: a prepared side loaded on this same player, paused and
    // kept out of the ready state so nothing ticks, shows or keeps the display
    // awake. One at a time; `unpark` promotes it, `releasePark` drops it.
    @ObservationIgnored private var parkedItem: AVPlayerItem?
    @ObservationIgnored private var parkedLoader: ChunkedVideoLoader?
    @ObservationIgnored private var parkedURL: String?
    @ObservationIgnored private var parkedMap: VideoVersionAlignment.Map?
    @ObservationIgnored private var parkedPosition: Double = 0
    @ObservationIgnored private var parkedStatus: NSKeyValueObservation?
    /// Whether the parked item is ready to play.
    private(set) var parkedReady = false

    /// - Parameter clock: read on the main actor, once per tick.
    init(clock: VideoClock) {
        self.clock = clock
    }

    /// The Picture in Picture window takes its frames from this player while the
    /// app itself is away.
    var keepsPlayingInBackground = false { didSet { applyBackgroundPolicy() } }
    private func applyBackgroundPolicy() {
        player.audiovisualBackgroundPlaybackPolicy = keepsPlayingInBackground ? .continuesIfPossible : .pauses
    }

    private static func makePlayer() -> AVPlayer {
        let player = AVPlayer()
        player.isMuted = true
        player.volume = 0
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        // The picture never leaves for AirPlay: the engine owns the audio route,
        // and a muted picture on a TV must not look like a route change.
        player.allowsExternalPlayback = false
        player.actionAtItemEnd = .pause
        // The picture is not the point of the track: do not wait for a large
        // buffer before showing the frame the engine is already at.
        player.automaticallyWaitsToMinimizeStalling = false
        return player
    }

    enum PictureSize { case small, card, full }

    /// The height worth fetching for, in device pixels.
    private var wantedPixels: Int {
        if pictureSize == .small { return 360 }
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            return drawnPixels > 0 ? drawnPixels : (pictureSize == .full ? 1080 : 720)
        }
        #endif
        // YouTube's small sizes are also its most compressed, and on a large
        // screen seen from close by that shows: well over the drawn size.
        return drawnPixels > 0 ? max(720, drawnPixels * 7 / 5) : 1080
    }

    /// What the next item is offered and where it opens. Nil leaves the side's
    /// own order.
    private func qualityPlan(for side: ResolvedVideoSide, opening: Bool = false) -> VideoQualityPlan? {
        // A picture being parked is for the full player, not the thumbnails.
        let pixels = opening ? max(720, wantedPixels) : wantedPixels
        return VideoQualityPlan.make(side.renditions, maxHeight: heightCap, heldHeight: heldHeight,
                                     pixels: pixels, bitsPerSecond: VideoThroughput.shared.bitsPerSecond)
    }

    /// The rendition a picture of `side` would open at now.
    func startRendition(of side: ResolvedVideoSide) -> VideoRendition? {
        let plan = qualityPlan(for: side, opening: true)
        return side.firstVariant(maxHeight: heightCap, heldHeight: plan?.startHeight ?? heldHeight)
    }

    /// The most the current item may fetch and hold: what fills the place it is
    /// drawn in. A height the listener picked is theirs on every large surface.
    private func applyLimits() {
        guard let item = player.currentItem, item !== parkedItem else { return }
        var size = CGSize.zero
        if pictureSize == .small {
            size = CGSize(width: 640, height: 360)
        } else if heldHeight == nil, let side,
                  let target = VideoQualityPlan.target(side.renditions, pixels: wantedPixels) {
            size = CGSize(width: target.width, height: target.height)
        }
        if item.preferredMaximumResolution != size { item.preferredMaximumResolution = size }
        // Keep forward buffer bounded (6 s large, 4 s thumbnail) so active and
        // outgoing 1080p video decoders do not accumulate 100+ MB of decoded
        // frames during transitions and skips.
        item.preferredForwardBufferDuration = pictureSize == .small ? 4 : 6
    }

    /// A picture that goes on playing on its own while the next one mixes in.
    final class Deck {
        let player: AVPlayer
        let aspect: Double
        /// How much of the frame's height is picture.
        let share: Double
        /// The item holds its loader weakly.
        private let loader: ChunkedVideoLoader?

        fileprivate init(player: AVPlayer, aspect: Double, share: Double, loader: ChunkedVideoLoader?) {
            self.player = player
            self.aspect = aspect
            self.share = share
            self.loader = loader
        }

        func stop() {
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }

    /// Gives away the picture on screen with its player and starts over with a
    /// fresh one. Nil when no picture is showing.
    func handOff(share: Double) -> Deck? {
        guard state == .ready, let side, player.currentItem != nil else { return nil }
        let deck = Deck(player: player, aspect: side.aspectRatio ?? 16.0 / 9.0, share: share, loader: loader)
        forgetItem()
        player = Self.makePlayer()
        applyBackgroundPolicy()
        self.side = nil
        timeMap = nil
        state = .idle
        updateDisplaySleep()
        return deck
    }

    deinit {
        timer?.invalidate()
        if let failedObserver {
            NotificationCenter.default.removeObserver(failedObserver)
        }
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
    }

    /// The clock can be supplied after construction (the surface owns the
    /// environment player); every surface passes the same closures.
    func setClock(_ clock: VideoClock) {
        self.clock = clock
        clockChanged()
    }

    /// Called by transport events so a stopped timer can resume immediately
    /// when audio starts, changes rate, or seeks.
    func clockChanged() {
        heldUntil = 0
        songRest = (clock.position(), CACurrentMediaTime())
        tick()
    }

    /// Whether the song can be heard moving since it was last at rest.
    private func songMoves(_ songTime: Double) -> Bool {
        guard let rest = songRest else { return true }
        guard songTime > rest.at + 0.001 || songTime < rest.at - 0.05 else { return false }
        songRest = nil
        return true
    }

    /// Looks again shortly for the first sound. Past two seconds the ordinary
    /// timer is often enough.
    private func watchForSound() {
        guard soundWatch == nil, let rest = songRest, CACurrentMediaTime() - rest.since < 2 else { return }
        soundWatch = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(12))
            guard let self else { return }
            self.soundWatch = nil
            self.tick()
        }
    }

    /// Marks the tap this load answers; the ready and first-frame logs measure
    /// their elapsed milliseconds from it.
    func beginStart(mark: CFTimeInterval) {
        startMark = mark
    }

    /// Attach the side for the current track, or nil to go back to the artwork.
    /// Attaching the same URL again is a no-op, so a view can call this on every
    /// body pass; a changed time map is applied with one seek.
    func attach(_ side: ResolvedVideoSide?, timeMap: VideoVersionAlignment.Map? = nil) {
        guard let side, let url = side.url.flatMap(URL.init(string:)) else {
            detach()
            return
        }
        let mapChanged = self.timeMap != timeMap
        self.timeMap = timeMap
        if self.side?.url == side.url, state == .failed {
            // Keep the failure stable after releasing its item; repeated body
            // passes must not recreate and retry the same refused rendition.
            self.side = side
            return
        }
        if self.side?.url == side.url, player.currentItem != nil {
            // Keep the current item, including a failed one: a repeated body
            // pass must not rebuild (and retry) a video that already refused.
            self.side = side
            if mapChanged, player.currentItem?.status == .readyToPlay {
                // The measured map landed after the picture started on a
                // provisional one: one seek onto the real timeline.
                seekToEngine(tolerance: 0.1)
            } else {
                tick()
            }
            return
        }
        tearDownItem()
        self.side = side
        state = .loading
        load(side, url: url, stage: side.renditions.isEmpty ? .segmented : .master)
    }

    /// Rebuilds the current item at the engine's position: a quality switch
    /// takes effect now, not on the next track.
    func reload() {
        guard let side = self.side, let url = side.url.flatMap(URL.init(string:)),
              player.currentItem != nil || state == .loading else { return }
        let map = timeMap
        tearDownItem()
        self.side = side
        self.timeMap = map
        state = .loading
        load(side, url: url, stage: side.renditions.isEmpty ? .segmented : .master)
    }

    /// One item for the side, at `stage`. The master playlist starts on the
    /// variant closest to 480p and lets the player climb; the segmented stage
    /// is the best single rendition as one media playlist; the whole stage is
    /// the full MP4 in bounded ranges, which AVFoundation reads to the end
    /// before it is ready (the fallback when the head has no index).
    private func load(_ side: ResolvedVideoSide, url: URL, stage: LoadStage) {
        // Overlap the start variant's index fetch with the player's own
        // playlist requests: by the time AVFoundation asks for the variant,
        // its segment index is already cached. The cache coalesces this with
        // any identical fetch already in flight.
        let plan = qualityPlan(for: side)
        if stage == .master,
           let rendition = side.firstVariant(maxHeight: heightCap, heldHeight: plan?.startHeight ?? heldHeight),
           let renditionURL = URL(string: rendition.url) {
            let headers = side.headers
            Task(priority: .utility) {
                _ = try? await VideoIndexCache.shared.index(source: renditionURL, headers: headers)
            }
        }
        // Bounded ranges, with the headers the resolving client sent: the
        // player's own open-ended requests are slowed to playback speed.
        let loader = ChunkedVideoLoader(source: url, headers: side.headers,
                                        renditions: plan?.renditions ?? side.renditions, maxHeight: heightCap,
                                        heldHeight: plan?.startHeight ?? heldHeight)
        let options: [String: Any] = side.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": side.headers]
        let asset: AVURLAsset
        var startsOnFirstVariant = false
        switch stage {
        case .master:
            asset = AVURLAsset(url: ChunkedVideoLoader.masterPlaylistURL, options: options)
            startsOnFirstVariant = true
        case .segmented:
            if let best = side.bestRendition(maxHeight: heightCap) {
                asset = AVURLAsset(url: ChunkedVideoLoader.variantURL(height: best.height), options: options)
            } else {
                asset = AVURLAsset(url: ChunkedVideoLoader.playlistURL, options: options)
            }
        case .whole:
            if let chunked = loader.assetURL {
                asset = AVURLAsset(url: chunked)
            } else {
                asset = AVURLAsset(url: url, options: options)
            }
        }
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        let item = AVPlayerItem(asset: asset)
        // The first frame comes from the first (smallest) variant; the player
        // then climbs to what the line can carry.
        if startsOnFirstVariant { item.startsOnFirstEligibleVariant = true }
        PlaybackDebugLog.shared.record(
            "video sync: loading \(side.width ?? 0)x\(side.height ?? 0) itag \(side.itag ?? 0) via \(side.clientName) "
                + "\(stage), cap \(heightCap.map { String($0) } ?? "none"), drawn \(wantedPixels) px, "
                + String(format: "%.0f Mbps, ", VideoThroughput.shared.bitsPerSecond / 1_000_000)
                + "headers \(side.headers.keys.sorted().joined(separator: ",")), throttled=\(side.hasNParameter)"
        )
        install(item: item, loader: loader, side: side, stage: stage, url: url)
    }

    /// Observers and the player assignment for one item. Installed before the
    /// item is assigned: a cached item can be ready immediately, and each
    /// callback checks item identity after hopping.
    private func install(item: AVPlayerItem, loader: ChunkedVideoLoader, side: ResolvedVideoSide,
                         stage: LoadStage, url: URL) {
        self.loader = loader
        observe(item: item, side: side, stage: stage, url: url)
        player.replaceCurrentItem(with: item)
        applyLimits()
        tick()
    }

    /// The status, presentation-size and failure observers for one item. Also
    /// used by `unpark`, which promotes an item already on the player.
    private func observe(item: AVPlayerItem, side: ResolvedVideoSide, stage: LoadStage, url: URL) {
        observeStalls(of: item)
        let attachedAt = CACurrentMediaTime()
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    PlaybackDebugLog.shared.record(String(
                        format: "video sync: ready in %.1fs", CACurrentMediaTime() - attachedAt
                    ))
                    if let mark = self.startMark {
                        self.startMark = nil
                        PlaybackDebugLog.shared.record(String(
                            format: "video start: item ready in %.0f ms", (CACurrentMediaTime() - mark) * 1000
                        ))
                    }
                    self.lastSeekAt = 0
                    // The first frame appears at once: seek to the engine's
                    // position with a generous tolerance, then let the sync
                    // policy correct whatever is left. An un-park that already
                    // issued its seek owns the transition; the seek completion
                    // sets .ready so a parked item never shows its old frame.
                    if !self.holdReadyForSeek { self.state = .ready }
                    let songTime = self.clock.position()
                    let target = self.timeMap.map { $0.videoTime(at: songTime) } ?? songTime
                    let currentVideo = item.currentTime().seconds
                    // On a fresh track start or transition at 0.0 s (offset 0),
                    // the decoded initial frame is already at the target; avoid
                    // flushing it with a redundant seek round-trip.
                    let alreadyAtTarget = !self.holdReadyForSeek
                        && target.isFinite && currentVideo.isFinite
                        && abs(target - currentVideo) <= 0.12
                    if !self.isSeeking && !alreadyAtTarget { self.seekToEngine(tolerance: 0.1) }
                    self.updateDisplaySleep()
                    self.tick()
                case .failed:
                    PlaybackDebugLog.shared.record(
                        "video sync: the item failed: \(item.error.map { String(describing: $0) } ?? "no error")"
                    )
                    switch stage {
                    case .master:
                        self.tearDownItem()
                        self.state = .loading
                        self.load(side, url: url, stage: .segmented)
                    case .segmented:
                        self.tearDownItem()
                        self.state = .loading
                        self.load(side, url: url, stage: .whole)
                    case .whole:
                        self.fail()
                    }
                default:
                    break
                }
            }
        }
        presentationObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item else { return }
                let size = item.presentationSize
                let height = size.height > 0 ? Int(size.height.rounded()) : nil
                guard height != self.playingHeight else { return }
                self.playingHeight = height
                if let height { PlaybackDebugLog.shared.record("video: showing \(height)p") }
            }
        }
        failedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item else { return }
                self.fail()
            }
        }
    }

    /// The picture ran dry. AVFoundation steps down by itself when it has a step
    /// to take; when that is not enough the next load is offered every size.
    private func observeStalls(of item: AVPlayerItem) {
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
        stalls = 0
        stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item, self.state == .ready else { return }
                self.stalls += 1
                PlaybackDebugLog.shared.record("video: ran dry at \(self.playingHeight.map { "\($0)p" } ?? "?") (\(self.stalls))")
                guard self.stalls == 2, self.heldHeight == nil else { return }
                let playing = self.side?.renditions.first { $0.height == self.playingHeight }?.bitrate
                VideoThroughput.shared.ranDry(at: Double(playing ?? 1_000_000))
                self.reload()
            }
        }
    }

    /// Detach the picture: stop, tear the item down, go back to idle/artwork.
    /// A parked item stays loaded — it is not shown (the owner's side is nil)
    /// and not ticking (the state leaves .ready) — so a tap can still un-park
    /// it; `releasePark` is what drops it.
    func detach() {
        holdReadyForSeek = false
        if let item = parkedItem, player.currentItem === item {
            side = nil
            timeMap = nil
            state = .idle
            startMark = nil
            updateDisplaySleep()
            return
        }
        tearDownItem()
        side = nil
        timeMap = nil
        state = .idle
        startMark = nil
        updateDisplaySleep()
    }

    // MARK: - Parking

    /// Loads a prepared side on this player, paused and held out of the ready
    /// state: never ticking, never shown, one second of forward buffer, near
    /// the engine's position at the time it was parked. Turning the switch on
    /// promotes it with `unpark` instead of loading. Never parks over a live
    /// picture.
    func park(_ side: ResolvedVideoSide, timeMap: VideoVersionAlignment.Map?) {
        releasePark()
        guard state == .idle, let url = side.url.flatMap(URL.init(string:)) else { return }
        let plan = qualityPlan(for: side, opening: true)
        let loader = ChunkedVideoLoader(source: url, headers: side.headers,
                                        renditions: plan?.renditions ?? side.renditions, maxHeight: heightCap,
                                        heldHeight: plan?.startHeight ?? heldHeight)
        let options: [String: Any] = side.headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": side.headers]
        let asset = AVURLAsset(
            url: side.renditions.isEmpty ? ChunkedVideoLoader.playlistURL : ChunkedVideoLoader.masterPlaylistURL,
            options: options
        )
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        let item = AVPlayerItem(asset: asset)
        if !side.renditions.isEmpty { item.startsOnFirstEligibleVariant = true }
        // One second of buffer is enough to start instantly and no more: a
        // parked item must not download the track.
        item.preferredForwardBufferDuration = 1
        parkedItem = item
        parkedLoader = loader
        parkedURL = side.url
        parkedMap = timeMap
        parkedPosition = clock.position()
        parkedReady = false
        // Only the parking observer runs while parked: the ready state (and
        // with it the timer, the display sleep and the surface) stays off.
        parkedStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self, self.parkedItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    self.parkedReady = true
                    // Near the position the engine was at when it was parked,
                    // with a generous tolerance: the un-park seek corrects.
                    let target = self.parkedMap.map { $0.videoTime(at: self.parkedPosition) } ?? self.parkedPosition
                    let time = CMTime(seconds: max(0, target), preferredTimescale: 600)
                    let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
                    self.player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
                    PlaybackDebugLog.shared.record("video: parked item ready")
                case .failed:
                    self.releasePark()
                default:
                    break
                }
            }
        }
        self.loader = loader
        self.side = side
        self.timeMap = timeMap
        state = .loading
        player.replaceCurrentItem(with: item)
    }

    /// Promotes the parked item when it is exactly the side being published —
    /// ready or still loading. The newer map (the argument) wins when there is
    /// one. The state stays .loading until a generous-tolerance seek to the
    /// engine's current position lands, so a parked item never shows its old
    /// frame; a still-loading item shows its first frame when ready. Returns
    /// false when nothing usable is parked, so the caller loads normally.
    @discardableResult
    func unpark(as side: ResolvedVideoSide, timeMap: VideoVersionAlignment.Map?) -> Bool {
        guard let item = parkedItem, player.currentItem === item, item.status != .failed,
              parkedURL == side.url, let url = side.url.flatMap(URL.init(string:)) else { return false }
        let map = timeMap ?? parkedMap
        let loader = parkedLoader
        parkedStatus = nil
        parkedItem = nil
        parkedLoader = nil
        parkedURL = nil
        parkedMap = nil
        parkedReady = false
        self.side = side
        self.timeMap = map
        if let loader { self.loader = loader }
        holdReadyForSeek = true
        state = .loading
        lastSeekAt = 0
        applyLimits()
        observe(item: item, side: side,
                stage: side.renditions.isEmpty ? .segmented : .master, url: url)
        // Seek first, then show: issue the generous-tolerance seek to the
        // engine's current position now; its completion sets .ready. A still
        // loading item is seeked by the ready handler when it gets there.
        if item.status == .readyToPlay { seekToEngine(tolerance: 0.1) }
        updateDisplaySleep()
        releaseHoldIfStuck(item)
        PlaybackDebugLog.shared.record("video: un-parked the prepared item")
        return true
    }

    /// AVFoundation finishes a paused player's seek only once something draws
    /// it. Every surface mounts its layer while loading, but one that closes
    /// in between must not leave the picture loading for good.
    private func releaseHoldIfStuck(_ item: AVPlayerItem) {
        Task { [weak self, weak item] in
            var waited = 0
            while waited < 3 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let item, self.holdReadyForSeek, self.player.currentItem === item else { return }
                if item.status == .readyToPlay { waited += 1 }
            }
            guard let self, let item, self.holdReadyForSeek, self.player.currentItem === item else { return }
            self.holdReadyForSeek = false
            self.isSeeking = false
            self.state = .ready
            self.tick()
        }
    }

    /// Drops the parked item and stops its downloads. A picture that was
    /// already promoted (or is playing) is left alone.
    func releasePark() {
        guard parkedItem != nil || parkedURL != nil || parkedStatus != nil || parkedReady else { return }
        parkedStatus = nil
        if let item = parkedItem, player.currentItem === item {
            player.pause()
            player.replaceCurrentItem(with: nil)
            loader = nil
            side = nil
            timeMap = nil
            state = .idle
        }
        parkedItem = nil
        parkedLoader = nil
        parkedURL = nil
        parkedMap = nil
        parkedReady = false
        updateDisplaySleep()
    }

    // MARK: - Sync policy

    /// One policy pass. Called by the timer; exposed so a surface can force a
    /// pass after a transport change instead of waiting for the next 250 ms.
    func tick() {
        followCut()
        updateDisplaySleep()
        updateTimer()
        if state != .idle, CACurrentMediaTime() - lastStatusLog >= 2,
           state != .ready || isSeeking || player.currentItem?.status != .readyToPlay {
            lastStatusLog = CACurrentMediaTime()
            PlaybackDebugLog.shared.record(
                "video sync: held (state=\(state) item=\(player.currentItem?.status.rawValue ?? -1) seeking=\(isSeeking))"
            )
        }
        guard state == .ready, let item = player.currentItem, item.status == .readyToPlay, !isSeeking else {
            return
        }
        // The engine's position is song time; the picture runs on its own
        // upload's timeline when the two cuts differ. Within a segment the map
        // has slope one, so the rate policy below is unchanged, and crossing
        // into the next segment is a drift past the threshold: one seek over
        // the interlude, aimed ahead as any other.
        let songTime = clock.position()
        let engine = timeMap.map { $0.videoTime(at: songTime) } ?? songTime
        let video = player.currentTime().seconds
        guard engine.isFinite, video.isFinite else { return }
        let now = CACurrentMediaTime()
        if !clock.isPlaying() {
            songRest = (songTime, now)
        } else if !songMoves(songTime), abs(engine - video) < 1 {
            // A moment's grace: a change of speed also asks, and the song is
            // already moving through that.
            if player.rate != 0, let rest = songRest, now - rest.since > 0.04 { player.pause() }
            watchForSound()
            return
        } else if player.rate == 0, now >= heldUntil {
            startInStep()
        }
        if now < heldUntil, clock.isPlaying() { return }
        if now - lastStatusLog >= 30 {
            lastStatusLog = now
            PlaybackDebugLog.shared.record(String(
                format: "video sync: engine %.2f video %.2f playing=%@ rate %.2f control=%d waiting=%@ lead %.2f",
                engine, video, clock.isPlaying() ? "yes" : "no", player.rate, player.timeControlStatus.rawValue,
                player.reasonForWaitingToPlay?.rawValue ?? "-", seekLead
            ))
        }
        let decision = VideoSyncPolicy.decide(
            engineSeconds: engine,
            videoSeconds: video,
            enginePlaying: clock.isPlaying(),
            engineRate: clock.rate(),
            videoRate: player.rate,
            secondsSinceSeek: now - lastSeekAt,
            seekLead: seekLead
        )
        switch decision {
        case .none:
            break
        case .pause:
            player.pause()
        case .play(let rate):
            if abs(player.rate - rate) > 0.005 || player.rate == 0 {
                player.playImmediately(atRate: rate)
            }
        case .seek(let seconds):
            PlaybackDebugLog.shared.record(String(format: "video sync: off by %.2fs, moving to the song", engine - video))
            isSeeking = true
            lastSeekAt = now
            let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
            let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
            player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSeeking = false
                    if finished {
                        let took = CACurrentMediaTime() - now
                        self.seekLead = min(2, max(0.05, self.seekLead * 0.5 + took * 0.5))
                        self.startInStep()
                    }
                    self.tick()
                }
            }
        }
    }

    /// How far past the song a seek aims, for the picture to be waiting there.
    private static let stepMargin = 0.12

    /// A picture that landed just ahead of the song holds its frame until the
    /// song gets there and starts on that instant. Started at once it would run
    /// early and be slowed, or jump again, in its first second on screen. One a
    /// few frames behind starts as if it had begun that much sooner.
    private func startInStep() {
        guard state == .ready, clock.isPlaying(), let item = player.currentItem,
              item.status == .readyToPlay else { return }
        let songTime = clock.position()
        guard songMoves(songTime) else {
            player.pause()
            watchForSound()
            return
        }
        let engine = timeMap.map { $0.videoTime(at: songTime) } ?? songTime
        let landed = player.currentTime()
        let rate = max(0.1, clock.rate())
        let wait = (landed.seconds - engine) / rate
        guard wait.isFinite, wait > -VideoSyncPolicy.seekDriftSeconds, wait < 1 else { return }
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        player.setRate(Float(rate), time: landed,
                       atHostTime: CMTimeAdd(host, CMTime(seconds: wait, preferredTimescale: 1_000_000)))
        heldUntil = CACurrentMediaTime() + max(0, wait) + 0.1
    }

    /// One seek onto the engine's position (through the time map), measured
    /// like any other seek so `seekLead` stays honest.
    private func seekToEngine(tolerance: Double) {
        guard player.currentItem != nil else { return }
        let songTime = clock.position()
        let engine = timeMap.map { $0.videoTime(at: songTime) } ?? songTime
        guard engine.isFinite else { return }
        isSeeking = true
        lastSeekAt = CACurrentMediaTime()
        lastSeekTarget = engine
        heldUntil = 0
        songRest = (songTime, lastSeekAt)
        let started = lastSeekAt
        // The song plays on while the seek lands; aim a little past where it
        // will be and wait there, rather than arrive late and jump again.
        let ahead = clock.isPlaying() ? (seekLead + Self.stepMargin) * max(0.1, clock.rate()) : 0
        let time = CMTime(seconds: max(0, engine + ahead), preferredTimescale: 600)
        let tol = CMTime(seconds: tolerance, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: tol, toleranceAfter: tol) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSeeking = false
                if finished {
                    let took = CACurrentMediaTime() - started
                    self.seekLead = min(2, max(0.05, self.seekLead * 0.5 + took * 0.5))
                }
                // An un-park held the state at .loading until this seek landed:
                // only now may the picture be shown and played. A seek another
                // one replaced shows nothing; the newer one releases the hold.
                if self.holdReadyForSeek, finished || self.lastSeekAt == started,
                   self.player.currentItem != nil {
                    self.holdReadyForSeek = false
                    self.state = .ready
                    self.updateDisplaySleep()
                }
                if finished { self.startInStep() }
                self.tick()
            }
        }
    }

    // MARK: - Display

    /// The display stays awake only while a picture is really shown and
    /// playing, as any video player does.
    private func updateDisplaySleep() {
        player.preventsDisplaySleepDuringVideoPlayback =
            pictureVisible && !awayFromSong && state == .ready && clock.isPlaying() && player.rate != 0
    }

    private func fail() {
        // A failed AVPlayerItem can retain its asset and resource-loader work
        // even though the surface has already fallen back to artwork.
        tearDownItem()
        state = .failed
        updateDisplaySleep()
    }

    private func startTimer() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        // Common mode keeps the clock running while a list is being scrolled.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func updateTimer() {
        guard state == .ready,
              let item = player.currentItem,
              item.status == .readyToPlay,
              clock.isPlaying()
        else {
            stopTimer()
            if !clock.isPlaying() { player.pause() }
            return
        }
        startTimer()
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tearDownItem() {
        let player = self.player
        forgetItem()
        player.pause()
        player.replaceCurrentItem(with: nil)
        updateDisplaySleep()
    }

    /// Lets go of the current item without touching it.
    private func forgetItem() {
        statusObservation = nil
        presentationObservation = nil
        holdReadyForSeek = false
        if let failedObserver {
            NotificationCenter.default.removeObserver(failedObserver)
        }
        failedObserver = nil
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
        stallObserver = nil
        heldUntil = 0
        // A parked item being torn down leaves no parking state behind.
        if let item = parkedItem, player.currentItem === item {
            parkedStatus = nil
            parkedItem = nil
            parkedLoader = nil
            parkedURL = nil
            parkedMap = nil
            parkedReady = false
        }
        stopTimer()
        loader = nil
        isSeeking = false
        lastSeekAt = 0
        playingHeight = nil
    }
}

@MainActor
extension VideoPlayback {
    func transportClockChanged() {
        controller.clockChanged()
    }
}
