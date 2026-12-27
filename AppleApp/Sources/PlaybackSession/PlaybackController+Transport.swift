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

// Transport: play/pause, next and previous, repeat, shuffle and seeking.
extension PlaybackController {
    func audioInterruptionBegan() {
        guard !CastManager.shared.isCasting, isPlaying || isBuffering else { return }
        pausePlayback(releaseAudioSession: true, cause: .interruption)
        wasInterrupted = true
    }

    func audioInterruptionEnded(shouldResume: Bool) {
        let resumePending = wasInterrupted
        wasInterrupted = false
        guard resumePending, shouldResume, state == .paused else { return }
        togglePlayPause()
    }

    func togglePlayPause() {
        // While casting, the transport is the receiver's.
        if CastManager.shared.isCasting { CastManager.shared.togglePlayPause(); return }
        // A manual Play supersedes interruption recovery. Otherwise the later
        // interruption-ended event can toggle already resumed audio back off.
        wasInterrupted = false
        noteLocalIntent()
        startEngineIfNeeded()
        if state == .buffering {
            // Pausing a track that is still loading keeps the load: the bytes
            // and the resolved URL are the expensive part, and throwing them
            // away made the next tap start from nothing.
            holdAfterLoad = true
            pauseCause = .user
            state = .paused
            nowPlaying.updateRate(0, position: position)
            VideoPlayback.shared.transportClockChanged()
            return
        }
        if holdAfterLoad, loadingGeneration == playGeneration {
            holdAfterLoad = false
            pauseCause = .none
            state = .buffering
            return
        }
        if current == nil {
            if !queue.isEmpty { loadCurrent(min(playingIndex, queue.count - 1), refreshAutoplay: false) }
            return
        }
        if engineLoadedId != current?.id {
            // Only when it is still the track the position was saved for.
            let start = restoredStart.flatMap { $0.entryId == current?.id ? $0.position : nil }
            restoredStart = nil
            let fresh = recoveryNeedsFreshResolution
            if fresh, let current { streamRecovery.select(current.id, resetAttempts: true) }
            loadCurrent(playingIndex, startAt: start, refreshAutoplay: false, freshResolution: fresh)
            return
        }
        if isPlaying {
            pausePlayback()
        } else {
            // Broadcasts have no stable pause position. Rejoin using a fresh
            // manifest and attach its shared audio/video player together.
            if dolbyRenderer?.isLiveBroadcast == true {
                loadCurrent(playingIndex, startAt: 0, refreshAutoplay: false, freshResolution: true)
                return
            }
            // The session may have been interrupted or deactivated while this
            // loaded track was paused. Reactivate it off the main thread before
            // releasing the output callback; a cold restored track takes the
            // load path above, which already waits for activation before open.
            resumeGeneration &+= 1
            let generation = resumeGeneration
            let selection = playGeneration
            let gate = loadSubmissionGate
            let usesDolby = dolbyRenderer != nil
            // Reflect intent immediately so a second tap cancels this resume.
            // Reset stream-recovery progress tracking so resuming after a long
            // pause (>12 s while the timer was stopped) never trips a false
            // stall reload on the first tick.
            _ = streamRecovery.observe(
                position: playbackPosition,
                now: ProcessInfo.processInfo.systemUptime,
                playing: false,
                bufferedFrames: 0
            )
            state = .playing
            pauseCause = .none
            let engine = self.engine
            let retainedActiveSession = AudioSessionManager.isActive
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                // The engine still owns the loaded source here. Its current
                // format snapshot is enough to prepare the output after the
                // audio session has been reactivated.
                let sourceFormat = engine.nerdStats()
                let matchRate = PlatformSettings.shared.getBoolean(
                    key: "match_source_sample_rate", default: true
                )
                let sessionFormat: AudioSessionManager.Format?
                do {
                    sessionFormat = try await AudioSessionManager.activate(
                        preferredSampleRate: matchRate
                            ? (sourceFormat.sampleRate > 0 ? Double(sourceFormat.sampleRate) : nil)
                            : nil,
                        // Re-arbitrating the route on every resume is what made
                        // Mac resume slow and clicky; a route change is caught
                        // by the route observer, not by un-pausing.
                        restartRouting: false
                    )
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, self.resumeGeneration == generation,
                              self.playGeneration == selection else { return }
                        self.audioActivationFailed(error)
                    }
                    return
                }
                do {
                    _ = try gate.performIfCurrent(generation: selection) {
                        if usesDolby { return }
                        // Keep the output's buffered audio and decoder history
                        // when the hardware format still agrees; rebuilding
                        // would discard that ring and re-seek AAC.
                        let output = engine.outputDevice()
#if os(iOS)
                        let formatAgrees = sessionFormat.map {
                            Double(output.sampleRate) == $0.rate && output.channels == $0.channels
                        } ?? false
#else
                        // macOS has no session format; the output opened for
                        // this track's rate is still right for it.
                        let formatAgrees = !matchRate || sourceFormat.sampleRate == 0
                            || output.sampleRate == sourceFormat.sampleRate
#endif
                        if retainedActiveSession, AudioSessionManager.isActive,
                           output.started, formatAgrees {
                            let message = "resume retained output \(output.sampleRate) Hz / \(output.channels) ch"
                            PlaybackDebugLog.shared.record(message)
                            NSLog("[BitChord] %@", message)
                            return
                        }
                        try engine.prepareTrackOutput(
                            sourceRate: sourceFormat.sampleRate,
                            sourceChannels: sourceFormat.channels,
                            sourceBitDepth: sourceFormat.bitDepth,
                            codec: sourceFormat.codec,
                            losslessPcm: ["FLAC", "ALAC", "PCM", "PCM Float"].contains(sourceFormat.codec),
                            matchSourceRate: matchRate,
                            sessionRate: sessionFormat?.rate,
                            sessionChannels: sessionFormat?.channels
                        )
                    }
                } catch {
                    NSLog("[BitChord] resume output preparation failed; continuing with current output: \(error)")
                }
                await MainActor.run { [weak self] in
                    guard let self,
                          self.resumeGeneration == generation,
                          self.playGeneration == selection, self.isPlaying,
                          self.current?.id == self.engineLoadedId,
                          let entry = self.current
                    else { return }
                    do {
                        self.prepareNowPlayingForPlayback(entry: entry, duration: self.duration, position: self.position)
                        if let renderer = self.dolbyRenderer { renderer.play() } else { try engine.play() }
                        self.state = .playing
                        self.pauseCause = .none
                        let speed = Double(PlatformSettings.shared.getFloat(key: "playback_speed", default: 1))
                        self.playbackRate = speed.isFinite ? min(max(speed, 0.5), 2.0) : 1.0
                        self.positionSampledAt = Date()
                        self.nowPlaying.updateRate(speed, position: self.position)
                        self.nowPlaying.playbackDidStart()
                        VideoPlayback.shared.transportClockChanged()
                    } catch {
                        self.nowPlaying.updateRate(0, position: self.position)
                        self.state = .paused
                        VideoPlayback.shared.transportClockChanged()
                        self.lastError = String(localized: "Audio output could not resume: \(error)")
                    }
                }
            }
#if os(iOS)
            playbackStartTask = task
#else
            _ = task
#endif
        }
    }

    /// A load that finished after the listener paused it: loaded, not audible.
    func settleHeldLoad() {
        holdAfterLoad = false
        try? engine.pause()
        VideoPlayback.shared.transportClockChanged()
        dolbyRenderer?.pause()
        state = .paused
        positionSampledAt = Date()
        nowPlaying.updateRate(0, position: position)
        persistSession()
    }

    func pausePlayback(releaseAudioSession: Bool = false, cause: BluetoothResumePolicy.PauseCause = .user) {
        if CastManager.shared.isCasting {
            // A call on this device, or its headphones coming out, is nothing
            // to a TV across the room.
            if cause == .user || cause == .sleepTimer { CastManager.shared.pause() }
            return
        }
        deferredNetworkRecovery = nil
        resumeGeneration &+= 1
        wasInterrupted = false
        pauseCause = cause
        let loading = state == .buffering
        if !loading { position = playbackPosition }
        dolbyRenderer?.pause()
        positionSampledAt = Date()
        state = .paused
        _ = streamRecovery.observe(
            position: position,
            now: ProcessInfo.processInfo.systemUptime,
            playing: false,
            bufferedFrames: 0
        )
        VideoPlayback.shared.transportClockChanged()
        #if os(macOS)
        updateDacVolumeActivity()
        Task { await HeadphoneRouting.shared.releaseWhenIdle() }
        #endif
        try? engine.pause()
        if loading {
            cancelInFlightTrackWork()
            playGeneration &+= 1
            dolbyRenderer?.stop()
            dolbyRenderer = nil
            engineLoadedId = nil
            let engine = self.engine
            loadSubmissionGate.advance(to: playGeneration) { try? engine.stop() }
        }
        nowPlaying.updateRate(0, position: position)
        persistSession()
        // Ordinary pause is a resumable media session. On iOS deactivation
        // drops native eligibility and invalidates RemoteIO; on macOS it gives
        // up the route, which resume then has to win back. Keep it until
        // playback is abandoned (macOS lets go after 30 idle seconds anyway).
        if releaseAudioSession || loading {
            deactivateAudioSessionIfIdle()
        } else {
            debugLog.record("paused playback retains audio session active=\(AudioSessionManager.isActive)")
        }
    }

    func deactivateAudioSessionIfIdle() {
        let intent = resumeGeneration
        Task { [weak self] in
            guard let self, self.resumeGeneration == intent,
                  !self.isPlaying, !self.isBuffering else { return }
            await AudioSessionManager.deactivate()
            // A play/pause/load that landed *during* the deactivation wins:
            // the guard above ran before the await, so without this the call
            // pulls the session out from under a playing engine and strands
            // it on a dead unit — "paused, never reengages". Come back up
            // whenever the intent moved on or anything is audible.
            if self.isPlaying || self.isBuffering {
                let recoveryIntent = self.resumeGeneration
                let selection = self.playGeneration
                do {
                    _ = try await AudioSessionManager.activate()
                    if self.resumeGeneration == recoveryIntent, self.playGeneration == selection, self.isPlaying {
                        self.nowPlaying.requestPrimaryIfPossible(reason: "deactivation recovery")
                    }
                } catch {
                    guard self.resumeGeneration == recoveryIntent, self.playGeneration == selection else { return }
                    self.audioActivationFailed(error)
                }
            }
        }
    }

    func next() {
        advanceToNext(userInitiated: true)
    }

    func advanceToNext(userInitiated: Bool) {
        if userInitiated { noteLocalIntent() }
        guard !queue.isEmpty else { return }
        let target: Int
        if let next = nextPlayableIndex(after: playingIndex) {
            target = next
        } else if userInitiated, playingIndex + 1 < queue.count {
            // Asked for by name: a stepped-over track still gets its ask.
            target = playingIndex + 1
        } else if repeatMode == .all {
            target = 0
        } else {
            return
        }
        if userInitiated {
            navigateManually(to: target, allowArmedSkip: true, refreshAutoplay: true)
            return
        }
        // The upcoming track is armed while its predecessor plays
        // (syncEngineQueueNext), so an automatic advance promotes it instantly
        // instead of re-resolving it over the network.
        if trySkipToArmed(target) {
            maybeAutoplay(lowWaterRefill: true)
            return
        }
        loadCurrent(target, refreshAutoplay: false, preserveAudioOutput: true)
    }

    /// Handles manual Next / Previous track changes with burst coalescing:
    /// - First tap after calm playback executes immediately (0 ms delay).
    /// - Consecutive rapid taps within 0.70 s update the UI selection at once,
    ///   cancel all in-flight network/decode/lyrics/Canvas/Automix work, and
    ///   debounce the actual stream load by 250 ms so intermediate skipped
    ///   tracks consume zero CPU, memory, or network data.
    private func navigateManually(to target: Int, allowArmedSkip: Bool, refreshAutoplay: Bool) {
        guard queue.indices.contains(target) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let isBurst = (now - lastManualSkipAt) < 0.70 || pendingSkipCommitTask != nil
        lastManualSkipAt = now
        let inBackground = MusicUnderstandingAnalyzer.isBackgrounded

        if !isBurst {
            if allowArmedSkip {
                pendingSkippedAutoplayRefresh = refreshAutoplay
                if trySkipToArmed(target) { return }
                pendingSkippedAutoplayRefresh = false
            }
            // In iOS background (Lock Screen / AirPods / CarPlay), keep
            // RemoteIO running silently across the load so iOS never suspends
            // the app while resolving the skipped track.
            loadCurrent(target, refreshAutoplay: refreshAutoplay, preserveAudioOutput: inBackground)
            return
        }

        // Sustained rapid skipping/backing: flip visible selection immediately
        // and cancel all stale heavy work, then commit only the track the
        // listener settles on after 250 ms.
        cancelInFlightTrackWork()
        playGeneration &+= 1
        let generation = playGeneration
        resumeGeneration &+= 1
        dolbyRenderer?.stop()
        dolbyRenderer = nil
        let stoppingEngine = engine
        if inBackground {
            // Keep iOS RemoteIO alive silently across the 250 ms coalesce
            // window while clearing active/incoming/pending voices.
            loadSubmissionGate.advance(to: generation) { try? stoppingEngine.clearVoices() }
        } else {
            try? engine.pause()
            loadSubmissionGate.advance(to: generation) { try? stoppingEngine.stop() }
        }

        let entry = queue[target]
        // Gate VideoPlayback BEFORE updating `current` so intermediate skipped
        // tracks never trigger video searches, AVPlayer creation, or Rust
        // `map_picture` alignments during rapid skipping/backing.
        VideoPlayback.shared.beginSourceResolution(entry.videoId)
        VideoPlayback.shared.endOutgoingDeck()
        playingIndex = target
        current = entry
        historyVideoID = youtubeVideoID(for: entry)
        position = 0
        duration = entry.durationSeconds
        lastError = nil
        state = .buffering
        loadingGeneration = generation
        engineLoadedId = nil
        loadedSourcePath = nil
        loadedSourceHeaders = [:]
        sourceHeadersByPath.removeAll(keepingCapacity: true)
        smartMixInProgress = false
        smartTransitionWindow = nil
        pendingAutomixPlan = nil
        deferredForegroundAutomix = false
        mixFadeUntil = nil
        automixCueSeconds = nil
        lyrics = []
        lyricsSourceLabel = nil
        lyricsLoading = false
        attemptedLyrics = false
        canvasURL = nil
        canvasFallbackURL = nil
        canvasSquareURL = nil
        canvasBackdropURL = nil
        canvasSource = nil
        // Publish title/artist to Lock Screen immediately without fetching
        // throwaway thumbnail artwork for intermediate skipped tracks.
        nowPlaying.update(
            id: entry.id, title: entry.title, artist: entry.artist,
            duration: entry.durationSeconds, artworkData: entry.artworkData,
            thumbnailUrl: nil, isPlaying: false, position: 0,
            isExplicit: entry.isExplicit
        )
        nowPlaying.updateCommands(
            canNext: playingIndex + 1 < queue.count || repeatMode == .all,
            canPrevious: true,
            canSeek: false
        )

        #if os(iOS)
        // Hold a short background assertion while coalescing Lock Screen skips
        // so iOS cannot suspend the app during the 250 ms settle window.
        final class SkipBurstTaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var id: UIBackgroundTaskIdentifier = .invalid
            func set(_ next: UIBackgroundTaskIdentifier) {
                lock.lock(); id = next; lock.unlock()
            }
            func end() {
                lock.lock(); let current = id; id = .invalid; lock.unlock()
                guard current != .invalid else { return }
                UIApplication.shared.endBackgroundTask(current)
            }
        }
        let burstBgBox = SkipBurstTaskBox()
        if inBackground {
            burstBgBox.set(UIApplication.shared.beginBackgroundTask(withName: "BitChord.SkipBurst") {
                burstBgBox.end()
            })
        }
        #endif

        pendingSkipCommitTask = Task { @MainActor [weak self] in
            #if os(iOS)
            defer { burstBgBox.end() }
            #endif
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
            self.pendingSkipCommitTask = nil
            self.loadCurrent(
                target,
                refreshAutoplay: refreshAutoplay,
                preserveAudioOutput: MusicUnderstandingAnalyzer.isBackgrounded
            )
        }
    }

    /// Promotes the engine's armed successor when it is the requested queue
    /// entry, and adopts it like a completed load. Returns false when nothing
    /// suitable is armed — the caller loads normally.
    ///
    /// The peek comes first because promoting has the side effect of moving
    /// the engine: only the picked track may be promoted, never whatever
    /// happens to be armed (repeat-one arms the current track itself).
    func trySkipToArmed(_ target: Int) -> Bool {
        // Ordinary pause retains the session and the prepared successor.
        // Never promote while an interruption, a held load or a route change
        // still needs a fresh activation.
        guard queue.indices.contains(target), !CastManager.shared.isCasting else { return false }
        let pausedSkip = state == .paused && !wasInterrupted && !holdAfterLoad
            && loadingGeneration == nil && dolbyRenderer == nil
            && engineLoadedId != nil && engineLoadedId == current?.id
        guard isPlaying || pausedSkip else { return false }
        #if os(iOS)
        guard AudioSessionManager.isActive else { return false }
        #endif
        let entry = queue[target]
        guard let queued = engine.pendingTrack(),
              queued.title == entry.title, queued.artist == entry.artist
        else { return false }
        if pausedSkip { engine.setSkipMixEnabled(enabled: false) }
        else { syncSkipMixEnabled() }
        defer { if pausedSkip { syncSkipMixEnabled() } }
        guard let info = try? engine.skipToPending() else {
            // Armed a moment ago but already consumed (a natural handoff may
            // have landed it meanwhile): if the queue is already there, the
            // work is done; otherwise load it properly.
            return current?.id == entry.id && engineLoadedId == entry.id
        }
        // The engine moved under a concurrent edit; converge on the target
        // with a full load rather than playing the wrong track.
        guard info.title == entry.title, info.artist == entry.artist else {
            loadCurrent(target, refreshAutoplay: false)
            return true
        }
        // Promoting an armed successor is a new selection too. Cancel stale
        // per-track tasks and invalidate outgoing loads/upgrades just as the
        // full load path does.
        cancelInFlightTrackWork()
        playGeneration &+= 1
        resumeGeneration &+= 1
        loadSubmissionGate.invalidate(to: playGeneration)
        // Ensure the promoted output is unmuted; this is idempotent for an
        // already playing session.
        do { try engine.play() } catch {
            loadCurrent(target, refreshAutoplay: false)
            return true
        }
        let headers = sourceHeadersByPath.removeValue(forKey: info.source) ?? [:]
        PlaybackTrackerBridge.shared.onTrackChanged(positionSeconds: Int64(position))
        loadDidSucceed(entry: entry, index: target, info: info, startAt: 0, headers: headers)
        VideoPlayback.shared.transportClockChanged()
        return true
    }

    func previous() {
        noteLocalIntent()
        if position > Self.backRestartsAfter && pendingSkipCommitTask == nil {
            seek(to: 0)
            return
        }
        if playingIndex > 0 {
            navigateManually(to: playingIndex - 1, allowArmedSkip: false, refreshAutoplay: false)
        } else if prependPreviousContextEntry() {
            navigateManually(to: 0, allowArmedSkip: false, refreshAutoplay: false)
        } else if repeatMode == .all, queue.count > 1 {
            navigateManually(to: queue.count - 1, allowArmedSkip: false, refreshAutoplay: false)
        } else {
            seek(to: 0)
        }
    }

    func cycleRepeat() {
        let previous = repeatMode
        let next: RepeatMode
        switch previous {
        case .off: next = .all
        case .all: next = .one
        case .one: next = .off
        }
        // Repeat-all loops the queue as it stands; AutoPlay's endless supply of
        // new tracks is the opposite, so they come out first (upstream
        // onRepeatModeChanged / stashAutoplayTracks). Leaving ALL — including
        // the step ALL→ONE — puts them back when the seed track is still current.
        if next == .all {
            stashAutoplayTracks()
        } else if previous == .all {
            restoreAutoplayTracks()
        }
        repeatMode = next
        autoplayRefresh.invalidate()
        persistSession()
        syncEngineQueueNext()
        maybeAutoplay(force: true)
    }

    func toggleShuffle() {
        shuffleEnabled.toggle()
        applyListOrder()
    }

    /// Reorders only list slots. Played tracks, manual additions and the separate
    /// recommendation tail keep their places when playback mode changes.
    func applyListOrder() {
        queue = PlaybackQueuePolicy.orderList(
            queue, after: playingIndex, automix: automixSequencingEnabled,
            shuffle: shuffleEnabled, scores: tasteScores(queue)
        )
        queueEditRevision &+= 1
        persistSession()
        syncEngineQueueNext()
        scheduleSequencing()
    }

    func smartSequencingPreferenceChanged() {
        applyListOrder()
    }

    func seek(to requestedSeconds: Double) {
        if CastManager.shared.isCasting { CastManager.shared.seek(to: requestedSeconds); return }
        guard dolbyRenderer?.isLiveBroadcast != true else { return }
        guard requestedSeconds.isFinite else { return }
        var seconds = max(0, requestedSeconds)
        if duration > 0, duration.isFinite { seconds = min(seconds, duration) }
        noteLocalIntent()
        // Queues and returns: the playhead is the engine's to move, and waiting
        // for it here would stall whatever thread asked — usually the main one.
        guard engineLoadedId == current?.id, engineLoadedId != nil else { return }
        if seconds <= 0.1, position > Self.backRestartsAfter, isPlaying,
           let id = historyVideoID {
            PlaybackTrackerBridge.shared.onTrackChanged(positionSeconds: Int64(position))
            PlaybackTrackerBridge.shared.onPlaying(videoId: id)
        }
        // Update visible playhead and Lock Screen position immediately, and
        // reset stream-recovery progress so seeking never trips a false stall.
        position = seconds
        positionSampledAt = Date()
        nowPlaying.update(position: seconds)
        _ = streamRecovery.observe(
            position: seconds,
            now: ProcessInfo.processInfo.systemUptime,
            playing: false,
            bufferedFrames: 0
        )

        let generation = playGeneration
        let now = ProcessInfo.processInfo.systemUptime
        let commitSeek: (Double) -> Void = { [weak self] targetSeconds in
            guard let self, self.playGeneration == generation,
                  self.engineLoadedId == self.current?.id, self.engineLoadedId != nil else { return }
            self.lastEngineSeekAt = ProcessInfo.processInfo.systemUptime
            if let dolbyRenderer = self.dolbyRenderer {
                dolbyRenderer.seek(targetSeconds)
            } else {
                self.engine.seek(seconds: targetSeconds)
            }
            if !MusicUnderstandingAnalyzer.isBackgrounded || VideoPlayback.shared.pictureInPictureActive {
                self.bestPartPositionDidUpdate()
                VideoPlayback.shared.transportClockChanged()
            }
            // Seeking can abandon the mixer's armed incoming voice. Debounce
            // re-arming the repeat-one loop so scrubbing never restarts
            // preparation on every drag tick.
            if self.repeatMode == .one {
                self.pendingSeekQueueSyncTask?.cancel()
                self.pendingSeekQueueSyncTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                    guard let self, !Task.isCancelled, self.playGeneration == generation,
                          self.repeatMode == .one else { return }
                    self.pendingSeekQueueSyncTask = nil
                    self.syncEngineQueueNext()
                }
            }
        }

        // First seek dispatches immediately (0 ms feel). Rapid consecutive
        // seeks within 80 ms (e.g., Lock Screen scrubber drags) coalesce so
        // the audio ring and decoder aren't flushed repeatedly.
        pendingSeekTask?.cancel()
        if (now - lastEngineSeekAt) >= 0.08 {
            pendingSeekTask = nil
            commitSeek(seconds)
        } else {
            pendingSeekTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.pendingSeekTask = nil
                commitSeek(seconds)
            }
        }
    }

    func removeFromQueue(at offsets: IndexSet) {
        let adjusted = offsets.filter { $0 != playingIndex && queue.indices.contains($0) }
        guard !adjusted.isEmpty else { return }
        let removedIds = Set(adjusted.map { queue[$0].id })
        queue.remove(atOffsets: IndexSet(adjusted))
        removedIds.forEach { QualityUpgrade.forget($0) }
        playingIndex -= adjusted.filter { $0 < playingIndex }.count
        playingIndex = min(playingIndex, max(0, queue.count - 1))
        queueEditRevision &+= 1
        persistSession()
        syncEngineQueueNext()
    }

    func removeFromQueue(at index: Int) {
        removeFromQueue(at: IndexSet(integer: index))
    }
}
