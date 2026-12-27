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

// Loading a queue entry into the engine, including Dolby Atmos.
extension PlaybackController {
    func loadCurrent(_ index: Int, startAt: Double? = nil, refreshAutoplay: Bool = true, freshResolution: Bool = false, reuseCurrentSource: Bool = false, preservePlaybackIntent: Bool = false, preserveAudioOutput: Bool = false) {
        guard queue.indices.contains(index) else { return }
        if CastManager.shared.isCasting {
            loadOnReceiver(index, startAt: startAt ?? 0, refreshAutoplay: refreshAutoplay)
            return
        }
        let shouldResumePlayback = state == .playing || (state == .buffering && !holdAfterLoad)
        startEngineIfNeeded()
        let engineStartupTask = self.engineStartupTask
        let entry = queue[index]
        deferredNetworkRecovery = nil
        let repeatedSource = reuseCurrentSource && current?.id == entry.id ? repeatableCurrentSource() : nil
        let requiresFreshResolution = freshResolution || (recoveryNeedsFreshResolution && current?.id == entry.id)
        if !requiresFreshResolution, current?.id == entry.id, playingIndex == index,
           engineLoadedId == entry.id, (state == .buffering || state == .playing) {
            return
        }
        let latencyStartedAt = ProcessInfo.processInfo.systemUptime
        pendingPlaybackLatency = PlaybackLatencySample(
            entryID: entry.id, startedAt: latencyStartedAt, initialPosition: startAt ?? 0
        )
        PlaybackLatencySignposts.record("tap", entryID: entry.id, elapsed: 0)
        // Performance interval: tap -> first buffer (closed in loadDidSucceed).
        PerformanceSignposts.begin("TrackLoad", key: entry.id)
        let latencyRecorder: PlaybackLatencyRecorder = { [weak self] resolvedAt, cacheState, client in
            await MainActor.run { [weak self] in
                guard let self, var sample = self.pendingPlaybackLatency,
                      sample.entryID == entry.id else { return }
                sample.resolvedAt = resolvedAt
                sample.cacheState = cacheState
                sample.client = client
                self.pendingPlaybackLatency = sample
                PlaybackLatencySignposts.record(
                    "resolved", entryID: entry.id, elapsed: resolvedAt - sample.startedAt
                )
                PerformanceSignposts.event("SourceResolved", key: entry.id)
            }
        }
        cancelInFlightTrackWork()
        recoveryNeedsFreshResolution = false
        if !freshResolution { recoveringEntryID = nil }
        streamRecovery.select(entry.id, resetAttempts: !freshResolution)
        playGeneration += 1
        let generation = playGeneration
        Self.releaseObsoleteStreams(keeping: [entry.id])
        resumeGeneration &+= 1
        // A manual selection stops the outgoing voice at once: the listener
        // asked for a different song, not a few more seconds of this one.
        // Automatic advances and stream recoveries (`preserveAudioOutput`)
        // keep RemoteIO running silently on iOS while resolving the next
        // stream so the system cannot suspend the app in the gap between songs.
        dolbyRenderer?.stop()
        dolbyRenderer = nil
        if !preserveAudioOutput {
            try? engine.pause()
            let stoppingEngine = engine
            loadSubmissionGate.advance(to: generation) { try? stoppingEngine.stop() }
        } else {
            // Clear active, incoming, and pending voices so an interrupted
            // reader cannot promote the next song or fire a stale natural end,
            // while keeping RemoteIO running silently on iOS across the load.
            let clearingEngine = engine
            loadSubmissionGate.advance(to: generation) { try? clearingEngine.clearVoices() }
        }
        #if os(iOS)
        // Hold a short iOS background task assertion across network resolution
        // and buffering so the OS does not suspend the app between tracks when
        // the screen is off or another app is in front (issue #34).
        final class BackgroundTaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var id: UIBackgroundTaskIdentifier = .invalid
            func set(_ next: UIBackgroundTaskIdentifier) {
                lock.lock()
                id = next
                lock.unlock()
            }
            func end() {
                lock.lock()
                let current = id
                id = .invalid
                lock.unlock()
                guard current != .invalid else { return }
                UIApplication.shared.endBackgroundTask(current)
            }
        }
        let bgTaskBox = BackgroundTaskBox()
        let endBgTask: @Sendable () -> Void = { bgTaskBox.end() }
        bgTaskBox.set(UIApplication.shared.beginBackgroundTask(withName: "BitChord.TrackLoad") {
            bgTaskBox.end()
        })
        #endif
        upgradeFor = nil
        racingLossless = false
        smartMixInProgress = false
        smartTransitionWindow = nil
        pendingAutomixPlan = nil
        deferredForegroundAutomix = false
        mixFadeUntil = nil
        analysisTier = nil
        analysisConfidence = nil
        analysisSources = nil
        automixCueSeconds = nil
        let wasAudible = state == .playing || (state == .paused && engineLoadedId != nil)
        playingIndex = index
        VideoPlayback.shared.beginSourceResolution(entry.videoId)
        current = entry
        historyVideoID = youtubeVideoID(for: entry)
        let outgoingPosition = position
        position = startAt ?? 0
        duration = 0
        lastError = nil
        state = .buffering
        holdAfterLoad = preservePlaybackIntent
            && PlaybackLoadIntentPolicy.shouldHoldQualityReload(shouldResumePlayback: shouldResumePlayback)
        loadingGeneration = generation
        let recentlySkipped = (ProcessInfo.processInfo.systemUptime - lastManualSkipAt) < 5.0
        if refreshAutoplay && recentlySkipped {
            // Defer Autoplay /next recommendation lookups until the listener
            // settles on this track (~1.2 s) so skip browsing does not hammer
            // the recommendations endpoint on every skipped song.
            pendingSkippedAutoplayRefresh = true
        } else if refreshAutoplay {
            pendingSkippedAutoplayRefresh = false
            maybeAutoplay(force: true)
        } else {
            pendingSkippedAutoplayRefresh = false
            maybeAutoplay(lowWaterRefill: true)
        }
        nowPlaying.updateCommands(canNext: playingIndex + 1 < queue.count || repeatMode == .all, canPrevious: true, canSeek: false)
        dolbyRenderer?.stop()
        dolbyRenderer = nil
        engineLoadedId = nil
        loadedSourcePath = nil
        loadedSourceHeaders = [:]
        sourceHeadersByPath.removeAll(keepingCapacity: true)
        nowPlaying.update(
            id: entry.id, title: entry.title, artist: entry.artist,
            duration: 0, artworkData: entry.artworkData,
            thumbnailUrl: entry.thumbnailUrl, isPlaying: false, position: position,
            isExplicit: entry.isExplicit
        )
        widgetPublisher.publish(entry: entry, isPlaying: false,
                                canNext: index + 1 < queue.count,
                                canPrevious: index > 0)
        persistSession()
        // Start read-ahead after this selection has loaded (syncEngineQueueNext).
        // Rapid Next taps must not start four speculative resolver walks ahead
        // of the track the listener is actually waiting for.
        if wasAudible && !requiresFreshResolution {
            PlaybackTrackerBridge.shared.onTrackChanged(positionSeconds: Int64(outgoingPosition))
        }
        let engine = self.engine
        let loadSubmissionGate = self.loadSubmissionGate
        let prefs = ResolvePrefs.current()
        let resume = startAt ?? 0
        let task = Task.detached(priority: .userInitiated) {
            #if os(iOS)
            defer { endBgTask() }
            #endif
            do {
                // In particular, after a cold restore the output task and the
                // track resolver used to race. A quick local/cache resolve
                // could send LoadTrack before the engine had an output stream;
                // the UI then had lyrics and a playing state without audio.
                try await engineStartupTask?.value
                let outcome: ResolveOutcome
                if let repeatedSource {
                    outcome = ResolveOutcome(source: repeatedSource, leftover: nil)
                    await latencyRecorder(ProcessInfo.processInfo.systemUptime, "cached", "repeat")
                } else {
                    let selected = try await Self.resolveSource(
                        entry, prefs: prefs, freshResolution: requiresFreshResolution, latencyResolved: latencyRecorder
                    )
                    try Task.checkCancellation()
                    outcome = try await Self.bufferPreparedSource(selected, mediaId: entry.id)
                }
                try Task.checkCancellation()
                let sourceReady = ProcessInfo.processInfo.systemUptime
                PlaybackDebugLog.shared.record(String(format: "latency: tap→playable source %.0fms",
                    (sourceReady - latencyStartedAt) * 1000), about: entry.id)
                let stillCurrent = await MainActor.run { [weak self] in
                    self?.playGeneration == generation
                }
                guard stillCurrent else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.playGeneration == generation else { return }
                    self.noteResolved(entry, outcome: outcome, prefs: prefs)
                    if !outcome.source.isLiveHLS {
                        VideoPlayback.shared.finishSourceResolution(entry.videoId)
                    }
                }
                let resolved = outcome.source
                if OfflinePlaybackPolicy.isEnabled,
                   resolved.origin != .local, resolved.origin != .cache {
                    throw InnertubeStreamResolver.StreamError(message: OfflinePlaybackPolicy.unavailableMessage)
                }
                // DASH manifest detection: external sources (addons, modules)
                // may return MPEG-DASH manifest URLs that the Rust engine
                // cannot play. Convert to HLS and route through AVPlayer.
                if resolved.origin == .substitute || resolved.origin == .other,
                   resolved.source.hasPrefix("http://") || resolved.source.hasPrefix("https://") {
                    if let dash = try? await Self.resolveDashIfNeeded(
                        url: resolved.source,
                        headers: resolved.headers,
                        prefs: prefs
                    ) {
                        _ = try await AudioSessionManager.activate(preferredSampleRate: nil)
                        try await self.loadDash(dash, entry: entry, index: index, start: resume, generation: generation)
                        return
                    }
                }
                if resolved.isLiveHLS || PlaybackCodecCapabilities.shared.canRenderDolby(codec: resolved.codec, headers: resolved.headers) {
                    _ = try await AudioSessionManager.activate(preferredSampleRate: nil)
                    try await self.loadDolby(resolved, entry: entry, index: index, start: resolved.isLiveHLS ? 0 : resume, generation: generation)
                    return
                }
                // Manual loads cut: no Automix planning on this path. The
                // blend machinery (safety overlap, analysis, re-plan) belongs
                // to the background prefetcher, whose armed track a manual
                // Next promotes directly via trySkipToArmed. Planning here as
                // well would hold an explicit tap for the seconds analysis
                // costs — and a tap means now.
                let start = resume
                // Inspect the resolved source before loading it so the output
                // can request its native clock family (44.1 or 48 kHz) and, on
                // eligible macOS routes, open an exact integer stream before
                // the first decoded samples reach the mixer. Probe failures do
                // not prevent ordinary playback.
                let sourceFormat = try? engine.probeAudioSource(
                    source: resolved.source,
                    headers: resolved.headers
                )
                try Task.checkCancellation()
                PlaybackDebugLog.shared.record(String(format: "latency: source→probe complete %.0fms",
                    (ProcessInfo.processInfo.systemUptime - sourceReady) * 1000), about: entry.id)
                let currentAfterProbe = await MainActor.run { [weak self] in
                    self?.playGeneration == generation
                }
                guard currentAfterProbe else { return }
                let matchRate = PlatformSettings.shared.getBoolean(
                    key: "match_source_sample_rate", default: true
                )
                let sessionFormat = try await AudioSessionManager.activate(
                    preferredSampleRate: matchRate
                        ? sourceFormat.map { Double($0.sampleRate) }
                        : nil
                )
                try Task.checkCancellation()
                let currentAfterActivation = await MainActor.run { [weak self] in
                    self?.playGeneration == generation
                }
                guard currentAfterActivation else { return }
                let loadRequest = LoadRequest(
                    source: resolved.source,
                    title: entry.title,
                    artist: entry.artist,
                    startSeconds: start,
                    plan: nil,
                    headers: resolved.headers,
                    claimedKbps: Swift.UInt32(resolved.kbps),
                    loudnessDb: resolved.loudnessDb,
                    // Not bookkeeping: the mixer schedules a transition against
                    // the end of the outgoing track, and a container that
                    // declares no length gives it nothing to schedule against —
                    // the incoming is then never armed and the queue advances by
                    // a cut. We already know the length.
                    durationSeconds: entry.durationSeconds > 0 ? entry.durationSeconds : resolved.durationSec.map(Double.init)
                )
                // Engine setup and the command submission share one serial
                // lane. If another selection arrives after this request passes
                // the gate, its load is submitted after this one; if it arrives
                // first, this older generation is discarded here.
                guard let info = try loadSubmissionGate.performIfCurrent(generation: generation, {
                    do {
                        try engine.prepareTrackOutput(
                            sourceRate: sourceFormat?.sampleRate ?? 0,
                            sourceChannels: sourceFormat?.channels ?? 0,
                            sourceBitDepth: sourceFormat?.bitDepth ?? 0,
                            codec: sourceFormat?.codec ?? "",
                            losslessPcm: sourceFormat?.losslessPcm ?? false,
                            matchSourceRate: matchRate,
                            sessionRate: sessionFormat?.rate,
                            sessionChannels: sessionFormat?.channels
                        )
                    } catch {
                        NSLog("[BitChord] track output preparation failed; continuing with current output: \(error)")
                    }
                    guard loadSubmissionGate.isCurrent(generation) else { return nil as TrackInfoRec? }
                    return try engine.loadTrackPaused(request: loadRequest)
                }), let info else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.playGeneration == generation else { return }
                    do {
                        self.prepareNowPlayingForPlayback(entry: entry, duration: info.durationSeconds, position: resume)
                        let hold = self.holdAfterLoad
                        if !hold { try engine.play() }
                        self.currentLoudnessDb = resolved.loudnessDb
                        self.loadDidSucceed(
                            entry: entry, index: index, info: info,
                            startAt: resume, headers: resolved.headers
                        )
                        if hold { self.settleHeldLoad() }
                    } catch {
                        self.loadDidFail(entry: entry, error: error)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.playGeneration == generation else { return }
                    self.loadDidFail(entry: entry, error: error)
                }
            }
        }
        loadTrackTask = task
#if os(iOS)
        playbackStartTask = task
#endif
    }

    private func loadDolby(_ source: ResolvedSource, entry: QueueEntry, index: Int, start: Double, generation: UInt64) async throws {
        guard playGeneration == generation else { return }
        let renderer = AppleDolbyRenderer()
        renderer.volume = targetOutputGain
        renderer.rate = Float(playbackRate)
        dolbyRenderer = renderer
        applySpatialPreference()
        do {
            let info = try await renderer.prepare(source: source.source, title: entry.title, artist: entry.artist,
                codec: source.codec, headers: source.headers, startAt: start, claimedKbps: UInt32(max(0, source.kbps)),
                formatFallback: source.isLiveHLS ? .init(codec: "Live HLS", sampleRate: 0, channels: 0, kbps: 0) : nil)
            guard playGeneration == generation, dolbyRenderer === renderer else { renderer.stop(); return }
            if source.isLiveHLS, let player = renderer.player {
                VideoPlayback.shared.attachLive(player, videoId: entry.videoId ?? entry.id)
            }
            renderer.onEnd = { [weak self, weak renderer] in
                guard let self, self.playGeneration == generation, self.dolbyRenderer === renderer else { return }
                self.handleTrackEnded(.natural, source: source.source)
            }
            renderer.onFailure = { [weak self, weak renderer] in
                guard let self, self.playGeneration == generation, self.dolbyRenderer === renderer else { return }
                self.pausePlayback()
                self.lastError = source.isLiveHLS ? String(localized: "The live broadcast stopped playing.") : String(localized: "The Dolby source stopped serving playable audio.")
            }
            prepareNowPlayingForPlayback(entry: entry, duration: info.durationSeconds, position: start)
            let hold = holdAfterLoad
            if !hold { renderer.play() }
            loadDidSucceed(entry: entry, index: index, info: info, startAt: start, headers: [:])
            if hold { settleHeldLoad() }
        } catch {
            renderer.stop()
            if dolbyRenderer === renderer { dolbyRenderer = nil }
            throw error
        }
    }
}
