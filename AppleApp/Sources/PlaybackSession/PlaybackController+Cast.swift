import BitChordShared
import Foundation

// The player's half of playing on another device: the engine steps aside, and
// the published state follows that device. See `RemoteSpeaker`, `CastManager`
// and `ConnectManager`.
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
        showOnReceiver(index, at: startAt)
        if refreshAutoplay { maybeAutoplay(force: true) } else { maybeAutoplay(lowWaterRefill: true) }
        remoteSpeaker?.load(entry, at: startAt, autoplay: true)
    }

    /// Show a track as the one the receiver plays, without asking it to.
    func showOnReceiver(_ index: Int, at startAt: Double) {
        let entry = queue[index]
        if historyVideoID != nil { PlaybackTrackerBridge.shared.onTrackChanged(positionSeconds: Int64(position)) }
        playingIndex = index
        current = entry
        historyVideoID = remoteSpeaker?.reportsHere == true ? youtubeVideoID(for: entry) : nil
        restoredStart = nil
        position = startAt
        positionSampledAt = Date()
        duration = entry.durationSeconds
        lastError = nil
        state = .buffering
        scrobbleArmed = false
        scrobbleSent = current?.isPodcast == true
        resonanceScrobbleSent = scrobbleSent
        receiverAnnouncedId = nil
        refreshArtwork(entry, source: entry.source)
        fetchLyrics(for: entry)
        fetchCanvas(for: entry)
        bestPartItemDidChange()
        publishReceiverState()
        persistSession()
    }

    /// Take the queue of a device that was already playing as this one's.
    func takeReceiverQueue(_ entries: [QueueEntry], at index: Int, position: Double) {
        guard entries.indices.contains(index) else { return }
        leaveContext()
        queue = entries.enumerated().map { offset, value in
            var value = value
            value.contextOrder = offset
            return value
        }
        restoredStart = nil
        repeatAllStash = []
        repeatAllStashSeed = nil
        autoplayRefresh.invalidate()
        showOnReceiver(index, at: position)
    }

    /// Take what the other device has lined up after the track playing.
    func takeReceiverUpcoming(_ entries: [QueueEntry]) {
        guard queue.indices.contains(playingIndex) else { return }
        leaveContext()
        queue = Array(queue[...playingIndex]) + entries
        syncEngineQueueNext()
        persistSession()
    }

    /// The queue is no longer the page it was started from, so nothing more of
    /// that page may be added to it.
    private func leaveContext() {
        contextContinuationTask?.cancel()
        contextContinuationTask = nil
        contextWindowGeneration &+= 1
        contextCleared = false
        playbackContextEntries = []
        contextWindowEntries = []
        playbackContextContinuation = nil
        contextWindowCursor = 0
        contextWindowBaseIndex = 0
        playbackContext = nil
        playbackContextID = nil
        playbackContextRevision &+= 1
        queueEditRevision &+= 1
        queueUndoManager.invalidate()
    }

    /// Take the receiver's clock and play state as this player's own.
    func followReceiver(_ session: CastSession, loading: Bool) {
        followReceiver(session.playState, at: session.position, lasting: session.durationSeconds, loading: loading)
    }

    func followReceiver(_ playState: CastSession.PlayState, at seconds: Double, lasting: Double, loading: Bool) {
        let next: PlaybackState = switch playState {
        case _ where loading: .buffering
        case .loading: .buffering
        case .playing: .playing
        case .paused, .ended: .paused
        }
        if !loading {
            position = seconds
            bestPartPositionDidUpdate()
            positionSampledAt = Date()
            if lasting > 0, abs(duration - lasting) > 0.5 { handleDuration(lasting) }
        }
        if state != next {
            state = next
            if next == .playing, remoteSpeaker?.reportsHere == true { announceReceiverTrack() }
            publishReceiverState()
        }
        guard next == .playing else { return }
        nowPlaying.follow(position: position, rate: isPlaying ? 1 : 0)
        if remoteSpeaker?.reportsHere == true {
            tickScrobble()
            tickHistory()
            tickListening()
        }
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
        lastError = String(localized: "“\(entry.title)” can’t be played on \(remoteSpeaker?.speakerName ?? "").")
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
