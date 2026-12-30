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

// Quality upgrades: finding a better copy and swapping to it mid-track.
extension PlaybackController {

    /// Stops speculative network work when device-only playback is enabled.
    func offlinePlaybackEnabled() {
        guard OfflinePlaybackPolicy.isEnabled else { return }
        urlPrefetchTask?.cancel()
        urlPrefetchTask = nil
        urlPrefetchFingerprint = nil
        nextPreparationTask?.cancel()
        nextPreparationTask = nil
        durationRepairTask?.cancel()
        qualityUpgradeTask?.cancel()
        qualityUpgradeTask = nil
        if let id = current?.id { QualityUpgrade.forget(id) }
        upgradeFor = nil
        racingLossless = false
        syncEngineQueueNext()
    }

    /// Re-resolves the current track using the saved stream preference while
    /// retaining both its audible intent and playhead position.
    func applySavedQualityToCurrentTrack() {
        guard let entry = current, queue.indices.contains(playingIndex),
              queue[playingIndex].id == entry.id else { return }
        guard !OfflinePlaybackPolicy.isEnabled else { return }
        let resumeAt = max(0, livePosition(at: Date()))
        loadCurrent(
            playingIndex, startAt: resumeAt, refreshAutoplay: false,
            freshResolution: true, preservePlaybackIntent: true
        )
    }

    var playbackSourceName: String? {
        guard let current else { return nil }
        if let standIn = standInSources[current.id] { return standIn }
        return PlaybackSourceLabel.name(
            origin: resolvedOrigin[current.id]?.rawValue,
            source: current.source,
            isLocal: current.isLocal
        )
    }

    /// Says once that another source has taken over, then stays quiet until
    /// YouTube has worked again.
    func announceStandIn(for entry: QueueEntry) {
        if let source = standInSources[entry.id] {
            guard !saidYouTubeIsBlocked else { return }
            saidYouTubeIsBlocked = true
            ToastCenter.shared.show(
                String(localized: "YouTube is blocking this network. Playing from \(source)."), kind: .info
            )
        } else if resolvedOrigin[entry.id] == .youtube {
            saidYouTubeIsBlocked = false
        }
    }

    func noteResolved(_ entry: QueueEntry, outcome: ResolveOutcome, prefs: ResolvePrefs) {
        standInSources[entry.id] = outcome.source.standInName
        if OfflinePlaybackPolicy.isEnabled {
            outcome.leftover?.cancel()
            resolvedOrigin[entry.id] = outcome.source.origin
            sourceDecisionNotes[entry.id] = outcome.source.origin == .local || outcome.source.origin == .cache
                ? String(localized: "Playing saved audio in offline mode.")
                : OfflinePlaybackPolicy.unavailableMessage
            racingLossless = false
            return
        }
        resolvedOrigin[entry.id] = outcome.source.origin
        sourceDecisionNotes[entry.id] = outcome.decisionNote
        if let videoId = outcome.source.youtubeVideoId { resolvedVideoIds[outcome.source.source] = videoId }
        prepareRegions(source: outcome.source.source, videoId: outcome.source.youtubeVideoId)

        debugLog.record(
            "resolved \(outcome.source.origin) \(outcome.source.format.summary)",
            about: entry.id
        )
        let below = prefs.wantLossless && !outcome.source.lossless
        let youtubeWon = outcome.source.origin == .youtube
        let leftover = outcome.leftover
        if !outcome.source.isLiveHLS && (youtubeWon || (outcome.source.origin == .substitute && below)) {
            let pending = QualityUpgrade.settledForLess(
                mediaId: entry.id,
                target: QualityUpgrade.Target(
                    title: entry.title,
                    artist: entry.artist,
                    durationSec: {
                        let s = Int(entry.durationSeconds.rounded())
                        return s > 0 ? s : nil
                    }()
                ),
                inFlight: leftover,
                playing: outcome.source.format,
                canSubstitute: prefs.canSubstitute
            )
            if current?.id == entry.id { racingLossless = pending }
            if pending {
                debugLog.record(
                    leftover != nil
                        ? "started on the fallback; lookup is still running"
                        : "below request; will look again during playback",
                    about: entry.id
                )
                // Fallback watchdog: settledForLess marked this track as racing,
                // but if lookForBetterCopy never starts an upgrade job (e.g. the
                // track is paused and no tick fires), the racing state would
                // stay set forever. Clear it after the timeout if no job took
                // over.
                let trackedId = entry.id
                let selection = playGeneration
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(QualityUpgrade.raceTimeoutSeconds * 1_000_000_000))
                    guard let self, !Task.isCancelled else { return }
                    guard self.playGeneration == selection, self.current?.id == trackedId,
                          self.upgradeFor != trackedId else { return }
                    // isRacing expires stale entries itself. Always publish the result.
                    self.racingLossless = QualityUpgrade.isRacing(trackedId)
                    guard !self.racingLossless else { return }
                    self.debugLog.record("racing state cleared: no upgrade job started", about: trackedId)
                }
            } else {
                leftover?.cancel()
            }
        } else {
            leftover?.cancel()
            if current?.id == entry.id { racingLossless = QualityUpgrade.isRacing(entry.id) }
        }
    }

    func lookForBetterCopy(_ entry: QueueEntry, codec: String, kbps: UInt32) {
        guard NetworkQuality.shared.connected, !OfflinePlaybackPolicy.isEnabled else { return }
        guard !entry.isLocal, entry.source.hasPrefix("yt:") else { return }
        let mediaId = entry.id
        // Skip automatic post-start quality replacement downloads on cellular,
        // Low Data Mode, Low Power Mode, and Battery Saver so we never fetch
        // the same song twice on constrained power or data budgets. Explicit
        // hand-requested upgrades remain allowed.
        if !NetworkQuality.shared.automaticQualityUpgradeAllowed, upgradeAskedFor?.id != mediaId,
           QualityUpgrade.shelvedFor(mediaId) == nil {
            racingLossless = false
            return
        }
        // A pinned track is held off the automatic search on purpose: the
        // listener reverted it, and an upgrade that arrives mid-playback would
        // swap them straight back onto the copy they rejected — the same
        // outcome the pin exists to prevent, arriving without being asked for.
        // Checked here rather than inside `QualityUpgrade` so the store keeps
        // one job, and so `upgradeQuality` is the only thing that can undo it.
        guard !OriginalVersion.shared.isPinned(videoId: mediaId) else {
            racingLossless = false
            return
        }
        let prefs = ResolvePrefs.current()
        // A selected lossless source remains useful on Bluetooth; the output
        // encoding is reported separately from the source format.
        if let shelved = QualityUpgrade.shelvedFor(mediaId) {
            debugLog.record("re-offering the upgrade already proved", about: mediaId)
            QualityUpgrade.onRaceStart(mediaId)
            racingLossless = true
            startUpgradeJob(entry: entry, prefs: prefs, shelved: shelved)
            return
        }
        if !QualityUpgrade.isPending(mediaId) {
            if resolvedOrigin[mediaId] == .cache {
                let playing = cachedFloor(kbps: kbps)
                let adopted = QualityUpgrade.adoptUnresolved(
                    mediaId: mediaId,
                    target: QualityUpgrade.Target(
                        title: entry.title, artist: entry.artist,
                        durationSec: duration > 0 ? Int(duration.rounded()) : nil
                    ),
                    playingCodec: codec,
                    playing: playing,
                    canSubstitute: prefs.canSubstitute
                )
                racingLossless = adopted
                if adopted {
                    debugLog.record(
                        "playing \(playing?.summary ?? "an unmeasured stream") from cache; looking for a better copy",
                        about: mediaId
                    )
                }
                guard adopted else { answerUpgradeRequest(mediaId); return }
            } else if !QualityUpgrade.couldStillUpgrade(
                mediaId: mediaId, canSubstitute: prefs.canSubstitute
            ) {
                racingLossless = QualityUpgrade.isRacing(mediaId)
                if !racingLossless { answerUpgradeRequest(mediaId) }
                return
            }
        }
        // lookAgain only consumes a pending lookup. Eligibility alone
        // does not mean there is a source actually being queried.
        guard QualityUpgrade.isPending(mediaId) else {
            if upgradeFor != mediaId { racingLossless = false; answerUpgradeRequest(mediaId) }
            return
        }
        if upgradeFor == mediaId { return }
        if QualityUpgrade.isPending(mediaId) {
            debugLog.record("looking again for a better copy", about: mediaId)
        }
        startUpgradeJob(entry: entry, prefs: prefs, shelved: nil)
    }

    /// Lets the player name the upgrade for a few seconds. Called only once the
    /// mixer has accepted the copy as the same recording.
    private func announceUpgrade(_ mediaId: String) {
        justUpgradedId = mediaId
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.justUpgradedId == mediaId { self?.justUpgradedId = nil }
        }
    }

    /// Answers a listener who asked for a better copy by hand. The search takes
    /// a while and usually ends with the song unchanged, which looks the same
    /// as nothing having been done.
    private func answerUpgradeRequest(_ mediaId: String) {
        guard let asked = upgradeAskedFor, asked.id == mediaId else { return }
        upgradeAskedFor = nil
        guard current?.id == mediaId, justUpgradedId != mediaId else { return }
        if !canUpgradeQuality {
            ToastCenter.shared.show(String(localized: "Now playing a better copy"))
        } else if QualityUpgrade.shelvedFor(mediaId) == nil {
            // One kept back for after a blend is still coming.
            let note = sourceDecisionNotes[mediaId]
            ToastCenter.shared.show(
                note.flatMap { $0 == asked.note ? nil : $0 }
                    ?? String(localized: "No verified upgrade was found. Playback continues from the original source."),
                kind: .info
            )
        }
    }

    private func cachedFloor(kbps: UInt32) -> QualityUpgrade.Format? {
        let codec = nerd?.codec
        guard kbps > 0 || codec != nil else { return nil }
        return QualityUpgrade.Format(codec: codec, kbps: kbps > 0 ? Int(kbps) : nil,
            lossless: QualityUpgrade.Format.isLosslessCodec(codec))
    }

    private func startUpgradeJob(
        entry: QueueEntry, prefs: ResolvePrefs, shelved: QualityUpgrade.Candidate?
    ) {
        guard !OfflinePlaybackPolicy.isEnabled else {
            QualityUpgrade.forget(entry.id)
            racingLossless = false
            return
        }
        let mediaId = entry.id
        upgradeJobID &+= 1
        let jobID = upgradeJobID
        upgradeFor = mediaId
        let generation = playGeneration
        // The account session this job started under. An account or channel
        // switch moves the epoch, and every guard below fails closed on it the
        // same way they do on a track change: a stream URL and its headers were
        // minted under the old identity and must not be installed under the new
        // one, even when the queue and the track are unchanged.
        let accountGeneration = PageSession.generation()
        racingLossless = true
        let eng = engine
        let log = debugLog

        // Watchdog: if the upgrade job has not finished within the timeout,
        // force-clear the racing state so the UI never shows "Checking for
        // better audio…" forever. Cancelled by the job's own defer on normal
        // completion; fires only when the job hangs (e.g. a network call that
        // never returns, or a mixer confirmation that never arrives).
        let watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(QualityUpgrade.raceTimeoutSeconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            guard self.upgradeJobID == jobID, self.upgradeFor == mediaId else { return }
            // Cancel the hung task first, then release the references.
            self.qualityUpgradeTask?.cancel()
            self.upgradeFor = nil
            self.qualityUpgradeTask = nil
            QualityUpgrade.onRaceEnd(mediaId)
            if self.current?.id == mediaId {
                self.racingLossless = false
            }
            self.answerUpgradeRequest(mediaId)
            log.record("upgrade lookup timed out; racing state cleared", about: mediaId)
        }

        qualityUpgradeTask?.cancel()
        qualityUpgradeTask = Task.detached(priority: .utility) { [weak self] in
            let better: QualityUpgrade.Candidate?
            if let shelved {
                better = shelved
            } else {
                better = await QualityUpgrade.lookAgain(
                    mediaId: mediaId,
                    playingDurationSec: await MainActor.run { [weak self] () -> Int? in
                        guard let self, self.duration > 0 else { return nil }
                        return Int(self.duration.rounded())
                    },
                    search: {
                        let playing = await MainActor.run { [weak self] () -> QualityUpgrade.Format? in
                            guard let self else { return nil }
                            let kbps = self.nerd?.kbps ?? 0
                            let codec = self.nerd?.codec
                            return QualityUpgrade.Format(codec: codec, kbps: kbps > 0 ? Int(kbps) : nil,
                                lossless: QualityUpgrade.Format.isLosslessCodec(codec))
                        }
                        let dur = await MainActor.run { [weak self] () -> Int? in
                            guard let self, self.duration > 0 else { return nil }
                            return Int(self.duration.rounded())
                        }
                        guard let hit = await Self.resolveSubstitute(
                            entry, prefs: prefs, waitForAll: true, playingDurationSec: dur, playing: playing
                        ) else { return nil }
                        let format = hit.format
                        let allowsLosslessSources = await MainActor.run { PlaybackCodecCapabilities.shared.allowLosslessSources }
                        if format.lossless && !allowsLosslessSources { return nil }
                        guard QualityUpgrade.worthSwapping(format, playing: playing) else {
                            return nil
                        }
                        if let dur, !QualityUpgrade.sameRecordingAs(hit.durationSec, dur),
                           hit.durationSec != nil {
                            return nil
                        }
                        return hit.asCandidate()
                    }
                )
            }
            defer {
                watchdog.cancel()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.upgradeJobID == jobID, self.playGeneration == generation else { return }
                    if self.upgradeFor == mediaId {
                        self.upgradeFor = nil
                        self.qualityUpgradeTask = nil
                    }
                    QualityUpgrade.onRaceEnd(mediaId)
                    if self.current?.id == mediaId {
                        self.racingLossless = QualityUpgrade.isRacing(mediaId)
                    }
                    self.answerUpgradeRequest(mediaId)
                }
            }
            let moment = await MainActor.run { [weak self] () -> String in
                guard let self, self.playGeneration == generation,
                      PageSession.generation() == accountGeneration else { return "gone" }
                if self.current?.id == mediaId { return "current" }
                if self.nextEntry?.id == mediaId { return "next" }
                return "gone"
            }
            guard let better else {
                await MainActor.run { [weak self] in
                    guard let self, self.playGeneration == generation,
                          PageSession.generation() == accountGeneration, self.current?.id == mediaId else { return }
                    self.sourceDecisionNotes[mediaId] = String(localized: "No verified upgrade was found. Playback continues from the original source.")
                }
                return
            }
            let allowsLosslessSources = await MainActor.run { PlaybackCodecCapabilities.shared.allowLosslessSources }
            guard !better.format.lossless || allowsLosslessSources else { return }
            switch moment {
            case "current":
                await self?.performSwap(
                    mediaId: mediaId, stream: better, entry: entry,
                    generation: generation, accountGeneration: accountGeneration, engine: eng, log: log
                )
            case "next":
                await self?.installUpgradedIncoming(
                    mediaId: mediaId, stream: better, entry: entry,
                    generation: generation, accountGeneration: accountGeneration, engine: eng, log: log
                )
            default:
                QualityUpgrade.shelve(mediaId, stream: better)
                log.record("upgrade proved but the queue moved on; shelved", about: mediaId)
            }
        }
    }

    nonisolated private func installUpgradedIncoming(
        mediaId: String,
        stream: QualityUpgrade.Candidate,
        entry: QueueEntry,
        generation: UInt64,
        accountGeneration: Int64,
        engine: PlayerEngine,
        log: PlaybackDebugLog
    ) async {
        let path: String?
        if stream.url.hasPrefix("/") || stream.url.hasPrefix("file:") {
            let local = stream.url.hasPrefix("file:")
                ? (URL(string: stream.url)?.path ?? stream.url)
                : stream.url
            path = FileManager.default.fileExists(atPath: local) ? local : nil
        } else {
            path = try? await Self.streamViaKtor(
                videoId: "\(mediaId)#\(QualityUpgrade.upgraded)",
                url: stream.url,
                headers: stream.headers, codec: stream.format.codec ?? "unknown", kbps: stream.format.kbps ?? 0,
                durationSeconds: stream.durationSec
            )
        }
        guard let path else {
            QualityUpgrade.forget(mediaId)
            log.record("upgrade audition failed", about: mediaId)
            return
        }
        guard await RecordingIdentityVerifier.matches(videoId: mediaId, candidate: path, allowTimingEdits: entry.isVideo) else {
            guard !Task.isCancelled else { return }
            QualityUpgrade.refuseUpgrades(mediaId); QualityUpgrade.forget(mediaId)
            await StreamFileCache.shared.forget(videoId: "\(mediaId)#\(QualityUpgrade.upgraded)")
            log.record("queued replacement rejected: decoded audio does not verify against the selected YouTube recording", about: mediaId)
            return
        }
        let allowsLosslessSources = await MainActor.run { PlaybackCodecCapabilities.shared.allowLosslessSources }
        guard !stream.format.lossless || allowsLosslessSources else { return }
        let context = await MainActor.run { () -> (String, String, String, String, Bool, Double, [String: String], Bool)? in
            guard self.playGeneration == generation, PageSession.generation() == accountGeneration,
                  self.nextEntry?.id == mediaId else { return nil }
            let outgoing = self.loadedSourcePath ?? ""
            guard !outgoing.isEmpty else { return nil }
            let outgoingId = self.current?.id ?? ""
            let album = !self.shuffleEnabled && (self.current?.sameAlbum(as: entry) ?? false)
            let outgoingDuration = self.duration > 0
                ? self.duration : (self.current?.durationSeconds ?? 0)
            let useAutomix = self.automixEnabled && !self.karaokeEnabled
            return (
                outgoing, outgoingId, self.current?.itemText ?? "", entry.itemText, album,
                outgoingDuration, self.loadedSourceHeaders, useAutomix
            )
        }
        guard let (outgoing, outgoingId, outgoingText, incomingText, album, outgoingDuration, outgoingHeaders, useAutomix) = context else {
            let nowPlaying = await MainActor.run {
                self.playGeneration == generation && PageSession.generation() == accountGeneration &&
                    self.current?.id == mediaId
            }
            if nowPlaying {
                var local = stream
                local.url = path
                await performSwap(
                    mediaId: mediaId, stream: local, entry: entry,
                    generation: generation, accountGeneration: accountGeneration, engine: engine, log: log
                )
            } else {
                var local = stream
                local.url = path
                QualityUpgrade.shelve(mediaId, stream: local)
                log.record("upgrade proved but the queue moved on; shelved", about: mediaId)
            }
            return
        }
        let fade = Double(PlatformSettings.shared.getInt(key: "crossfade_seconds", default: 0))
        let incomingDuration = entry.durationSeconds > 0
            ? entry.durationSeconds : Double(stream.durationSec ?? 0)
        // Respect Automix off / Karaoke on / background power policy: never
        // invoke the native Automix ML planner when Automix is disabled, and
        // preserve an equal-power safety overlap when Automix is enabled but
        // uncached ML analysis is deferred by the power policy.
        let plan: TransitionPlanRec?
        if useAutomix && AnalysisResourceGovernor.shared.allowsUncachedAnalysis {
            let allowEffects = self.pacing.allowsEffect(for: TransitionPair(outgoing: outgoingId, incoming: mediaId))
            plan = await AnalysisTurns.take {
                engine.planAutomix(
                    outgoingPath: outgoing,
                    incomingPath: path,
                    outgoingText: outgoingText,
                    incomingText: incomingText,
                    albumSequential: album,
                    crossfadeSeconds: fade,
                    outgoingDurationSeconds: outgoingDuration,
                    incomingDurationSeconds: incomingDuration,
                    outgoingHeaders: outgoingHeaders,
                    // The queued replacement is a local file by this point.
                    incomingHeaders: [:],
                    allowEffects: allowEffects
                )
            }
        } else if useAutomix {
            let safetyFade = album ? 4.0 : min(
                8.0,
                outgoingDuration > 0 ? outgoingDuration / 3 : 8.0,
                incomingDuration > 0 ? incomingDuration / 3 : 8.0
            )
            let fallback = TransitionPlanRec(
                style: .equalPower, bassSwap: false, bassSwapFraction: 0.7,
                filterSweep: 0, vocalOverlap: 0, fadeSeconds: safetyFade,
                outgoingHoldSeconds: 0,
                transitionEndSeconds: 0, cueSeconds: 0, playbackRate: 1,
                bedFraction: 0, bedGainDb: 0, dipDepth: 0, dipWidth: 0,
                postGlideSeconds: 0, outgoingDurationSeconds: outgoingDuration,
                reason: "safety:"
            )
            plan = constrainAutomixPlanForSources(
                plan: fallback,
                outgoingSource: outgoing,
                incomingSource: path,
                outgoingDuration: outgoingDuration,
                incomingDuration: incomingDuration
            )
        } else {
            plan = nil
        }
        let target = await MainActor.run { () -> (PlaybackLoadSubmissionGate, UInt64)? in
            guard self.playGeneration == generation, PageSession.generation() == accountGeneration,
                  self.nextEntry?.id == mediaId,
                  self.loadedSourcePath == outgoing else { return nil }
            self.queueNextRevision &+= 1
            self.loadSubmissionGate.setQueueRevision(self.queueNextRevision)
            self.sourceHeadersByPath[path] = [:]
            return (self.loadSubmissionGate, self.queueNextRevision)
        }
        guard let (gate, revision) = target else { return }
        do {
            guard try gate.performIfCurrent(generation: generation, revision: revision, {
                // The gate checks the track generation and queue revision; the
                // account epoch is checked here because a switch moves neither.
                guard PageSession.generation() == accountGeneration else { throw CancellationError() }
                if let plan { self.pacing.note(plan.style, for: TransitionPair(outgoing: outgoingId, incoming: mediaId)) }
                return try engine.queueNextIfCurrent(request: LoadRequest(
                    source: path,
                    title: entry.title,
                    artist: entry.artist,
                    startSeconds: plan?.cueSeconds ?? 0,
                    plan: plan,
                    headers: stream.headers,
                    claimedKbps: Swift.UInt32(stream.format.kbps ?? 0),
                    loudnessDb: nil,
                    durationSeconds: entry.durationSeconds > 0 ? entry.durationSeconds : stream.durationSec.map(Double.init)
                ), expectedSource: outgoing)
            }) != nil else { return }
        } catch {
            var local = stream
            local.url = path
            QualityUpgrade.shelve(mediaId, stream: local)
            log.record("upgrade could not join the blend", about: mediaId)
            return
        }
        await StreamFileCache.shared.markRecordingVerified(mediaID: mediaId, cacheKey: "\(mediaId)#\(QualityUpgrade.upgraded)", sourcePath: path)
        await MainActor.run { [weak self] in
            guard let self, self.playGeneration == generation,
                  PageSession.generation() == accountGeneration, self.nextEntry?.id == mediaId else { return }
            if let plan { self.adoptAutomixPlan(plan) }
            self.resolvedOrigin[mediaId] = .substitute
            self.standInSources[mediaId] = nil
        }
        QualityUpgrade.unshelve(mediaId)
        log.record("upgrade joined the blend as \(stream.format.summary)", about: mediaId)
    }

    nonisolated private func performSwap(
        mediaId: String,
        stream: QualityUpgrade.Candidate,
        entry: QueueEntry,
        generation: UInt64,
        accountGeneration: Int64,
        engine: PlayerEngine,
        log: PlaybackDebugLog
    ) async {
        let snapshot = await MainActor.run { () -> (Double, Double, Bool, Double)? in
            guard self.playGeneration == generation, PageSession.generation() == accountGeneration,
                  self.current?.id == mediaId,
                  !stream.format.lossless || PlaybackCodecCapabilities.shared.allowLosslessSources else { return nil }
            let planned = self.pendingAutomixPlan?.fadeSeconds ?? 0
            // No plan yet still means a blend is coming. Eight seconds is the
            // plain-crossfade floor, and a swap inside that window is the cut.
            let fade = self.automixEnabled ? max(planned, 8) : planned
            return (self.position, self.duration, self.smartMixInProgress, fade)
        }
        guard let (pos, dur, mixing, fade) = snapshot else {
            QualityUpgrade.shelve(mediaId, stream: stream)
            log.record("upgrade proved but the queue moved on; shelved", about: mediaId)
            return
        }
        let horizon = max(QualityUpgrade.minRemaining, fade + 6)
        if mixing || (dur > 0 && dur - pos < horizon) {
            QualityUpgrade.shelve(mediaId, stream: stream)
            log.record(
                mixing
                    ? "upgrade shelved: a crossfade was still running"
                    : "upgrade held: the blend starts inside \(Int(horizon))s",
                about: mediaId
            )
            return
        }
        QualityUpgrade.beginAudition(mediaId)
        let warmed: String?
        if stream.url.hasPrefix("/") || stream.url.hasPrefix("file:") {
            let path = stream.url.hasPrefix("file:")
                ? (URL(string: stream.url)?.path ?? stream.url)
                : stream.url
            warmed = FileManager.default.fileExists(atPath: path) ? path : nil
        } else {
            warmed = try? await Self.streamViaKtor(
                videoId: "\(mediaId)#\(QualityUpgrade.upgraded)",
                url: stream.url,
                headers: stream.headers, codec: stream.format.codec ?? "unknown", kbps: stream.format.kbps ?? 0,
                durationSeconds: stream.durationSec
            )
        }
        QualityUpgrade.endAudition(mediaId)
        guard let path = warmed else {
            QualityUpgrade.forget(mediaId)
            log.record("upgrade audition failed", about: mediaId)
            return
        }
        guard await RecordingIdentityVerifier.matches(videoId: mediaId, candidate: path, allowTimingEdits: entry.isVideo) else {
            guard !Task.isCancelled else { return }
            QualityUpgrade.refuseUpgrades(mediaId); QualityUpgrade.forget(mediaId)
            await StreamFileCache.shared.forget(videoId: "\(mediaId)#\(QualityUpgrade.upgraded)")
            log.record("replacement rejected: decoded audio does not verify against the selected YouTube recording", about: mediaId)
            await MainActor.run { [weak self] in
                guard let self, self.playGeneration == generation,
                      PageSession.generation() == accountGeneration, self.current?.id == mediaId else { return }
                self.sourceDecisionNotes[mediaId] = String(localized: "The alternative audio did not match the selected recording. Playback continues from the original.")
                self.racingLossless = false
            }
            return
        }
        let again = await MainActor.run { () -> (Double, Bool, Double?, String?)? in
            guard self.playGeneration == generation, PageSession.generation() == accountGeneration,
                  self.current?.id == mediaId else { return nil }
            if self.smartMixInProgress { return nil }
            return (
                self.position, self.isPlaying, self.currentLoudnessDb,
                self.loadedSourcePath
            )
        }
        guard let (nowPos, playing, loudnessDb, priorSource) = again else {
            QualityUpgrade.shelve(mediaId, stream: stream)
            log.record("upgrade proved but the queue moved on; shelved", about: mediaId)
            return
        }
        if dur > 0 && dur - nowPos < horizon {
            QualityUpgrade.shelve(mediaId, stream: stream)
            return
        }
        // Low-energy swap placement: defer swap execution to the next local energy
        // dip in the audio curve (within 0.1–2.0s) so the 550ms crossfade begins at
        // the valley, making the seam inaudible.
        var effectivePos = nowPos
        if playing, let currentSource = priorSource {
            if let dipTime = engine.nextEnergyDip(source: currentSource, positionSeconds: nowPos) {
                let delay = dipTime - nowPos
                if delay >= 0.1 && delay <= 2.0 {
                    log.record("delaying swap by \(Int(delay * 1000))ms for energy dip at \(Int(dipTime * 1000))ms", about: mediaId)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    let stillValid = await MainActor.run { () -> Double? in
                        guard self.playGeneration == generation, PageSession.generation() == accountGeneration,
                              self.current?.id == mediaId, self.isPlaying else { return nil }
                        return self.position
                    }
                    guard let updatedPos = stillValid else {
                        QualityUpgrade.shelve(mediaId, stream: stream)
                        return
                    }
                    effectivePos = updatedPos
                }
            }
        }
        // Frozen before the concurrent work below: capturing the `var` itself
        // in `MainActor.run` is a Swift 6 error.
        let swapPos = effectivePos
        do {
            // Same track, better source: the engine opens the replacement and
            // equal-power crossfades into it *in place* (upstream
            // `swapCurrentToVersion`) instead of reloading the track. A reload
            // stops the voice, opens the file and seeks — which is heard as a
            // hole in the song — and it cannot align the two copies, so even a
            // fade would double the vocal.
            //
            // `startSeconds` is ignored on this path on purpose: the caller
            // only knows the audible playhead, which trails the decoder by the
            // whole output ring, and the engine is the only side that knows
            // where the samples it is about to replace actually are.
            let gate = await MainActor.run { self.loadSubmissionGate }
            try Task.checkCancellation()
            guard let info = try gate.performIfCurrent(generation: generation, {
                // The gate checks the track generation; the account epoch is
                // checked here because a switch does not move the track one.
                guard PageSession.generation() == accountGeneration else { throw CancellationError() }
                return try engine.swapSourceIfCurrent(
                    request: LoadRequest(
                        source: path,
                        title: entry.title,
                        artist: entry.artist,
                        startSeconds: swapPos,
                        plan: nil,
                        headers: stream.headers,
                        claimedKbps: Swift.UInt32(stream.format.kbps ?? 0),
                        // Same recording, new file: the figure belongs to the track,
                        // not the URL, so the upgrade keeps the current correction
                        // instead of dropping to unity mid-song.
                        loudnessDb: loudnessDb,
                        // And the same for its length — a swap continues a track
                        // that is already playing, so the current entry's figure is
                        // the right one.
                        durationSeconds: entry.durationSeconds > 0 ? entry.durationSeconds : stream.durationSec.map(Double.init)
                    ),
                    crossfadeSeconds: QualityUpgrade.swapCrossfadeSeconds,
                    expectedSource: priorSource ?? ""
                )
            }) else { return }
            log.record("upgrade candidate opened; waiting for mixer acceptance", about: mediaId)
            let accepted = await PlaybackSwapConfirmation.wait(
                isCurrent: {
                    await MainActor.run {
                        self.playGeneration == generation && PageSession.generation() == accountGeneration &&
                            self.current?.id == mediaId &&
                            (self.state == .playing || self.state == .paused)
                    }
                },
                outcome: { engine.sourceSwapOutcome(source: info.source) }
            )
            guard let accepted else { return }
            guard accepted == true else {
                QualityUpgrade.refuseUpgrades(mediaId)
                QualityUpgrade.forget(mediaId)
                await MainActor.run {
                    guard self.playGeneration == generation, PageSession.generation() == accountGeneration,
                          self.current?.id == mediaId else { return }
                    self.nerd = engine.nerdStats()
                    self.racingLossless = false
                }
                log.record("quality upgrade rejected by mixer; original source remains active", about: mediaId)
                await MainActor.run { [weak self] in
                    guard let self, self.playGeneration == generation,
                          PageSession.generation() == accountGeneration, self.current?.id == mediaId else { return }
                    self.sourceDecisionNotes[mediaId] = String(localized: "The alternative audio did not match the current recording closely enough.")
                }
                return
            }
            await StreamFileCache.shared.markRecordingVerified(mediaID: mediaId, cacheKey: "\(mediaId)#\(QualityUpgrade.upgraded)", sourcePath: path)
            await MainActor.run {
                guard self.playGeneration == generation, PageSession.generation() == accountGeneration,
                      self.current?.id == mediaId else { return }
                QualityUpgrade.unshelve(mediaId)
                QualityUpgrade.force(mediaId, stream: stream)
                self.engineLoadedId = entry.id
                self.loadedSourcePath = info.source
                self.loadedSourceHeaders = stream.headers
                self.resolvedOrigin[mediaId] = .substitute
                self.standInSources[mediaId] = nil
                self.duration = info.durationSeconds
                // The playhead is continuous across a swap; the engine keeps it.
                self.position = engine.positionSeconds()
                self.positionSampledAt = Date()
                self.nerd = engine.nerdStats()
                self.racingLossless = false
                self.announceUpgrade(mediaId)
                // No syncEngineQueueNext here on purpose: the armed blend
                // survives the swap untouched — the mixer renders the current
                // voice (now the new file, same recording, aligned), and the
                // baked-in plan still applies. Re-arming would clear the
                // pending blend and re-resolve/re-plan from scratch; a swap
                // landing near the track's end would then miss the transition
                // and cut at EOS instead of blending.
                log.record(
                    "upgraded to \(stream.format.summary) in place at \(Int(swapPos * 1000))ms",
                    about: mediaId
                )
            }
        } catch is CancellationError {
            return
        } catch EngineError.LoadFailed(let message)
            where message.contains("transition is already running") {
            // A crossfade reached the engine before the swap did. That is a
            // race, not a verdict — keep the candidate and try again instead of
            // writing the track off.
            QualityUpgrade.shelve(mediaId, stream: stream)
            log.record("upgrade deferred: \(message)", about: mediaId)
        } catch {
            QualityUpgrade.refuseUpgrades(mediaId)
            QualityUpgrade.forget(mediaId)
            var explanation = String(localized: "The alternative stream could not be opened; the original source remains active.")
            if case EngineError.LoadFailed(let detail) = error, detail.contains("PCM alignment") {
                explanation = String(localized: "The alternative recording could not be safely aligned; the original source remains active.")
            }
            let note = explanation
            await MainActor.run { [weak self] in
                guard let self, self.playGeneration == generation,
                      PageSession.generation() == accountGeneration, self.current?.id == mediaId else { return }
                self.sourceDecisionNotes[mediaId] = note
            }
            log.record("upgrade refused; original source remains active", about: mediaId)
        }
    }
}
