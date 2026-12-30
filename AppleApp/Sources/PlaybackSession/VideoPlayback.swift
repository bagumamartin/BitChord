import AVFoundation
import AVKit
import Observation
import QuartzCore
import BitChordShared
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// App-wide owner of the O9 video side.
///
/// One muted `AVPlayer` feeds every visible surface, and a video-side request
/// exists only while **all** of these are true: the "Show Music Videos" switch
/// is on, at least one player surface is on screen, the app is active, and a
/// track with a videoId is playing. The picture starts the moment a qualifying
/// side is resolved — on a provisional time map — and the measured alignment
/// is applied when it lands, so a tap shows a moving picture in well under a
/// second instead of after a full search and alignment.
///
/// While the switch is off, nothing is prepared unless the player is open with
/// the Video button in reach. Then the current track's side is found (~1 s in:
/// cheap requests only), and for listeners who used the switch in the last 14
/// days, on unmetered networks, a paused item is held ready to play. Measuring
/// a video against the song costs real work, so it waits for the tap.
/// Prepared choices are kept for the current and the next track (two slots);
/// a tap that lands while warming is in flight joins that work.
@MainActor
@Observable
final class VideoPlayback: NSObject {
    static let shared = VideoPlayback()

    private(set) var side: ResolvedVideoSide?
    /// A music video is being found, fetched or lined up: the surface says so
    /// instead of leaving the toggle looking dead.
    private(set) var preparing = false
    let controller = VideoSideController(clock: VideoClock(position: { 0 }, isPlaying: { false }))

    private var gate = VideoSurfaceState()
    /// The song the picture side is working for.
    var trackedId: String? { gate.trackId }
    var hasShelfRequest: Bool { gate.autoVideoId != nil }
    @ObservationIgnored private var mountedId: String?
    @ObservationIgnored private var resolvedId: String?
    @ObservationIgnored private var retriedId: String?
    @ObservationIgnored private var resolveTask: Task<Void, Never>?
    @ObservationIgnored private var resolveToken = UUID()
    @ObservationIgnored private var lastGateLog: String?

    /// The credits of a track, as the hooks supply them.
    private typealias TrackInfo = (title: String, artist: String, seconds: Double, durationText: String?)

    /// A qualifying side and how it was found. `candidateId` is nil when the
    /// track's own upload is the music video (same file, same timeline);
    /// otherwise the picture is another upload and `map` is the provisional
    /// time map (a cached measurement, or nil for offset 0).
    private struct Pick {
        let side: ResolvedVideoSide
        let candidateId: String?
        let candidate: VideoVersion?
        let map: VideoVersionAlignment.Map?
        /// The candidates after the picked one, for today's fallbacks.
        let remaining: [VideoVersion]
    }

    /// The outcome of a pick search. `.none` is a completed search that found
    /// no qualifying music video — a verdict, remembered per track. `.failed`
    /// is a request error: not a verdict, never remembered, and never reported
    /// as "no music video".
    private enum PickResult {
        case pick(Pick)
        case none
        case failed
    }

    /// One prepared choice per track: the current and the next, two slots.
    private struct PreparedVideo {
        let pick: Pick
        /// The best map known: the measured one when confident, else the cache.
        let map: VideoVersionAlignment.Map?
        let saved: Date
    }
    @ObservationIgnored private var preparedAhead: [String: PreparedVideo] = [:]

    /// A completed empty search, remembered per track so the whole song is not
    /// searched again on every reconcile.
    @ObservationIgnored private var negativeAnswers = VideoNegativeCache()
    /// The track whose requests YouTube refused, and how often it was retried.
    @ObservationIgnored private var refusedId: String?
    @ObservationIgnored private var refusals = 0
    @ObservationIgnored private var refusalTask: Task<Void, Never>?
    private static let refusalDelays: [Double] = [20, 60, 120]
    /// A memory warning latches until the next track; low power mode and
    /// thermal state are read live in `warmingBlocked`.
    @ObservationIgnored private var memoryWarningLatched = false

    /// Shared, joinable work: a tap that lands while warming is in flight
    /// awaits these instead of restarting them. The token identifies the
    /// flight so a finished waiter cannot clear a newer flight's slot.
    private struct PickFlight {
        let token: UUID
        let task: Task<PickResult, Never>
    }
    @ObservationIgnored private var pickFlights: [String: PickFlight] = [:]
    /// A warming task and the token that identifies it, so a cancelled task
    /// cannot clear a newer task's slot when it eventually finishes.
    private struct WarmTask {
        let token: UUID
        let task: Task<Void, Never>
        /// Past its wait: what it has found and fetched is worth keeping.
        var underway = false
    }
    @ObservationIgnored private var warmTasks: [String: WarmTask] = [:]
    /// The track the controller's parked item was prepared for.
    @ObservationIgnored private var parkedFor: String?

    private override init() {
        let saved = UserDefaults.standard.object(forKey: Self.qualityKey) as? Int
        chosenQuality = saved
        super.init()
        // A parked item is released on memory warning, thermal state serious
        // or worse, and low power mode; warming stops with it.
        let center = NotificationCenter.default
        #if canImport(UIKit)
        memoryObserver = center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.memoryWarningLatched = true
                self?.releasePreparations()
            }
        }
        #elseif canImport(AppKit)
        // AppKit posts no memory-warning notification; the dispatch
        // memory-pressure source is the macOS signal.
        // A Mac with little memory warns often and copes; the waiting picture
        // goes, but the next one may still be found. Only a critical signal
        // stops that as well.
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self, weak pressure] in
            let critical = pressure?.data.contains(.critical) ?? false
            Task { @MainActor [weak self] in
                PlaybackDebugLog.shared.record("video: memory \(critical ? "critical" : "warning")")
                if critical { self?.memoryWarningLatched = true }
                self?.releasePreparations()
            }
        }
        pressure.activate()
        memoryPressureSource = pressure
        #endif
        thermalObserver = center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let state = ProcessInfo.processInfo.thermalState
                if state.rawValue >= ProcessInfo.ThermalState.serious.rawValue { self.releasePreparations() }
            }
        }
        powerObserver = center.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if ProcessInfo.processInfo.isLowPowerModeEnabled { self.releasePreparations() }
            }
        }
    }

    @ObservationIgnored private var memoryObserver: NSObjectProtocol?
    @ObservationIgnored private var memoryPressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored private var thermalObserver: NSObjectProtocol?
    @ObservationIgnored private var powerObserver: NSObjectProtocol?

    // Live HLS already carries synchronized picture and sound. Never seek
    // a separate VOD player against the broadcast's moving time window.
    private weak var livePlayer: AVPlayer?
    private var liveVideoId: String?

    func attachLive(_ player: AVPlayer, videoId: String) {
        stop()
        cancelWarmings()
        controller.releasePark()
        parkedFor = nil
        preparedAhead.removeAll()
        qualities = []
        liveVideoId = videoId
        livePlayer = player
        finishSourceResolution(videoId)
    }

    private var activeLivePlayer: AVPlayer? {
        guard liveVideoId == gate.trackId, livePlayer?.currentItem != nil else { return nil }
        return livePlayer
    }

    // ---- The picture that is going out ---------------------------------------

    /// The last track's picture, kept until the next one is up: still playing
    /// while a visual mix or a blend brings the next in, held on its last frame
    /// otherwise. The cover never steps in between two pictures.
    private(set) var outgoingDeck: VideoSideController.Deck?
    /// The mix has drawn its first frame over the card; until then the surfaces
    /// themselves keep showing the outgoing picture.
    private(set) var deckCovered = false
    /// The outgoing picture is what a surface shows now.
    var holdsDeck: Bool { outgoingDeck != nil && !deckCovered }
    @ObservationIgnored private var deckTimeout: Task<Void, Never>?
    /// The stages on screen able to draw a mix of pictures.
    @ObservationIgnored var mixStages = 0

    /// The picture is switched on and allowed for this track.
    var switchedOn: Bool { gate.canRequest && networkAllowed }
    /// The listener wants pictures, whether or not this track can have one: a
    /// file of their own never does, and is still mixed into and out of.
    var pictureWanted: Bool { switchedOn || (gate.enabled && networkAllowed) }
    /// A picture for this track may still come.
    var expectsPicture: Bool { showsVideo || isLoading || (gate.awaitingSource && switchedOn) }
    /// The mix ended on this track's cover while its video was still being
    /// looked for: the cover stays until the video is ready to be shown.
    private var settledOnCover = false
    func settleOnCover() { if !showsVideo { settledOnCover = true } }
    /// The listener asked for this track's video by hand, so they are told when
    /// there is none. A song that merely came up next says nothing.
    @ObservationIgnored private var asked = false

    private func handOffPicture() {
        guard showsVideo, activeLivePlayer == nil, gate.active || pictureInPictureActive else { return }
        endOutgoingDeck()
        guard let deck = controller.handOff(share: pictureShare) else { return }
        let mixing = hooks?.mixing() == true
        let drawn = mixing && (mixStages > 0 || pictureInPictureActive) && VisualMixCoordinator.available
        if !mixing { deck.player.pause() }
        outgoingDeck = deck
        PlaybackDebugLog.shared.record("video: holding the outgoing picture (mixing=\(mixing) drawn=\(drawn))", about: gate.trackId)
        deckTimeout = Task { [weak self] in
            let started = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self else { return }
                let waited = ContinuousClock.now - started
                if self.deckCovered {
                    // The mix ends it; this only makes sure something does.
                    if waited > .seconds(45) { self.endOutgoingDeck(); return }
                    continue
                }
                // A mix about to be drawn gets a moment to take the picture over.
                if drawn, waited < .seconds(1.5) { continue }
                // The next picture is up, there is none, or it is taking too long.
                if self.showsVideo || (waited > .milliseconds(500) && !self.isLoading) || waited > .seconds(mixing ? 9 : 4) {
                    self.endOutgoingDeck()
                    return
                }
            }
        }
    }

    /// Switched off: the last frame stays up, so the cover can grow out of it
    /// instead of out of nothing.
    private func letPictureGo() {
        guard showsVideo, activeLivePlayer == nil, drawnLarge,
              let deck = controller.handOff(share: pictureShare) else { return }
        deck.player.pause()
        outgoingDeck = deck
        deckTimeout = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            self?.endOutgoingDeck()
        }
    }

    func coverOutgoingDeck() {
        if outgoingDeck != nil { deckCovered = true }
    }

    func endOutgoingDeck() {
        deckTimeout?.cancel()
        deckTimeout = nil
        guard let deck = outgoingDeck else { return }
        outgoingDeck = nil
        deckCovered = false
        // The surfaces fade it out; release the second 1080p AVPlayer promptly
        // once the crossfade clears so two video decoders do not stack RAM.
        deck.player.pause()
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            deck.stop()
        }
    }

    // ---- The bars inside the picture -----------------------------------------

    /// How much of the frame's height is picture; 1 without bars.
    private(set) var pictureShare = 1.0
    @ObservationIgnored private let barFinder = VideoBarFinder()
    @ObservationIgnored private var barsFor: String?
    /// The YouTube video the picture comes from, and its frame's shape, from
    /// the moment it is chosen: its place takes its size before it is shown.
    @ObservationIgnored private var shapeVideoId: String?
    private var expectedAspect: Double?

    /// Gives the picture's place its final shape. Waits briefly for the stills;
    /// a slow answer updates asynchronously rather than holding back playback.
    private func takeShape(of pick: Pick, for id: String) async {
        let videoId = pick.candidateId ?? id
        guard let aspect = pick.side.aspectRatio, shapeVideoId != videoId else { return }
        if VideoBarFinder.share(of: videoId) == nil {
            Task { [weak self] in
                guard let share = await VideoBarFinder.look(at: videoId, aspect: aspect) else { return }
                guard let self, self.mountedId == id, self.shapeVideoId == videoId else { return }
                if self.pictureShare != share { self.pictureShare = share }
            }
            let deadline = ContinuousClock.now + .milliseconds(150)
            while VideoBarFinder.share(of: videoId) == nil, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        guard !Task.isCancelled, mountedId == id else { return }
        shapeVideoId = videoId
        expectedAspect = aspect
        let share = VideoBarFinder.share(of: videoId) ?? 1
        if pictureShare != share { pictureShare = share }
        PlaybackDebugLog.shared.record(
            "video: picture is \(Int((share * 100).rounded()))% of the frame's height, known before it shows", about: id
        )
    }

    /// Called when a picture becomes ready.
    func findBars() {
        guard let side, let item = controller.player.currentItem, barsFor != side.url else { return }
        barsFor = side.url
        let videoId = shapeVideoId ?? gate.trackId ?? ""
        let known = VideoBarFinder.share(of: videoId) ?? 1
        if pictureShare != known { pictureShare = known }
        barFinder.start(item: item, player: controller.player, key: videoId) { [weak self] share in
            guard let self, self.barsFor == side.url else { return }
            self.pictureShare = share
            PlaybackDebugLog.shared.record("video: picture fills \(Int((share * 100).rounded()))% of the frame's height", about: self.gate.trackId)
        }
    }

    private func forgetBars() {
        barsFor = nil
        barFinder.stop()
        shapeVideoId = nil
        if expectedAspect != nil { expectedAspect = nil }
        if pictureShare != 1 { pictureShare = 1 }
    }

    // ---- How large the picture is drawn --------------------------------------

    @ObservationIgnored private var cards = 0
    @ObservationIgnored private var theaters = 0
    /// A large surface is drawing the picture; the thumbnails stand down.
    private(set) var drawnLarge = false
    /// The large picture is on its way to or from a thumbnail, which has to
    /// have the picture up by the time it arrives.
    var sharesPicture = false
    /// The player's card has a real frame up.
    @ObservationIgnored var cardShowsPicture = false

    func largePicture(theater: Bool, shown: Bool) {
        if theater { theaters = max(0, theaters + (shown ? 1 : -1)) }
        else { cards = max(0, cards + (shown ? 1 : -1)) }
        syncPictureSize()
    }

    /// A large surface laid the picture out at this height, in points.
    func pictureDrawn(height: CGFloat) {
        let pixels = Int((height * PlatformScale.current).rounded())
        guard pixels >= 100 else { return }
        controller.drawnPixels = pixels
    }

    private func syncPictureSize() {
        let large = cards + theaters > 0
        if drawnLarge != large { drawnLarge = large }
        controller.pictureSize = theaters > 0 ? .full
            : (cards > 0 || pictureInPictureActive ? .card : .small)
    }

    var player: AVPlayer {
        activeLivePlayer ?? controller.player
    }
    var state: VideoSideController.State { controller.state }
    /// Whether a surface should draw the picture instead of the artwork.
    var showsVideo: Bool { activeLivePlayer != nil ? gate.canRequest && networkAllowed : side != nil && controller.state == .ready && !controller.awayFromSong }
    /// The picture owns the artwork's place: from the tap, while it loads, and
    /// while it shows. False once there is nothing to show.
    var presents: Bool { holdsDeck || showsVideo || (isLoading && !settledOnCover && gate.canRequest && networkAllowed) }
    /// The frame on the layer belongs on screen. While loading it may be an
    /// old one, from where a prepared picture was waiting.
    var frameIsCurrent: Bool { showsVideo }
    /// The picture's own shape; 16:9 until it is known.
    var aspectRatio: Double {
        if holdsDeck, let outgoingDeck { return outgoingDeck.aspect }
        return side?.aspectRatio ?? expectedAspect ?? 16.0 / 9.0
    }
    /// This song's picture alone, whatever is still held over it.
    var ownAspect: Double { side?.aspectRatio ?? expectedAspect ?? 16.0 / 9.0 }
    /// The share of the frame that is picture, for whichever picture is shown.
    var shownShare: Double {
        if holdsDeck, let outgoingDeck { return outgoingDeck.share }
        return pictureShare
    }
    /// Heights the listener can pick, tallest first. Empty: no choice to offer.
    private(set) var qualities: [Int] = []
    /// The listener's pick, held for the videos that follow; nil is automatic.
    private(set) var chosenQuality: Int?
    /// The height on screen now, once known.
    var playingHeight: Int? { activeLivePlayer != nil ? nil : controller.playingHeight }
    /// Holds the picture at `height` from now on, or lets it choose with nil.
    /// Persisted, applied to the videos that follow, and switched now at the
    /// current position.
    func chooseQuality(_ height: Int?) {
        guard chosenQuality != height else { return }
        chosenQuality = height
        if let height {
            UserDefaults.standard.set(height, forKey: Self.qualityKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.qualityKey)
        }
        updateHeightCap()
        if side != nil { controller.reload() }
    }

    /// Until the picture is on screen, not just until it is chosen: the
    /// player can still be filling its buffer after the map is ready.
    var isLoading: Bool { preparing || (side != nil && controller.state == .loading) }
    /// A short answer when the toggle found nothing, so it does not look dead.
    private(set) var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    private(set) var pictureInPictureActive = false
    @ObservationIgnored private var networkAllowed = true

    private func say(_ text: String?) {
        noticeTask?.cancel()
        notice = text
        guard text != nil else { return }
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    /// What the picture needs from the player beyond its clock: the playing
    /// song's credits and length, to find its music video. Nothing here can
    /// touch the audio: the picture follows the song, never the reverse.
    struct PlayerHooks {
        var track: () -> (title: String, artist: String, seconds: Double, durationText: String?)?
        /// An Automix blend is sounding.
        var mixing: () -> Bool = { false }
        var next: () -> (videoId: String, title: String, artist: String, seconds: Double, durationText: String?)? = { nil }
    }

    @ObservationIgnored private var hooks: PlayerHooks?

    /// The clock is the audio player's; every surface passes the same closures
    /// because there is exactly one audio player.
    func configure(clock: VideoClock, hooks: PlayerHooks) {
        controller.setClock(clock)
        self.hooks = hooks
        updateHeightCap()
    }

    func setEnabled(_ on: Bool) {
        guard gate.enabled != on else { return }
        PlaybackDebugLog.shared.record("video: switch \(on ? "on" : "off")", about: gate.trackId)
        gate.setEnabled(on)
        asked = on
        settledOnCover = false
        if on { RuntimeDefaults.store.set(Date().timeIntervalSince1970, forKey: Self.lastUsedKey) }
        if !on {
            endOutgoingDeck()
            if pictureInPictureActive { pictureInPicture.stop() } else { letPictureGo() }
        }
        reconcile()
        explainIfBlocked()
    }

    /// Says why a picture that was asked for is not coming. The button lights
    /// up either way, so without this a video held back by the data setting
    /// looks like one that does not work.
    private func explainIfBlocked() {
        guard !networkAllowed, gate.enabled || gate.autoVideoId != nil else { return }
        // The picture floating over other apps is not cut off by the network.
        guard !pictureInPictureActive else { return }
        if NetworkQuality.shared.constrained {
            ToastCenter.shared.show(String(localized: "Music videos are paused while Low Data Mode is on."), kind: .info)
            return
        }
        #if os(iOS)
        let message = String(localized: "Music videos are off on cellular to save data.")
        #else
        let message = String(localized: "Music videos are off on a hotspot to save data.")
        #endif
        ToastCenter.shared.show(message, kind: .info, action: .init(title: String(localized: "Turn On")) { [weak self] in
            PlatformSettings.shared.putBoolean(key: "video_over_cellular", value: true)
            self?.refreshNetworkPolicy()
        })
    }


    /// The full player opened or closed.
    func setPlayerOpen(_ open: Bool) {
        if open { gate.playerOpened() } else { gate.playerClosed() }
        reconcile()
    }

    func setSurfaceVisible(_ visible: Bool, videoId: String?) {
        if visible {
            gate.surfaceAppeared(videoId: videoId)
        } else {
            gate.surfaceDisappeared()
        }
        reconcile()
    }

    func setTrack(_ videoId: String?) {
        let changed = gate.trackId != videoId
        let clearsAuto = videoId != gate.autoVideoId && (videoId != nil || gate.trackId == gate.autoVideoId)
        guard changed || clearsAuto else { return }
        if changed {
            handOffPicture()
            forgetBars()
            settledOnCover = false
            asked = asked && (gate.trackId == nil || videoId == gate.autoVideoId)
            // A track change releases the parked item and stops every download
            // the old track's work started. A memory warning stops warming only
            // until then; the next track may warm again.
            controller.releasePark()
            parkedFor = nil
            memoryWarningLatched = false
        }
        gate.setTrack(videoId)
        if changed { cancelWarmings() }
        reconcile()
    }

    /// A one-shot video request from a dedicated VIDEO shelf card tap. Shows
    /// the picture for this track even when the global "Show Music Videos"
    /// switch is off, without changing that preference. The request clears
    /// itself when a different track starts or the switch is turned off.
    func requestAutoVideo(for videoId: String?) {
        PlaybackDebugLog.shared.record("video: one-shot shelf request for \(videoId ?? "nil")", about: videoId)
        gate.requestAutoVideo(videoId)
        asked = videoId != nil
        // No surface may have been up to keep this current.
        refreshNetworkPolicy(explaining: false)
        reconcile()
        explainIfBlocked()
    }

    /// Scene phase only. A surface leaving or arriving never writes this.
    func setActive(_ active: Bool) {
        guard gate.active != active else { return }
        gate.setActive(active)
        // Background: the parked item is released and warming stops.
        if !active {
            if !pictureInPictureActive { endOutgoingDeck() }
            controller.releasePark()
            parkedFor = nil
        }
        reconcile()
    }

    /// `explaining` is false where the caller does it, so it is said once.
    func refreshNetworkPolicy(explaining: Bool = true) {
        let allowed = !NetworkQuality.shared.constrained && (
            !NetworkQuality.shared.metered ||
            PlatformSettings.shared.getBoolean(key: "video_over_cellular", default: false)
        )
        let allowedChanged = networkAllowed != allowed
        if allowedChanged { networkAllowed = allowed }
        let capBefore = controller.heightCap
        // The metered cap is read once per load and when it changes; a change
        // while a picture shows applies from the next load.
        updateHeightCap()
        if NetworkQuality.shared.metered {
            controller.releasePark()
            parkedFor = nil
        }
        // An open Picture in Picture window goes on with the covers.
        if !allowed {
            controller.releasePark()
            parkedFor = nil
        }
        if allowedChanged || controller.heightCap != capBefore {
            reconcile()
        }
        // Left Wi-Fi with a picture up.
        if explaining, allowedChanged, !allowed, gate.canRequest { explainIfBlocked() }
    }

    /// The most the automatic choice may open at: the listener's pick when
    /// they made one, else 480p on a metered network, else uncapped.
    private var effectiveHeightCap: Int? {
        chosenQuality ?? (NetworkQuality.shared.metered ? 480 : nil)
    }

    private func updateHeightCap() {
        controller.heightCap = effectiveHeightCap
        // A height the listener chose leads the master playlist; only
        // Automatic starts small and climbs.
        controller.heldHeight = chosenQuality
    }

    /// Whether a surface would draw the picture once it is ready; the
    /// controller keeps the display awake only while it really is.
    private func syncPictureVisible() {
        controller.pictureVisible = networkAllowed && gate.canRequest && side != nil
    }

    var pictureInPictureSupported: Bool {
        #if os(macOS)
        true
        #else
        AVPictureInPictureController.isPictureInPictureSupported()
        #endif
    }

    var canStartPictureInPicture: Bool {
        // A parked item must not become visible through PiP while the switch
        // is off: the gate decides, not the mere presence of a loaded item.
        pictureInPictureSupported && showsVideo && !pictureInPictureActive
    }

    /// Where the picture is drawn large, for the window to open from and
    /// return to.
    @ObservationIgnored private(set) weak var pictureAnchor: PlatformView?
    func anchorPicture(to view: PlatformView) { pictureAnchor = view }

    @ObservationIgnored private lazy var pictureInPicture = PictureInPictureStage(hooks: .init(
        started: { [weak self] in self?.didStartPictureInPicture() },
        stopped: { [weak self] in self?.didStopPictureInPicture() },
        failed: { [weak self] message in
            PlaybackDebugLog.shared.record("video: PiP failed to start: \(message)", about: self?.gate.trackId)
        },
        restore: { [weak self] in await self?.showPlayerForReturn() }
    ))
    /// The full-screen player opened the window, so that is what it returns to.
    @ObservationIgnored private var returnsToTheater = false

    func startPictureInPicture() {
        guard canStartPictureInPicture else { return }
        returnsToTheater = VideoTheaterHost.shared.presented
        pictureInPicture.start(from: pictureAnchor, aspect: side.map { _ in aspectRatio / shownShare } ?? 16.0 / 9)
    }

    /// Brings the picture back into the app, as the window's own button does.
    func returnFromPictureInPicture() {
        guard pictureInPictureActive else { return }
        Task {
            await showPlayerForReturn()
            pictureInPicture.stop()
        }
    }

    private func didStartPictureInPicture() {
        pictureInPictureActive = true
        controller.keepsPlayingInBackground = true
        endOutgoingDeck()
        VideoTheaterHost.shared.close()
        syncPictureSize()
        gate.setPictureInPictureActive(true)
        reconcile()
    }

    private func didStopPictureInPicture() {
        pictureInPictureActive = false
        controller.keepsPlayingInBackground = false
        endOutgoingDeck()
        syncPictureSize()
        gate.setPictureInPictureActive(false)
        reconcile()
    }

    /// The player has to be on screen before the window shrinks back into it.
    private func showPlayerForReturn() async {
        #if os(macOS)
        NSApp.activate()
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains(MacMainWindow.sceneID) == true }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let link = URL(string: "bitchord://open-player") {
            NSWorkspace.shared.open(link)
        }
        #endif
        let app = AppServices.shared.appModel
        let wasOpen = app.nowPlayingPresented
        app.settingsPresented = false
        app.nowPlayingPresented = true
        if returnsToTheater { VideoTheaterHost.shared.open(origin: .card) }
        returnsToTheater = false
        try? await Task.sleep(for: .milliseconds(wasOpen ? 60 : 450))
    }

    /// A surface asked to show a track: resolve only the one it needs, and only
    /// once. A nil side (an art track) or a failure is remembered for this
    /// track, so a body pass cannot turn into a request loop.
    func beginSourceResolution(_ id: String?) {
        gate.resolvingId = id
        if gate.awaitingSource { stop() }
    }

    func finishSourceResolution(_ id: String?) {
        guard let id, gate.resolvingId == id else { return }
        gate.resolvingId = nil
        if gate.trackId == id { reconcile() }
    }

    private func reconcile() {
        if gate.awaitingSource {
            stop()
            cancelWarmings()
            controller.releasePark()
            parkedFor = nil
            return
        }
        if activeLivePlayer != nil { return }
        updateHeightCap()
        if gate.enabled {
            let state = "surfaces=\(gate.surfaces) active=\(gate.active) track=\(gate.trackId ?? "none") mounted=\(mountedId ?? "none")"
            if state != lastGateLog {
                lastGateLog = state
                PlaybackDebugLog.shared.record("video gate: \(state)", about: gate.trackId)
            }
        }
        guard networkAllowed, gate.canRequest, let id = gate.trackId else {
            stop()
            // Only do lightweight metadata/index warm while video is off if the
            // user explicitly enabled "Preload Videos for Instant Toggle" on
            // Wi-Fi with the player open (never on cellular, background, or
            // Battery Saver). Otherwise zero video network/CPU work occurs.
            let preloadWanted = PlatformSettings.shared.getBoolean(key: "preload_videos_for_toggle", default: false)
            if preloadWanted && networkAllowed && !NetworkQuality.shared.metered && gate.canWarmWhenPreloading {
                warmWhileOff()
            } else {
                cancelWarmings(all: true)
                controller.releasePark()
                parkedFor = nil
            }
            return
        }
        // The switch is on: the tap path owns the current track. Warming for
        // it stops, unless it is under way: the tap joins its search and its
        // alignment, and stopping it would only start the same work again.
        if let warm = warmTasks[id], !warm.underway { warm.task.cancel(); warmTasks[id] = nil }
        syncPictureVisible()
        if mountedId == id, resolvedId == id { return }
        if mountedId == id, resolveTask != nil { return }
        start(id)
    }

    // MARK: - The tap path

    private func start(_ id: String, forceRefresh: Bool = false) {
        if mountedId != id { retriedId = nil }
        if forceRefresh {
            controller.releasePark()
            parkedFor = nil
        }
        resolveTask?.cancel()
        resolveTask = nil
        mountedId = id
        resolvedId = nil
        side = nil
        qualities = []
        preparing = true
        say(nil)
        controller.detach()
        syncPictureVisible()
        let mark = CACurrentMediaTime()
        controller.beginStart(mark: mark)
        updateHeightCap()

        if !forceRefresh, let prepared = preparedAhead.removeValue(forKey: id),
           Date().timeIntervalSince(prepared.saved) < Self.preparedLifetime {
            PlaybackDebugLog.shared.record("video: using the prepared video choice", about: id)
            let pick = Pick(side: prepared.pick.side, candidateId: prepared.pick.candidateId,
                            candidate: prepared.pick.candidate, map: prepared.map,
                            remaining: prepared.pick.remaining)
            startResolving(id: id, track: hooks?.track(), mark: mark, forceRefresh: false, prepared: pick)
            return
        }

        // A completed search already answered no for this track: answer the tap
        // from the memory at once instead of searching the whole song again.
        if !forceRefresh, negativeAnswers.contains(id, at: Date()) {
            PlaybackDebugLog.shared.record("video: remembering no music video for this song", about: id)
            finishEmpty(id: id, notice: String(localized: "No music video for this song"))
            return
        }

        let requestedTrack = hooks?.track()
        PlaybackDebugLog.shared.record(
            "video: resolving song=\(requestedTrack?.title ?? id) artist=\(requestedTrack?.artist ?? "") (forceRefresh=\(forceRefresh))",
            about: id
        )
        startResolving(id: id, track: requestedTrack, mark: mark, forceRefresh: forceRefresh, prepared: nil)
    }

    private func startResolving(id: String, track: TrackInfo?, mark: CFTimeInterval,
                               forceRefresh: Bool, prepared: Pick?) {
        let token = UUID()
        resolveToken = token
        resolveTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.resolveToken == token { self.resolveTask = nil } }
            await self.resolveBody(id: id, track: track, mark: mark, forceRefresh: forceRefresh, prepared: prepared)
        }
    }

    /// Fetches the index of the rendition the picture will open at, so it does
    /// not wait for it once it is lined up.
    private func warmStart(of side: ResolvedVideoSide) {
        updateHeightCap()
        guard let rendition = controller.startRendition(of: side), let url = URL(string: rendition.url) else { return }
        Task(priority: .utility) { _ = try? await VideoIndexCache.shared.index(source: url, headers: side.headers) }
    }

    /// Resolves the pick (joining any warming already in flight), lines it up
    /// with the song when an earlier play has not, and publishes it. The
    /// fallbacks run when the two do not line up.
    private func resolveBody(id: String, track: TrackInfo?, mark: CFTimeInterval,
                             forceRefresh: Bool, prepared: Pick?) async {
        let result: PickResult
        if let prepared {
            result = .pick(prepared)
        } else {
            result = await pick(for: id, track: track, forceRefresh: forceRefresh)
        }
        guard !Task.isCancelled, mountedId == id, gate.canRequest else { return }
        switch result {
        case .pick(var resolved):
            let found = resolved
            let shaped = Task { await takeShape(of: found, for: id) }
            // Shown before it is known where the song falls in it, the picture
            // was the wrong one for a few seconds and then jumped. It waits,
            // while pre-warming a hidden paused AVPlayerItem in parallel so
            // AVFoundation + VideoToolbox + init/first segment are ready the
            // instant alignment lands (~700-1200 ms saved on cold starts).
            if let candidateId = resolved.candidateId, resolved.map == nil {
                warmStart(of: resolved.side)
                if parkedFor != id, controller.state == .idle {
                    controller.park(resolved.side, timeMap: nil)
                    parkedFor = id
                }
                let map = await VideoVersionAlignment.shared.map(
                    songId: id, videoId: candidateId,
                    paired: resolved.candidate?.isPairing == true, urgent: true,
                    videoAudioUrl: resolved.side.alignmentAudioUrl
                )
                guard !Task.isCancelled, mountedId == id, gate.canRequest else {
                    if parkedFor == id { controller.releasePark(); parkedFor = nil }
                    return
                }
                guard let map, map.confident else {
                    if parkedFor == id { controller.releasePark(); parkedFor = nil }
                    await fallbacks(id: id, pick: resolved, ruledOut: map != nil)
                    return
                }
                resolved = Pick(side: resolved.side, candidateId: candidateId, candidate: resolved.candidate,
                                map: map, remaining: resolved.remaining)
            }
            // An earlier play found this video to be another recording.
            if let map = resolved.map, !map.confident {
                if parkedFor == id { controller.releasePark(); parkedFor = nil }
                await fallbacks(id: id, pick: resolved, ruledOut: true)
                return
            }
            await shaped.value
            guard !Task.isCancelled, mountedId == id, gate.canRequest else { return }
            publish(pick: resolved, id: id, mark: mark)
            guard let candidateId = resolved.candidateId else {
                // The upload is itself the music video: same file, same
                // timeline, nothing to align.
                prepareAhead()
                return
            }
            if let map = resolved.map {
                PlaybackDebugLog.shared.record("video: picture of \(candidateId) aligned: \(map.summary)", about: id)
            }
            prepareAhead()
        case .none:
            // A completed search with no qualifying video: remember the verdict
            // so the whole song is not searched again, and answer with the notice.
            negativeAnswers.remember(id, at: Date())
            PlaybackDebugLog.shared.record("video: no music video for this song", about: id)
            finishEmpty(id: id, notice: String(localized: "No music video for this song"))
        case .failed:
            // A request failed: not a verdict — never remembered, and never
            // reported as "no music video for this song".
            PlaybackDebugLog.shared.record("video: resolve failed for \(id)", about: id)
            finishEmpty(id: id, notice: String(localized: "The music video couldn’t be loaded"))
            retryLater(id)
        }
    }

    /// A refused request is often over within a minute or two, so the song
    /// asks again on its own while it plays, further apart each time.
    private func retryLater(_ id: String) {
        if refusedId != id { refusedId = id; refusals = 0 }
        guard refusals < Self.refusalDelays.count else { return }
        let delay = Self.refusalDelays[refusals]
        refusals += 1
        refusalTask?.cancel()
        refusalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.mountedId == id, self.gate.trackId == id,
                  self.gate.canRequest, self.side == nil, self.resolveTask == nil else { return }
            self.start(id)
        }
    }

    /// Clears the picture state for a track with no playable side and says why.
    private func finishEmpty(id: String, notice: String) {
        preparing = false
        resolvedId = id
        side = nil
        qualities = []
        controller.detach()
        syncPictureVisible()
        if asked { say(notice) }
        prepareAhead()
    }

    /// Publishes the side and starts the picture on its map. A parked item
    /// prepared for this track is adopted instead of loading.
    private func publish(pick: Pick, id: String, mark: CFTimeInterval) {
        preparing = false
        resolvedId = id
        side = pick.side
        qualities = pick.side.qualityHeights
        PlaybackDebugLog.shared.record(String(
            format: "video start: side known in %.0f ms", (CACurrentMediaTime() - mark) * 1000
        ), about: id)
        if parkedFor == id {
            parkedFor = nil
            if !controller.unpark(as: pick.side, timeMap: pick.map) {
                controller.releasePark()
                controller.attach(pick.side, timeMap: pick.map)
            }
        } else {
            controller.attach(pick.side, timeMap: pick.map)
        }
        syncPictureVisible()
    }

    /// For when the pick does not line up with the song: the next candidates,
    /// each aligned before it is shown, and then the cover.
    private func fallbacks(id: String, pick: Pick, ruledOut first: Bool) async {
        controller.detach()
        side = nil
        qualities = []
        preparing = true
        syncPictureVisible()
        let next = await nextLinedUp(id: id, track: hooks?.track(), after: pick, urgent: true) { [weak self] in
            self?.mountedId == id && self?.gate.canRequest == true
        }
        guard !Task.isCancelled, mountedId == id, gate.canRequest else { return }
        if let found = next.pick, let map = found.map {
            PlaybackDebugLog.shared.record("video: picture of \(found.candidateId ?? id) aligned: \(map.summary)", about: id)
            shapeVideoId = nil
            await takeShape(of: found, for: id)
            guard !Task.isCancelled, mountedId == id, gate.canRequest else { return }
            preparing = false
            resolvedId = id
            side = found.side
            qualities = found.side.qualityHeights
            controller.attach(found.side, timeMap: map)
            syncPictureVisible()
            prepareAhead()
            return
        }
        // Every video found is another recording: a remix, a live take, a
        // re-edit. The song plays on under its cover; putting the video's own
        // audio in its place would cut off what is being listened to.
        if first && next.ruledOut { negativeAnswers.remember(id, at: Date()) }
        PlaybackDebugLog.shared.record("video: no video lines up with this song; its cover stays", about: id)
        finishEmpty(id: id, notice: String(localized: "No music video for this song"))
    }

    /// The first candidate after `pick` that carries the song's recording.
    /// YouTube Music's own pairing is one video, and now and then another
    /// edit; the search is asked for more before giving up. `ruledOut` is
    /// false when a request failed on the way: that is no verdict.
    private func nextLinedUp(id: String, track: TrackInfo?, after pick: Pick, urgent: Bool,
                             wanted: () -> Bool) async -> (pick: Pick?, ruledOut: Bool) {
        var ruledOut = true
        var tried = Set([pick.candidateId].compactMap { $0 })
        var waiting = pick.remaining
        var mayAsk = pick.candidate?.isPairing == true
        while !Task.isCancelled, wanted() {
            if waiting.isEmpty {
                guard mayAsk, let track else { break }
                mayAsk = false
                guard let more = await Self.findVideoVersions(videoId: id, track: track, beyondCounterpart: true) else {
                    return (nil, false)
                }
                waiting = more.filter { !tried.contains($0.videoId) }
                if waiting.isEmpty { break }
            }
            let candidate = waiting.removeFirst()
            guard tried.insert(candidate.videoId).inserted else { continue }
            guard let videoSide = try? await InnertubeStreamResolver.shared.resolveVideo(videoId: candidate.videoId) else {
                ruledOut = false
                continue
            }
            guard !Task.isCancelled, wanted() else { return (nil, false) }
            guard candidate.qualifies(videoSide) else { continue }
            PlaybackDebugLog.shared.record(
                "video: aligning with \(candidate.videoId) (\(candidate.type ?? "untyped"), \(candidate.durationText ?? "?"), source=\(candidate.source ?? "search"))",
                about: id
            )
            guard let map = await VideoVersionAlignment.shared.map(
                songId: id, videoId: candidate.videoId,
                paired: candidate.isPairing, urgent: urgent,
                videoAudioUrl: videoSide.alignmentAudioUrl
            ) else {
                ruledOut = false
                continue
            }
            if map.confident {
                return (Pick(side: videoSide, candidateId: candidate.videoId, candidate: candidate,
                             map: map, remaining: waiting), true)
            }
        }
        return (nil, ruledOut && !Task.isCancelled && wanted())
    }

    /// The picture failed (usually an expired signed URL): ask once more,
    /// bypassing the shared cache, then let the artwork stay.
    func videoFailed() {
        PlaybackDebugLog.shared.record("video: the player failed", about: gate.trackId)
        guard gate.canRequest, let id = gate.trackId,
              mountedId == id, resolvedId == id else { return }
        guard retriedId != id else {
            if asked { say(String(localized: "The music video couldn’t be loaded")) }
            return
        }
        retriedId = id
        start(id, forceRefresh: true)
    }

    // MARK: - The shared pick

    /// The first qualifying side for a track, joining any identical work already
    /// in flight: several surfaces, a warming and a tap must never resolve the
    /// same track twice.
    private func pick(for id: String, track: TrackInfo?, forceRefresh: Bool = false) async -> PickResult {
        if forceRefresh {
            pickFlights[id]?.task.cancel()
            pickFlights[id] = nil
        } else if let flight = pickFlights[id] {
            return await flight.task.value
        }
        let token = UUID()
        let task = Task<PickResult, Never> { [weak self] in
            await self?.runPick(id: id, track: track, forceRefresh: forceRefresh) ?? .failed
        }
        pickFlights[id] = PickFlight(token: token, task: task)
        let result = await task.value
        if pickFlights[id]?.token == token { pickFlights[id] = nil }
        return result
    }

    /// Own side first; when it is an art track, the search's candidates in
    /// order. Both `resolveVideo(id)` and the initial `findVideoVersions` run
    /// concurrently so art tracks (the majority of songs) do not pay two serial
    /// network round-trips before fetching the music video's renditions.
    private func runPick(id: String, track: TrackInfo?, forceRefresh: Bool) async -> PickResult {
        var sawFailure = false
        // Launch counterpart/search lookup concurrently via an unstructured Task
        // so that if `own` already qualifies as a music video we return at once
        // without waiting on `withCheckedContinuation`, while art tracks (most
        // songs) overlap both network round-trips.
        let candidatesTask: Task<[VideoVersion]?, Never>? = track.map { track in
            Task { await Self.findVideoVersions(videoId: id, track: track, beyondCounterpart: false) }
        }
        defer { candidatesTask?.cancel() }
        do {
            let own = try await InnertubeStreamResolver.shared.resolveVideo(videoId: id, forceRefresh: forceRefresh)
            if own.hasVideoURL {
                let qualifies = own.isAuthoritativeMusicVideo
                    ? own.qualifiesAsCounterpartVideo()
                    : own.qualifiesAsSearchVideo(isOfficialMusicVideo: false)
                if qualifies {
                    PlaybackDebugLog.shared.record("video: attaching the picture", about: id)
                    return .pick(Pick(side: own, candidateId: nil, candidate: nil, map: nil, remaining: []))
                }
            }
        } catch {
            guard !Task.isCancelled else { return .failed }
            sawFailure = true
        }
        guard !Task.isCancelled else { return .failed }
        guard let track else { return sawFailure ? .failed : .none }
        var beyond = false
        while true {
            let candidates: [VideoVersion]?
            if !beyond, let candidatesTask {
                candidates = await candidatesTask.value
            } else {
                candidates = await Self.findVideoVersions(videoId: id, track: track, beyondCounterpart: true)
            }
            guard let candidates else { return .failed }
            guard !Task.isCancelled else { return .failed }
            for (index, candidate) in candidates.enumerated() {
                let videoSide: ResolvedVideoSide
                do {
                    videoSide = try await InnertubeStreamResolver.shared.resolveVideo(
                        videoId: candidate.videoId, forceRefresh: forceRefresh
                    )
                } catch {
                    guard !Task.isCancelled else { return .failed }
                    PlaybackDebugLog.shared.record("video: \(candidate.videoId) was refused: \(error)", about: id)
                    sawFailure = true
                    continue
                }
                guard !Task.isCancelled else { return .failed }
                guard candidate.qualifies(videoSide) else {
                    PlaybackDebugLog.shared.record(
                        "video: \(candidate.videoId) (\(candidate.type ?? "untyped"), source=\(candidate.source ?? "search")) is not moving picture (AVC/MP4=\(videoSide.isAVCInMP4), \(videoSide.kbpsPerMegapixel.map { String(format: "%.0f", $0) } ?? "?") kbps/MP); next",
                        about: id
                    )
                    continue
                }
                // A measurement an earlier play saved, if any.
                let map = await VideoVersionAlignment.shared.cachedMap(songId: id, videoId: candidate.videoId)
                return .pick(Pick(side: videoSide, candidateId: candidate.videoId, candidate: candidate,
                                  map: map, remaining: Array(candidates.dropFirst(index + 1))))
            }
            // The official pairing has no usable picture: the search may.
            guard !beyond, candidates.first?.isPairing == true else { break }
            beyond = true
        }
        return sawFailure ? .failed : .none
    }

    // MARK: - Warming while the switch is off

    /// Listeners who used the switch in the last two weeks get the parked item;
    /// everyone else pays only for the cheap requests.
    private static var recentSwitchUser: Bool {
        let stored = RuntimeDefaults.store.double(forKey: Self.lastUsedKey)
        let lastUsed = stored > 0 ? stored : UserDefaults.standard.double(forKey: Self.lastUsedKey)
        return lastUsed > 0 && Date().timeIntervalSince1970 - lastUsed < 14 * 24 * 3600
    }

    /// While the switch is off and the user opted into "Preload Videos for
    /// Instant Toggle", wait 3 s (so skips cost nothing) and warm only the
    /// current track's metadata + start segment index — heavy audio alignment
    /// and next-track video lookup wait until the listener turns Video on.
    private func warmWhileOff() {
        guard !warmingBlocked, !gate.enabled, gate.canWarmWhenPreloading, networkAllowed,
              !NetworkQuality.shared.metered,
              let id = gate.trackId, !id.isEmpty else { return }
        guard warmTasks[id] == nil else { return }
        if let prepared = preparedAhead[id],
           Date().timeIntervalSince(prepared.saved) < Self.preparedLifetime {
            return
        }
        if negativeAnswers.contains(id, at: Date()) { return }
        warm(id: id, credits: nil, delay: 3, align: false)
    }

    /// The next track's picture is found and lined up while this one plays, so
    /// a change of track shows its picture as soon as it loads. Not on the
    /// track change itself: its alignment would land on the blend.
    ///
    /// `soon`: a mix into it is planned, so there is no time left to be polite.
    func prepareAhead(soon: Bool = false) {
        guard !warmingBlocked, networkAllowed, !NetworkQuality.shared.metered,
              !NetworkQuality.shared.constrained,
              !AnalysisResourceGovernor.shared.isBatterySaverActive,
              !MusicUnderstandingAnalyzer.isBackgrounded,
              let next = hooks?.next() else { return }
        guard gate.canRequest else { return }
        if let warm = warmTasks[next.videoId] {
            guard soon else { return }
            if warm.underway {
                Task { await VideoVersionAlignment.shared.hurry(songId: next.videoId) }
                return
            }
        }
        if let prepared = preparedAhead[next.videoId],
           Date().timeIntervalSince(prepared.saved) < Self.preparedLifetime { return }
        if negativeAnswers.contains(next.videoId, at: Date()) { return }
        warm(id: next.videoId,
             credits: (title: next.title, artist: next.artist,
                       seconds: next.seconds, durationText: next.durationText),
             delay: soon ? 0 : (hooks?.mixing() == true ? 4 : 1.5), align: true, urgent: soon)
    }

    /// One warming pass for a track: the shared pick, the start variant's
    /// segment index, and then either the alignment (the next track, with the
    /// picture on) or a parked item (this track, with it off).
    private func warm(id: String, credits: TrackInfo?, delay: Double, align: Bool, urgent: Bool = false) {
        let token = UUID()
        warmTasks[id]?.task.cancel()
        let task = Task<Void, Never>(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { if self.warmTasks[id]?.token == token { self.warmTasks[id] = nil } }
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
            }
            if self.warmTasks[id]?.token == token { self.warmTasks[id]?.underway = true }
            // Credits are read after the delay: at the track change they can
            // still describe the previous song.
            let track: TrackInfo
            if let credits {
                track = credits
            } else {
                guard self.gate.trackId == id, let current = self.hooks?.track() else { return }
                track = current
            }
            guard self.warmingAllowed(for: id) else { return self.logUnprepared(id) }
            let result = await self.pick(for: id, track: track)
            guard !Task.isCancelled, self.warmingAllowed(for: id) else { return self.logUnprepared(id) }
            let pick: Pick
            switch result {
            case .pick(let found):
                pick = found
            case .none:
                // A completed search that found nothing: remember the answer so
                // a later tap does not search the whole song again. A failure
                // is not remembered — the next try may succeed.
                self.negativeAnswers.remember(id, at: Date())
                PlaybackDebugLog.shared.record("video: remembering no music video for this song", about: id)
                return
            case .failed:
                return self.logUnprepared(id)
            }
            self.rememberPrepared(songId: id, pick: pick, map: pick.map)
            if let aspect = pick.side.aspectRatio {
                await VideoBarFinder.look(at: pick.candidateId ?? id, aspect: aspect)
            }
            // The start variant's segment index, so the first frame does not
            // wait for it; the master playlist builds the rest lazily.
            if let rendition = self.controller.startRendition(of: pick.side),
               let url = URL(string: rendition.url) {
                _ = try? await VideoIndexCache.shared.index(source: url, headers: pick.side.headers)
            }
            if !align, pick.map?.confident != false { self.park(pick, map: pick.map, for: id) }
            // Full audio alignment only runs when video is actually turned on
            // (`align == true`); preloading while off stops after the cheap
            // pick + start-variant index so skipped tracks never download
            // alignment audio.
            guard align, let candidateId = pick.candidateId, pick.map?.confident != true else { return }
            // Through AnalysisTurns: one heavy analysis at a time.
            let measured = await VideoVersionAlignment.shared.map(
                songId: id, videoId: candidateId,
                paired: pick.candidate?.isPairing == true, urgent: urgent,
                videoAudioUrl: pick.side.alignmentAudioUrl
            )
            guard !Task.isCancelled, self.warmingAllowed(for: id), let measured else { return }
            if measured.confident {
                self.rememberPrepared(songId: id, pick: pick, map: measured)
                PlaybackDebugLog.shared.record("video: lined up ahead with \(candidateId): \(measured.summary)", about: id)
                return
            }
            // Another recording: the rest are tried now, not once it plays.
            let next = await self.nextLinedUp(id: id, track: track, after: pick, urgent: urgent) { [weak self] in
                self?.warmingAllowed(for: id) == true
            }
            guard !Task.isCancelled, self.warmingAllowed(for: id) else { return }
            if let found = next.pick, let map = found.map {
                self.rememberPrepared(songId: id, pick: found, map: map)
                PlaybackDebugLog.shared.record("video: lined up ahead with \(found.candidateId ?? id): \(map.summary)", about: id)
            } else if next.ruledOut {
                self.preparedAhead.removeValue(forKey: id)
                self.negativeAnswers.remember(id, at: Date())
            }
        }
        warmTasks[id] = WarmTask(token: token, task: task)
    }

    private func logUnprepared(_ id: String) {
        PlaybackDebugLog.shared.record(
            "video: not prepared (cancelled=\(Task.isCancelled) blocked=\(warmingBlocked) "
                + "open=\(gate.canWarm) current=\(gate.trackId == id))", about: id
        )
    }

    /// Holds a paused item ready to play, so turning the switch on shows the
    /// picture instead of loading it. One second of buffer, one at a time.
    private func park(_ pick: Pick, map: VideoVersionAlignment.Map?, for id: String) {
        guard Self.recentSwitchUser, !NetworkQuality.shared.metered, networkAllowed,
              !gate.canRequest, gate.canWarmWhenPreloading, gate.trackId == id else { return }
        controller.park(pick.side, timeMap: map)
        parkedFor = id
        PlaybackDebugLog.shared.record("video: parked the prepared item", about: id)
    }

    /// The next track's video is found, never loaded, while the switch is off:
    /// a tap in its first seconds then has nothing left to search for.
    private func findNextWhileOff() {
        guard !warmingBlocked, Self.recentSwitchUser, let next = hooks?.next(),
              warmTasks[next.videoId] == nil, preparedAhead[next.videoId] == nil,
              !negativeAnswers.contains(next.videoId, at: Date()) else { return }
        warm(id: next.videoId,
             credits: (title: next.title, artist: next.artist,
                       seconds: next.seconds, durationText: next.durationText),
             delay: 15, align: false)
    }

    /// Low power mode, thermal state serious or worse, or a latched memory
    /// warning: drop the present preparation and start no new warming.
    private var warmingBlocked: Bool {
        memoryWarningLatched
            || MusicUnderstandingAnalyzer.isBackgrounded
            || AnalysisResourceGovernor.shared.isBatterySaverActive
            || ProcessInfo.processInfo.isLowPowerModeEnabled
            || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// Warming continues only while its track is current or next, a surface is
    /// up (or the picture was requested), the scene is active and the network
    /// allows it.
    private func warmingAllowed(for id: String) -> Bool {
        let offPreload = PlatformSettings.shared.getBoolean(key: "preload_videos_for_toggle", default: false)
            && !NetworkQuality.shared.metered && gate.canWarmWhenPreloading
        guard !warmingBlocked, networkAllowed, offPreload || gate.canRequest else { return false }
        return id == gate.trackId || (gate.canRequest && id == hooks?.next()?.videoId)
    }

    /// Keeps the prepared choice for the current and the next track — two
    /// slots, not one overwriting the other; anything else evicts, oldest first.
    private func rememberPrepared(songId: String, pick: Pick, map: VideoVersionAlignment.Map?) {
        guard networkAllowed else { return }
        // Never prepare over a picture that is already playing this track.
        guard mountedId != songId || side == nil else { return }
        preparedAhead[songId] = PreparedVideo(pick: pick, map: map, saved: Date())
        let keep = Set([gate.trackId, hooks?.next()?.videoId].compactMap { $0 })
        for key in preparedAhead.keys where !keep.contains(key) {
            preparedAhead.removeValue(forKey: key)
        }
        while preparedAhead.count > 2 {
            guard let oldest = preparedAhead.min(by: { $0.value.saved < $1.value.saved })?.key else { break }
            preparedAhead.removeValue(forKey: oldest)
        }
    }

    /// Cancels warming and pick work for tracks that are neither current nor
    /// next: everything cancelled on a track change stops its downloads.
    private func cancelWarmings(all: Bool = false) {
        let keep = all ? [] : Set([gate.trackId, hooks?.next()?.videoId].compactMap { $0 })
        for (id, warm) in warmTasks where !keep.contains(id) { warm.task.cancel() }
        for (id, flight) in pickFlights where !keep.contains(id) { flight.task.cancel() }
        warmTasks = warmTasks.filter { keep.contains($0.key) }
        pickFlights = pickFlights.filter { keep.contains($0.key) }
    }

    /// Memory warning, thermal state serious or worse, low power mode: drop
    /// the parked item and stop warming.
    private func releasePreparations() {
        endOutgoingDeck()
        cancelWarmings()
        controller.releasePark()
        parkedFor = nil
    }

    private func stop() {
        resolveTask?.cancel()
        resolveTask = nil
        mountedId = nil
        resolvedId = nil
        side = nil
        qualities = []
        preparing = false
        say(nil)
        controller.detach()
        syncPictureVisible()
    }

    /// A signed video URL lives for hours; a stale one is refreshed by the
    /// player-failure retry, so a prepared choice can be kept for a while.
    private static let preparedLifetime: TimeInterval = 20 * 60
    private static let lastUsedKey = "VideoSwitchLastUsedAt"
    private static let qualityKey = "video_quality_height"

    private struct VideoVersion: Decodable {
        let videoId: String
        let title: String
        let durationText: String?
        let type: String?
        let source: String?

        /// YouTube Music's own Song/Video switch leads to it.
        var isPairing: Bool { source == "counterpart" }

        func qualifies(_ side: ResolvedVideoSide) -> Bool {
            isPairing
                ? side.qualifiesAsCounterpartVideo()
                : side.qualifiesAsSearchVideo(isOfficialMusicVideo: type == "MUSIC_VIDEO_TYPE_OMV")
        }
    }

    private static func findVideoVersions(
        videoId: String, track: (title: String, artist: String, seconds: Double, durationText: String?),
        beyondCounterpart: Bool
    ) async -> [VideoVersion]? {
        await withCheckedContinuation { continuation in
            VideoVersionBridge.shared.find(
                videoId: videoId, title: track.title, artist: track.artist,
                durationText: track.durationText ?? (track.seconds > 0 ? QueueEntry.formatDuration(track.seconds) : nil),
                beyondCounterpart: beyondCounterpart,
                callback: VideoVersionAdapter { json, message in
                    if let message {
                        // A failed search is not an empty one: nil, not [].
                        PlaybackDebugLog.shared.record("video: music-video search failed: \(message)", about: videoId)
                        continuation.resume(returning: nil)
                        return
                    }
                    let found = json.flatMap { try? JSONDecoder().decode([VideoVersion].self, from: Data($0.utf8)) }
                    continuation.resume(returning: found)
                }
            )
        }
    }
}

private final class VideoVersionAdapter: VideoVersionBridgeVideoVersionCallback {
    private let handler: (String?, String?) -> Void
    init(_ handler: @escaping (String?, String?) -> Void) { self.handler = handler }
    func onResult(json: String?, message: String?) { handler(json, message) }
}
