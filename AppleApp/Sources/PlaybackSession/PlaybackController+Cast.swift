import BitChordShared
import Foundation

// The player's half of casting: the engine steps aside, and the published
// state follows the receiver. See `CastManager`.
extension PlaybackController {
    /// Stop the engine for a receiver that is about to play instead. Returns
    /// where it was, and whether it was playing.
    func handOverToReceiver() -> (position: Double, playing: Bool) {
        let playing = state == .playing || (state == .buffering && !holdAfterLoad)
        let at = engineLoadedId != nil && engineLoadedId == current?.id ? playbackPosition : (restoredStart?.position ?? position)
        abandonEngineLoad()
        restoredStart = nil
        position = at
        state = playing ? .buffering : .paused
        return (at, playing)
    }

    /// The music is this device's again.
    func returnFromReceiver(at seconds: Double, playing: Bool) {
        abandonEngineLoad()
        position = seconds
        positionSampledAt = Date()
        state = .paused
        nowPlaying.updateRate(0, position: seconds)
        guard let current else { return }
        // The engine has nothing loaded; Play opens the track from here.
        restoredStart = (current.id, seconds)
        persistSession()
        if playing { togglePlayPause() }
    }

    private func abandonEngineLoad() {
        playGeneration &+= 1
        resumeGeneration &+= 1
        nextPreparationTask?.cancel()
        nextPreparationTask = nil
        durationRepairTask?.cancel()
        deferredNetworkRecovery = nil
        wasInterrupted = false
        holdAfterLoad = false
        loadingGeneration = nil
        smartMixInProgress = false
        smartTransitionWindow = nil
        pendingAutomixPlan = nil
        mixFadeUntil = nil
        upgradeFor = nil
        racingLossless = false
        dolbyRenderer?.stop()
        dolbyRenderer = nil
        engineLoadedId = nil
        loadedSourcePath = nil
        nerd = nil
        try? engine.pause()
        let engine = self.engine
        loadSubmissionGate.advance(to: playGeneration) { try? engine.stop() }
    }

    /// `loadCurrent` while a receiver is the speaker.
    func loadOnReceiver(_ index: Int, startAt: Double, refreshAutoplay: Bool) {
        let entry = queue[index]
        if historyVideoID != nil { PlaybackTrackerBridge.shared.onTrackChanged(positionSeconds: Int64(position)) }
        playingIndex = index
        current = entry
        historyVideoID = youtubeVideoID(for: entry)
        restoredStart = nil
        position = startAt
        positionSampledAt = Date()
        duration = entry.durationSeconds
        lastError = nil
        state = .buffering
        scrobbleArmed = false
        scrobbleSent = false
        resonanceScrobbleSent = false
        receiverAnnouncedId = nil
        if refreshAutoplay { maybeAutoplay(force: true) } else { maybeAutoplay(lowWaterRefill: true) }
        refreshArtwork(entry, source: entry.source)
        fetchLyrics(for: entry)
        fetchCanvas(for: entry)
        bestPartItemDidChange()
        publishReceiverState()
        persistSession()
        CastManager.shared.load(entry, at: startAt, autoplay: true)
    }

    /// Take the receiver's clock and play state as this player's own.
    func followReceiver(_ session: CastSession, loading: Bool) {
        let next: PlaybackState = switch session.playState {
        case _ where loading: .buffering
        case .loading: .buffering
        case .playing: .playing
        case .paused, .ended: .paused
        }
        if !loading {
            position = session.position
            bestPartPositionDidUpdate()
            positionSampledAt = Date()
            if session.durationSeconds > 0, abs(duration - session.durationSeconds) > 0.5 { handleDuration(session.durationSeconds) }
        }
        if state != next {
            state = next
            if next == .playing { announceReceiverTrack() }
            publishReceiverState()
        }
        guard next == .playing else { return }
        nowPlaying.follow(position: position, rate: isPlaying ? 1 : 0)
        tickScrobble()
        tickHistory()
        tickListening()
        if Date().timeIntervalSince(lastPersistAt) >= 4 {
            lastPersistAt = Date()
            persistSession()
        }
    }

    /// Tell history, scrobblers and Discord about a track once it sounds.
    private func announceReceiverTrack() {
        guard let entry = current, receiverAnnouncedId != entry.id else { return }
        receiverAnnouncedId = entry.id
        castFailures = 0
        if let id = historyVideoID {
            QueueBuilderBridge.shared.rememberPlayed(videoId: id)
            PlaybackTrackerBridge.shared.onPlaying(videoId: id)
        }
        publishPresence()
        ScrobbleBridge.shared.nowPlaying(
            artist: scrobbleArtist(for: entry), title: entry.title, album: entry.albumName,
            durationSec: Swift.Int32(duration), positionMs: Swift.Int64(position * 1000)
        )
    }

    private func publishReceiverState() {
        guard let entry = current else { return }
        nowPlaying.update(
            id: entry.id, title: entry.title, artist: entry.artist,
            duration: duration, artworkData: entry.artworkData,
            thumbnailUrl: entry.thumbnailUrl, isPlaying: isPlaying, position: position,
            isExplicit: entry.isExplicit
        )
        nowPlaying.updateCommands(canNext: canPlayNext, canPrevious: true, canSeek: duration > 0)
        widgetPublisher.publish(entry: entry, isPlaying: isPlaying, canNext: canPlayNext, canPrevious: playingIndex > 0)
    }

    /// The receiver played the track to its end: the engine's natural end,
    /// without an engine.
    func receiverFinishedTrack() {
        if historyVideoID != nil { PlaybackTrackerBridge.shared.onPlaybackFinished(positionSeconds: Int64(duration)) }
        if let current, !scrobbleSent {
            ScrobbleBridge.shared.scrobble(
                artist: scrobbleArtist(for: current), title: current.title, album: current.albumName,
                durationSec: Swift.Int32(duration)
            )
            scrobbleSent = true
        }
        if let current, !resonanceScrobbleSent {
            ScrobbleBridge.shared.scrobbleResonance(
                artist: scrobbleArtist(for: current), title: current.title, album: current.albumName,
                durationSec: Swift.Int32(duration)
            )
            resonanceScrobbleSent = true
        }
        historyVideoID = nil
        if sleepAfterTrack {
            sleepAfterTrack = false
        } else if repeatMode == .one {
            loadCurrent(playingIndex, refreshAutoplay: false)
            return
        } else if nextPlayableIndex(after: playingIndex) != nil || repeatMode == .all {
            advanceToNext(userInitiated: false)
            return
        }
        state = .paused
        position = 0
        publishReceiverState()
    }

    /// The receiver cannot play this track. Says so, and moves on, unless
    /// several in a row have gone the same way.
    func receiverRefusedTrack() {
        guard let entry = current else { return }
        castFailures += 1
        lastError = String(localized: "“\(entry.title)” can’t be played on \(CastManager.shared.device?.name ?? "").")
        if castFailures <= 3, let next = nextPlayableIndex(after: playingIndex) {
            let message = lastError
            loadCurrent(next, refreshAutoplay: false)
            lastError = message
            return
        }
        castFailures = 0
        state = .paused
        publishReceiverState()
    }
}
