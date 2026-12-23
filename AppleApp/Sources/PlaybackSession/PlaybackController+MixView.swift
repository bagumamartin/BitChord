import Foundation
import BitChordShared

/// The running or next planned Automix blend, for the scrubber and mix view.
///
/// The view is built off the main actor: the pair's layout comes from the
/// engine's `mixPairInfo` (analysis-cache reads only) and each deck's
/// three-band waveform is decoded through `MusicAnalysisQueue` so the
/// resource governor's pacing applies. Nothing decodes while the view is not
/// wanted, and a finished blend's view stays up until the caller says
/// otherwise.
///
/// What the view is built from, kept by `PlaybackController`.
@MainActor
final class MixViewSession {
    var wanted = false
    var generation: UInt64 = 0
    var pollTask: Task<Void, Never>?
    var buildTask: Task<Void, Never>?
    var buildKey: String?
    var lastFingerprint = ""
    var lastBuildAt = Date.distantPast
    /// The last adopted plan's pair, captured whether or not the view is
    /// wanted, so a view opened mid-blend still has the outgoing side.
    var lastPlanContext: MixPairContext?
    /// The blend that just started, captured before `beginSmartMixIfNeeded`
    /// clears the plan and the entry has already flipped.
    var runningPlan: TransitionPlanRec?
    var runningOutgoingEntry: QueueEntry?
    var runningOutgoingSource = ""
    var runningOutgoingHeaders: [String: String] = [:]
    var runningOutgoingDuration: Double = 0
    /// The cache key of the blend view currently held after its blend ended.
    var blendViewKey: String?
    var build: MixBuildState?
    var cache: [String: CachedMixPair] = [:]
    var cacheOrder: [String] = []
}

struct CachedMixPair {
    let info: MixPairInfoRec
    let outWave: MixWaveformRec
    let inWave: MixWaveformRec
}

@MainActor
final class MixBuildState {
    let context: MixPairContext
    var info: MixPairInfoRec?
    var outWave: MixWaveformRec?
    var inWave: MixWaveformRec?
    var outState: MixDeck.Wave = .loading
    var inState: MixDeck.Wave = .loading

    init(context: MixPairContext) {
        self.context = context
    }
}

struct MixPairContext {
    var outgoingEntry: QueueEntry
    var incomingEntry: QueueEntry
    var outgoingSource: String
    var incomingSource: String
    var outgoingHeaders: [String: String]
    var incomingHeaders: [String: String]
    /// All prefetched headers by source, so the background build can resolve
    /// the planned incoming's file and its credentials.
    var sourceHeaders: [String: [String: String]]
    var outgoingDuration: Double
    var incomingDuration: Double
    var plan: TransitionPlanRec
    var running: Bool

    var pairKey: String {
        // By entry, not by file: a planned pair has no incoming file yet, and
        // it is the same pair once the blend runs.
        "\(outgoingEntry.id)->\(incomingEntry.id)|\(Self.planFingerprint(plan))"
    }

    static func planFingerprint(_ plan: TransitionPlanRec) -> String {
        [
            String(describing: plan.style), "\(plan.fadeSeconds)", "\(plan.cueSeconds)",
            "\(plan.transitionEndSeconds)", "\(plan.playbackRate)", "\(plan.bassSwap)",
            "\(plan.bassSwapFraction)", "\(plan.bedFraction)", "\(plan.bedGainDb)",
            "\(plan.outgoingHoldSeconds)", "\(plan.effectSeconds)", "\(plan.effectStartSeconds)",
            "\(plan.loopmixTotalBars)", "\(plan.loopmixOutLoopStart)", "\(plan.loopmixOutLoopEnd)",
            "\(plan.loopmixInLoopStart)", "\(plan.loopmixInLoopEnd)", "\(plan.loopmixFold)",
            plan.reason,
        ].joined(separator: "|")
    }
}

/// Hands a value out of a `@Sendable` closure without a data race.
private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private enum WaveResult {
    case ready(MixWaveformRec)
    case unavailable
    /// The governor had no slot; keep the deck loading and retry on a poll.
    case deferred
}

extension PlaybackController {
    /// The live blend's clock, read from the engine; nil when none is running.
    func mixBeat() -> MixBeat? {
        guard let state = engine.mixState() else { return nil }
        return MixBeat(
            progress: state.progress,
            fadeSeconds: state.fadeSeconds,
            beatSeconds: state.beatSeconds,
            sinceBeat: state.sinceBeat,
            playing: state.playing,
            readAt: Date()
        )
    }

    /// The mix view is on screen. Waveforms are only read while it is.
    func setMixViewWanted(_ wanted: Bool) {
        let session = mixViewSession
        session.wanted = wanted
        session.generation &+= 1
        if !wanted {
            session.pollTask?.cancel()
            session.pollTask = nil
            session.buildTask?.cancel()
            session.buildTask = nil
            session.buildKey = nil
            session.build = nil
            session.blendViewKey = nil
            mixView = nil
            return
        }
        refreshMixView(session: session)
        startMixViewPoll(session: session)
    }

    // ---- Refresh triggers -------------------------------------------------

    /// A new plan was adopted. Captured even when the view is closed, so a
    /// view opened mid-blend still knows the outgoing side; refreshed only
    /// while the view is up and no finished blend is being held.
    func noteMixViewPlan(_ plan: TransitionPlanRec) {
        let session = mixViewSession
        guard let outgoing = current else { return }
        session.lastPlanContext = MixPairContext(
            outgoingEntry: outgoing,
            incomingEntry: upNextEntry ?? outgoing,
            outgoingSource: loadedSourcePath ?? "",
            incomingSource: "",
            outgoingHeaders: loadedSourceHeaders,
            incomingHeaders: [:],
            sourceHeaders: sourceHeadersByPath,
            outgoingDuration: duration,
            incomingDuration: upNextEntry?.durationSeconds ?? 0,
            plan: plan,
            running: false
        )
        if session.wanted, session.blendViewKey == nil {
            refreshMixView(session: session)
        }
    }

    /// The blend just started. Called from `beginSmartMixIfNeeded` before it
    /// clears the plan — the current entry has already flipped to the
    /// incoming track, so the outgoing side comes from the last adopted
    /// plan's context.
    func mixViewBlendStarted(plan: TransitionPlanRec) {
        let session = mixViewSession
        let previous = session.lastPlanContext
        session.runningPlan = plan
        session.runningOutgoingEntry = previous?.outgoingEntry
            ?? (queue.indices.contains(playingIndex - 1) ? queue[playingIndex - 1] : current)
        session.runningOutgoingSource = previous?.outgoingSource ?? ""
        session.runningOutgoingHeaders = previous?.outgoingHeaders ?? [:]
        session.runningOutgoingDuration = previous?.outgoingDuration ?? duration
        // The engine reports the blend a mixer pass later; the poll sees it.
        session.blendViewKey = nil
    }

    /// A handoff that is not a real mix: no running blend to hold.
    func mixViewBlendEnded() {
        let session = mixViewSession
        session.runningPlan = nil
        session.runningOutgoingEntry = nil
        session.runningOutgoingSource = ""
        session.runningOutgoingHeaders = [:]
        session.runningOutgoingDuration = 0
    }

    // ---- Polling ------------------------------------------------------------

    private func startMixViewPoll(session: MixViewSession) {
        session.pollTask?.cancel()
        session.pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                self.pollMixView(session: session)
            }
        }
    }

    private func mixViewFingerprint() -> String {
        let blend = engine.mixState()
        let plan = pendingAutomixPlan.map { MixPairContext.planFingerprint($0) } ?? ""
        return [
            current?.id ?? "", upNextEntry?.id ?? "", plan, "\(playingIndex)",
            blend.map { "\($0.outgoingSource)->\($0.incomingSource)" } ?? "",
        ].joined(separator: "|")
    }

    private func pollMixView(session: MixViewSession) {
        guard session.wanted else { return }
        let fingerprint = mixViewFingerprint()
        if fingerprint != session.lastFingerprint {
            session.lastFingerprint = fingerprint
            refreshMixView(session: session)
            return
        }
        // A waveform the governor deferred stays loading; give it another
        // attempt now and then while the view is up.
        if session.buildKey == nil,
           let build = session.build,
           build.outState == .loading || build.inState == .loading,
           Date().timeIntervalSince(session.lastBuildAt) > 2 {
            startBuild(session: session, context: build.context)
        }
    }

    // ---- Building -----------------------------------------------------------

    private func refreshMixView(session: MixViewSession) {
        guard session.wanted else { return }
        if let blend = engine.mixState() {
            let key = "\(blend.outgoingSource)->\(blend.incomingSource)"
            if session.blendViewKey == key, mixView != nil || session.buildKey != nil {
                return // already shown, or on its way
            }
            guard let context = runningContext(blend: blend, session: session) else { return }
            session.blendViewKey = key
            startBuild(session: session, context: context)
            return
        }
        if session.blendViewKey != nil {
            // After the blend: keep the last view until the caller says not
            // wanted.
            return
        }
        if smartMixInProgress, mixView != nil {
            // A blend just started; the engine's reading lags the handoff by
            // a mixer pass. Keep what is up and let the poll pick it up.
            return
        }
        guard let context = plannedContext() else {
            session.generation &+= 1
            session.buildTask?.cancel()
            session.buildKey = nil
            session.build = nil
            mixView = nil
            return
        }
        if session.buildKey == context.pairKey {
            return
        }
        startBuild(session: session, context: context)
    }

    private func plannedContext() -> MixPairContext? {
        guard let plan = pendingAutomixPlan,
              let outgoing = current,
              let incoming = upNextEntry else { return nil }
        return MixPairContext(
            outgoingEntry: outgoing,
            incomingEntry: incoming,
            outgoingSource: loadedSourcePath ?? "",
            incomingSource: "",
            outgoingHeaders: loadedSourceHeaders,
            incomingHeaders: [:],
            sourceHeaders: sourceHeadersByPath,
            outgoingDuration: duration,
            incomingDuration: incoming.durationSeconds,
            plan: plan,
            running: false
        )
    }

    private func runningContext(blend: MixStateRec, session: MixViewSession) -> MixPairContext? {
        guard let plan = session.runningPlan ?? session.lastPlanContext?.plan,
              let incoming = current,
              let outgoing = session.runningOutgoingEntry ?? session.lastPlanContext?.outgoingEntry
        else { return nil }
        return MixPairContext(
            outgoingEntry: outgoing,
            incomingEntry: incoming,
            outgoingSource: blend.outgoingSource.isEmpty
                ? session.runningOutgoingSource : blend.outgoingSource,
            incomingSource: blend.incomingSource,
            outgoingHeaders: session.runningOutgoingHeaders,
            incomingHeaders: loadedSourceHeaders,
            sourceHeaders: sourceHeadersByPath,
            outgoingDuration: session.runningOutgoingDuration > 0
                ? session.runningOutgoingDuration : duration,
            incomingDuration: duration,
            plan: plan,
            running: true
        )
    }

    private func startBuild(session: MixViewSession, context: MixPairContext) {
        session.buildTask?.cancel()
        session.generation &+= 1
        let generation = session.generation
        let key = context.pairKey
        session.lastBuildAt = Date()
        if let cached = session.cache[key] {
            session.buildKey = nil
            session.build = nil
            publishBuild(
                session: session, generation: generation, context: context,
                info: cached.info, outWave: cached.outWave, inWave: cached.inWave,
                outState: .ready, inState: .ready
            )
            return
        }
        session.buildKey = key
        let build = MixBuildState(context: context)
        session.build = build
        publishBuild(session: session, generation: generation, build: build)
        let engine = self.engine
        let crossfade = Double(PlatformSettings.shared.getInt(key: "crossfade_seconds", default: 0))
        session.buildTask = Task.detached(priority: .userInitiated) { [weak self] in
            var context = context
            // The planned pair's incoming file is the request the engine has
            // armed; its headers come with it.
            if context.incomingSource.isEmpty {
                if let pending = engine.pendingTrack(),
                   pending.title == context.incomingEntry.title,
                   pending.artist == context.incomingEntry.artist {
                    context.incomingSource = pending.source
                    context.incomingHeaders = context.sourceHeaders[pending.source] ?? [:]
                }
            }
            guard !Task.isCancelled else { return }
            guard !context.outgoingSource.isEmpty, !context.incomingSource.isEmpty else {
                // The next track is not armed yet. Its deck stays loading and
                // the poll tries again.
                await MainActor.run { self?.finishBuild(session: session, build: build) }
                return
            }
            let info = mixPairInfo(
                outgoingSource: context.outgoingSource,
                incomingSource: context.incomingSource,
                plan: context.plan,
                outgoingDuration: context.outgoingDuration,
                incomingDuration: context.incomingDuration,
                crossfadeSeconds: crossfade
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.publishInfo(session: session, generation: generation, build: build, info: info)
            }
            let outWave = await Self.decodeWave(
                source: context.outgoingSource,
                from: info.outWaveStart, to: info.outWaveEnd,
                headers: context.outgoingHeaders,
                key: "out-\(context.outgoingSource)"
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.publishWave(session: session, generation: generation, build: build,
                                   wave: outWave, deck: .outgoing)
            }
            let inWave = await Self.decodeWave(
                source: context.incomingSource,
                from: info.inWaveStart, to: info.inWaveEnd,
                headers: context.incomingHeaders,
                key: "in-\(context.incomingSource)"
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.publishWave(session: session, generation: generation, build: build,
                                   wave: inWave, deck: .incoming)
                self?.buildFinished(session: session, generation: generation, build: build)
            }
        }
    }

    /// Decodes one deck's waveform region through the analysis queue, so the
    /// governor's concurrency and priority apply. Nothing here runs once the
    /// build is cancelled; the blocking decode itself finishes and its result
    /// is discarded.
    private static func decodeWave(
        source: String, from: Double, to: Double,
        headers: [String: String], key: String
    ) async -> WaveResult {
        let box = LockedBox<MixWaveformRec?>()
        let ran = await MusicAnalysisQueue.shared.perform(key: "mix-view-wave-\(key)") {
            box.set(mixWaveform(source: source, fromSeconds: from, toSeconds: to, headers: headers))
            return true
        }
        guard ran else { return .deferred }
        guard let wave = box.get() ?? nil else { return .unavailable }
        return .ready(wave)
    }

    // ---- Publishing (main actor) --------------------------------------------

    private func publishInfo(
        session: MixViewSession, generation: UInt64, build: MixBuildState, info: MixPairInfoRec
    ) {
        guard session.wanted, generation == session.generation, session.build === build else { return }
        build.info = info
        publishBuild(session: session, generation: generation, build: build)
    }

    private enum Deck { case outgoing, incoming }

    private func publishWave(
        session: MixViewSession, generation: UInt64, build: MixBuildState,
        wave: WaveResult, deck: Deck
    ) {
        guard session.wanted, generation == session.generation, session.build === build else { return }
        switch deck {
        case .outgoing:
            switch wave {
            case .ready(let value): build.outWave = value; build.outState = .ready
            case .unavailable: build.outState = .unavailable
            case .deferred: break // stays loading; the poll retries
            }
        case .incoming:
            switch wave {
            case .ready(let value): build.inWave = value; build.inState = .ready
            case .unavailable: build.inState = .unavailable
            case .deferred: break
            }
        }
        publishBuild(session: session, generation: generation, build: build)
    }

    private func buildFinished(session: MixViewSession, generation: UInt64, build: MixBuildState) {
        guard session.wanted, generation == session.generation, session.build === build else { return }
        // Cache only a complete pair; a failed decode is retried on the next
        // open rather than remembered.
        if let info = build.info, let outWave = build.outWave, let inWave = build.inWave {
            let key = build.context.pairKey
            session.cache[key] = CachedMixPair(info: info, outWave: outWave, inWave: inWave)
            session.cacheOrder.removeAll { $0 == key }
            session.cacheOrder.append(key)
            while session.cacheOrder.count > 2 {
                session.cache.removeValue(forKey: session.cacheOrder.removeFirst())
            }
        }
        finishBuild(session: session, build: build)
    }

    private func finishBuild(session: MixViewSession, build: MixBuildState) {
        // The build state stays for the poll to inspect deck states; the key
        // marks nothing in flight.
        if session.build === build {
            session.buildKey = nil
        }
    }

    private func publishBuild(
        session: MixViewSession, generation: UInt64, build: MixBuildState
    ) {
        // Nothing is published until the geometry arrives; the previous view
        // (or none) stays up meanwhile.
        guard let info = build.info else { return }
        publishBuild(
            session: session, generation: generation, context: build.context,
            info: info, outWave: build.outWave, inWave: build.inWave,
            outState: build.outState, inState: build.inState
        )
    }

    private func publishBuild(
        session: MixViewSession, generation: UInt64, context: MixPairContext,
        info: MixPairInfoRec, outWave: MixWaveformRec?, inWave: MixWaveformRec?,
        outState: MixDeck.Wave, inState: MixDeck.Wave
    ) {
        guard session.wanted, generation == session.generation else { return }
        mixView = assembleMixView(
            context: context, info: info,
            outWave: outWave, inWave: inWave,
            outState: outState, inState: inState
        )
    }

    private func assembleMixView(
        context: MixPairContext, info: MixPairInfoRec,
        outWave: MixWaveformRec?, inWave: MixWaveformRec?,
        outState: MixDeck.Wave, inState: MixDeck.Wave
    ) -> MixTransitionView {
        func deck(
            _ entry: QueueEntry, _ deckInfo: MixDeckInfoRec,
            _ wave: MixWaveformRec?, _ state: MixDeck.Wave,
            waveStart: Double, waveEnd: Double
        ) -> MixDeck {
            MixDeck(
                entryId: entry.id,
                title: entry.title,
                artist: entry.artist,
                artworkUrl: entry.thumbnailUrl,
                bpm: deckInfo.bpm ?? 0,
                camelotKey: deckInfo.camelotKey,
                durationSeconds: deckInfo.durationSeconds,
                waveStart: waveStart,
                waveEnd: waveEnd,
                low: wave?.low ?? [],
                mid: wave?.mid ?? [],
                high: wave?.high ?? [],
                wave: state
            )
        }
        return MixTransitionView(
            id: context.pairKey,
            outgoing: deck(context.outgoingEntry, info.outgoing, outWave, outState,
                           waveStart: info.outWaveStart, waveEnd: info.outWaveEnd),
            incoming: deck(context.incomingEntry, info.incoming, inWave, inState,
                           waveStart: info.inWaveStart, waveEnd: info.inWaveEnd),
            outStart: info.outStart,
            outEnd: info.outEnd,
            inStart: info.inStart,
            inEnd: info.inEnd,
            beats: Int(info.beats),
            beatMarks: info.beatMarks,
            fadeOut: info.fadeOut,
            fadeIn: info.fadeIn,
            bassSwapAt: info.bassSwapAt
        )
    }
}
