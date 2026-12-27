import Foundation
import BitChordShared
import os
#if os(iOS)
import UIKit
import AVFoundation
#else
import AppKit
#endif

// Sound and output preferences applied to the engine.
extension PlaybackController {
    func updateCrossfade(seconds: Int) {
        try? engine.setCrossfadeWindow(seconds: Double(seconds))
    }

    func updateSpatial(enabled: Bool) {
        applySpatialPreference(enabled: enabled)
    }

    #if os(macOS)
    nonisolated static let appleSpatialAudioKey = "apple_spatial_audio"

    func updateAppleSpatialAudio(_ enabled: Bool) {
        if let startup = engineStartupTask {
            Task { [weak self] in
                _ = try? await startup.value
                guard let self else { return }
                let requested = UserDefaults.standard.bool(forKey: Self.appleSpatialAudioKey)
                self.engine.setAppleSpatialAudio(enabled: requested)
                self.applySpatialPreference()
            }
        } else {
            engine.setAppleSpatialAudio(enabled: enabled)
            applySpatialPreference()
        }
    }
    #endif

    func applySpatialPreference(enabled: Bool? = nil) {
        let requested = enabled ?? PlatformSettings.shared.getBoolean(key: "spatial_audio", default: false)
        #if os(macOS)
        let appleSpatial = UserDefaults.standard.bool(forKey: Self.appleSpatialAudioKey) && !preferUsbDac
        #else
        let appleSpatial = false
        #endif
        let effective = requested && !appleSpatial && dolbyRenderer == nil && AudioRouteState.shared.permitsCustomSpatial
        try? engine.setSpatialEnabled(enabled: effective)
        if effective && soundMode == "ENHANCED" { headTracker.start(engine: engine) }
        else { headTracker.stop() }
    }

    func updateSpeed(_ speed: Float) {
        let sampledPosition = isPlaying ? playbackPosition : position
        let sampledAt = Date()
        dolbyRenderer?.rate = speed
        if isPlaying { dolbyRenderer?.play() }
        try? engine.setPlaybackSpeed(speed: speed)
        let rate = Double(speed)
        playbackRate = rate.isFinite ? min(max(rate, 0.5), 2.0) : 1.0
        position = sampledPosition
        positionSampledAt = sampledAt
        nowPlaying.updateRate(isPlaying ? Double(speed) : 0, position: sampledPosition)
    }

    /// Independent pitch shift in semitones, −12…+12. Applied by the native
    /// engine as a dedicated DSP stage, so pitch and speed are independent.
    func updatePitch(_ semitones: Float) {
        let clamped = semitones.isFinite ? min(max(semitones, -12), 12) : 0
        try? engine.setPitchSemitones(semitones: clamped)
        pitchSemitones = clamped
    }

    /// Sing vocal reduction level, 0.0 (off) … 1.0 (full). Applied by the
    /// native engine as a center-extraction DSP stage on the mixed stream.
    /// Bypassed entirely in bit-perfect mode.
    func updateSingLevel(_ level: Float) {
        let clamped = level.isFinite ? min(max(level, 0), 1) : 0
        singLevel = clamped
        applySingToEngine()
    }

    /// Karaoke turns the voice down itself; Sing on top of it would take the
    /// middle of the drums and bass with it. The level is kept for after.
    func applySingToEngine() {
        try? engine.setSingLevel(level: karaokeEnabled ? 0 : singLevel)
    }

    func updateSkipSilence(enabled: Bool) {
        try? engine.setSkipSilence(enabled: enabled)
    }

    /// Inference threads for the Automix analysis tier: 1 / 2 / 4, upstream's
    /// own numbers for EFFICIENT / BALANCED / PERFORMANCE.
    var automixInferenceThreads: Int {
        switch automixPerformanceMode {
        case "EFFICIENT": return 1
        case "PERFORMANCE": return 4
        default: return 2
        }
    }

    func refreshPlaybackRegions() {
        for task in regionTasks.values { task.cancel() }; regionTasks = [:]; preparedRegionSources = []
        if let source = loadedSourcePath { prepareRegions(source: source, videoId: resolvedVideoIds[source] ?? DownloadStore.shared.provenance(for: source)) }
        syncEngineQueueNext()
    }

    func prepareRegions(source: String, videoId: String?) {
        guard !preparedRegionSources.contains(source), regionTasks[source] == nil else { return }
        let generation = playGeneration, revision = queueNextRevision
        // Keep local silence-edge scanning active for Automix (so safety and
        // analyzed overlaps never fade across dead trailing silence), while
        // gating SponsorBlock network lookups strictly on `skip_non_music`.
        let trim = PlatformSettings.shared.getBoolean(key: "trim_edge_silence", default: false)
            || (automixEnabled && !karaokeEnabled)
        let skip = PlatformSettings.shared.getBoolean(key: "skip_non_music", default: false)
        guard trim || skip else { return }
        let engine = self.engine
        regionTasks[source] = Task { [weak self] in
            var looked: Int64 = 0
            for _ in 0..<300 {
                // Each look at an arriving file reads it again from the start, so
                // only once it has doubled, or has all arrived.
                let arrived = !FileManager.default.fileExists(atPath: source + ".grow") || FileManager.default.fileExists(atPath: source + ".complete")
                let size = ((try? FileManager.default.attributesOfItem(atPath: source))?[.size] as? NSNumber)?.int64Value ?? 0
                if trim, !arrived, looked > 0, size < looked * 2 {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { break }
                    continue
                }
                looked = size
                let regions = await PlaybackRegionStore.shared.regions(path: source, videoId: videoId, trimEdges: trim, skipSegments: skip)
                guard !Task.isCancelled, let self, self.playGeneration == generation,
                      self.loadedSourcePath == source || self.queueNextRevision == revision else { break }
                self.regionEdgesBySource[source] = (regions.audibleStartSeconds, regions.audibleEndSeconds)
                try? engine.setPlaybackRegions(source: source, regions: regions)
                let complete = !FileManager.default.fileExists(atPath: source + ".grow") || FileManager.default.fileExists(atPath: source + ".complete")
                if complete || !trim {
                    self.preparedRegionSources.insert(source); self.regionTasks[source] = nil
                    self.debugLog.record("playback regions start=\(regions.audibleStartSeconds) end=\(String(describing: regions.audibleEndSeconds)) excluded=\(regions.excluded.count)")
                    // The mixer updates waiting plans without discarding armed voices.
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
            self?.regionTasks[source] = nil
        }
    }

    func scheduleLoudnessMeasurement() {
        loudnessMeasurementTask?.cancel()
        guard soundMode == "ENHANCED" || soundMode == "DYNAMIC", loudnessMode != "OFF",
              !MusicUnderstandingAnalyzer.isBackgrounded,
              !AnalysisResourceGovernor.shared.isBatterySaverActive,
              let path = loadedSourcePath,
              !path.hasPrefix("http:"), !path.hasPrefix("https:") else { return }
        let engine = self.engine
        loudnessMeasurementTask = Task {
            do {
                // Partial downloads cannot yield a whole-recording loudness.
                for _ in 0..<300 {
                    try Task.checkCancellation()
                    if !FileManager.default.fileExists(atPath: path + ".grow") || FileManager.default.fileExists(atPath: path + ".complete") { break }
                    try await Task.sleep(for: .seconds(1))
                }
                try Task.checkCancellation()
                let cached = await StreamFileCache.shared.measuredLoudness(at: path)
                let measurement: LoudnessMeasurement
                if let cached { measurement = cached }
                else {
                    // Wait until the track has settled before decoding the whole
                    // file for EBU R128 loudness so skipped tracks spend 0% CPU.
                    try await Task.sleep(for: .seconds(3))
                    try Task.checkCancellation()
                    measurement = try await AnalysisTurns.take {
                        try Task.checkCancellation()
                        return try await Task.detached(priority: .utility) {
                            try engine.measureLoudness(source: path)
                        }.value
                    }
                    await StreamFileCache.shared.storeMeasurement(measurement, at: path)
                }
                try Task.checkCancellation()
                // The native command discards this result if the source changed.
                try engine.setLoudnessMeasurement(source: path, measurement: measurement)
            } catch is CancellationError { }
            catch { NSLog("[BitChord] loudness measurement unavailable: \(error)") }
        }
    }

    nonisolated static func storedClarityTuning() -> ClarityTuning {
        let raw = PlatformSettings.shared.getString(key: "clarity_preset", default: "REFERENCE")
        let preset: ClarityPreset = raw == "SPEAKER" ? .speaker : raw == "HEADPHONE" ? .headphone : raw == "DAC" ? .dac : .reference
        let trims = PlatformSettings.shared.getString(key: "clarity_trims", default: "").split(separator: ",").compactMap { Float($0) }
        return ClarityTuning(preset: preset, wet: PlatformSettings.shared.getFloat(key: "clarity_wet", default: 1), trimsDb: trims.count == 8 ? trims : Array(repeating: 0, count: 8))
    }

    nonisolated static func storedLoudnessMode() -> LoudnessMode {
        let legacy = PlatformSettings.shared.getBoolean(key: "loudness_normalization", default: true)
        let raw = PlatformSettings.shared.getString(key: "loudness_mode", default: legacy ? "TRACK" : "OFF")
        return raw == "ALBUM" ? .album : raw == "TRACK" ? .track : .off
    }

    /// The built-in phone speaker benefits from dynamics; the persisted
    /// preference can suppress normalization there without changing the user's
    /// selected mode for headphones or external routes.
    var routeAwareLoudnessMode: LoudnessMode {
        #if os(iOS)
        let builtInSpeaker = AudioRouteState.shared.kind == AVAudioSession.Port.builtInSpeaker.rawValue
        if builtInSpeaker,
           PlatformSettings.shared.getBoolean(key: "loudness_off_on_speaker", default: true) {
            return .off
        }
        #endif
        return Self.storedLoudnessMode()
    }

    var effectiveBitPerfectOutput: Bool {
        guard bitPerfectOutput, let stats = nerd else { return false }
        let integerPcm = stats.bitDepth > 0 && stats.sampleRate > 0
        return LosslessRoute.permitsBitPerfect(
            routeKind: AudioRouteState.shared.kind,
            sourceIsLossless: QualityUpgrade.Format.isLosslessCodec(stats.codec),
            integerPcm: integerPcm
        )
    }

    func updateSoundMode(_ value: String) {
        soundMode = ["ENHANCED", "DYNAMIC"].contains(value) ? value : "TRANSPARENT"
        PlatformSettings.shared.putString(key: "sound_mode", value: soundMode)
        let mode: SoundMode
        switch soundMode {
        case "ENHANCED": mode = .enhanced
        case "DYNAMIC": mode = .dynamic
        default: mode = .transparent
        }
        try? engine.setSoundMode(mode: mode)
        applySpatialPreference()
        scheduleLoudnessMeasurement()
    }

    func updateClarity(preset: String? = nil, wet: Double? = nil) {
        if let preset { clarityPreset = preset; PlatformSettings.shared.putString(key: "clarity_preset", value: preset) }
        if let wet { clarityWet = min(max(wet, 0), 1); PlatformSettings.shared.putFloat(key: "clarity_wet", value: Float(clarityWet)) }
        try? engine.setClarityTuning(tuning: Self.storedClarityTuning())
    }

    func updateLoudnessMode(_ value: String) {
        loudnessMode = ["TRACK", "ALBUM"].contains(value) ? value : "OFF"
        loudnessNormalization = loudnessMode != "OFF"
        PlatformSettings.shared.putString(key: "loudness_mode", value: loudnessMode)
        PlatformSettings.shared.putBoolean(key: "loudness_normalization", value: loudnessNormalization)
        try? engine.setLoudnessMode(mode: routeAwareLoudnessMode)
        scheduleLoudnessMeasurement()
    }

    func updateOutputPcmMode(_ mode: String) {
        let valid = Self.migrateOutputPcmMode(mode)
        outputPcmMode = valid
        // PlatformSettings directly: the typed shared setter only exists in
        // source until the shared framework is rebuilt (see AppSettings.kt).
        PlatformSettings.shared.putString(key: "output_pcm_mode", value: valid)
        try? engine.setOutputPcmMode(mode: valid)
    }

    func updateBitPerfectOutput(_ enabled: Bool) {
        bitPerfectOutput = enabled
        PlatformSettings.shared.putBoolean(key: "bit_perfect_output", value: enabled)
        try? engine.setBitPerfectEnabled(enabled: effectiveBitPerfectOutput)
        if enabled, isPlaying, current != nil {
            restartCurrent(keepingPosition: true)
        }
    }

    func updateMatchSourceSampleRate(_ enabled: Bool) {
        matchSourceSampleRate = enabled
        PlatformSettings.shared.putBoolean(key: "match_source_sample_rate", value: enabled)
        if isPlaying, current != nil {
            restartCurrent(keepingPosition: true)
        }
    }

    /// The stored PCM mode with the removed rung migrated away.
    ///
    /// Upstream's enum never had PCM_24 (Media3's sink has no packed-24 path);
    /// the three-way picker did. Anything stored from then maps to the
    /// lossless path rather than the lossy one.
    nonisolated static func migrateOutputPcmMode(_ mode: String? = nil) -> String {
        #if os(iOS)
        // iOS CoreAudio RemoteIO operates exclusively with 32-bit float streams.
        // Normalize any persisted legacy value so all layers agree.
        let currentStored = PlatformSettings.shared.getString(key: "output_pcm_mode", default: "FLOAT_32")
        if currentStored != "FLOAT_32" {
            PlatformSettings.shared.putString(key: "output_pcm_mode", value: "FLOAT_32")
        }
        return "FLOAT_32"
        #else
        let stored = mode ?? PlatformSettings.shared.getString(key: "output_pcm_mode", default: "FLOAT_32")
        let migrated: String
        switch stored {
        case "PCM_16": migrated = "PCM_16"
        case "FLOAT_32", "PCM_24": migrated = "FLOAT_32"
        default: migrated = "FLOAT_32"
        }
        // Keep the supported PCM16 selection; only the removed PCM24 rung is
        // migrated to float so the setting, engine and pipeline agree.
        if migrated != stored, mode == nil {
            PlatformSettings.shared.putString(key: "output_pcm_mode", value: migrated)
        }
        return migrated
        #endif
    }

    func updatePreferUsbDac(_ enabled: Bool) {
        preferUsbDac = enabled
        PlatformSettings.shared.putBoolean(key: "prefer_usb_dac", value: enabled)
        try? engine.setPreferUsbDac(enabled: enabled)
        #if os(macOS)
        applySpatialPreference()
        #endif
    }

    func updateLoudnessNormalization(_ enabled: Bool) {
        updateLoudnessMode(enabled ? "TRACK" : "OFF")
    }

    func setAutomixPerformanceMode(_ mode: String) {
        let valid = mode == "EFFICIENT" || mode == "PERFORMANCE" ? mode : "BALANCED"
        automixPerformanceMode = valid
        PlatformSettings.shared.putString(key: "automix_performance", value: valid)
        engine.setAutomixPerformance(mode: valid)
        AnalysisResourceGovernor.shared.noteUserThreadUpperBound(automixInferenceThreads)
        Task { [weak self] in
            guard let self else { return }
            await reloadAutomixModels(playbackStarted: self.started)
            if self.automixEnabled { self.syncEngineQueueNext() }
        }
    }

    func setAutomixPhraseBars(_ bars: Int) {
        let valid = bars == 8 || bars == 16 ? bars : 0
        automixPhraseBars = valid
        PlatformSettings.shared.putInt(key: "automix_phrase_bars", value: Int32(valid))
        engine.setAutomixPhraseBars(bars: UInt32(valid))
    }

    /// LoopMix (beat-matched instrumental loop transitions) is its own Automix
    /// technique, so it gets its own switch rather than sharing the effect
    /// budget. Read by the native planner when the next plan is computed.
    func setAutomixLoopmixEnabled(_ enabled: Bool) {
        guard automixLoopMixEnabled != enabled else { return }
        automixLoopMixEnabled = enabled
        PlatformSettings.shared.putBoolean(key: "automix_loopmix", value: enabled)
        engine.setAutomixLoopmixEnabled(enabled: enabled)
    }

    func setSmartVersionAlignment(_ enabled: Bool) {
        smartVersionAlignment = enabled
        PlatformSettings.shared.putBoolean(key: "smart_version_alignment", value: enabled)
    }

    func updateHideSongStatus(_ hidden: Bool) {
        hideSongStatus = hidden
        PlatformSettings.shared.putBoolean(key: "hide_song_status", value: hidden)
    }

    func updatePreferMusicOnly(_ enabled: Bool) {
        preferMusicOnly = enabled
        PlatformSettings.shared.putBoolean(key: "prefer_music_only", value: enabled)
    }

    func updateScrobblePrimaryArtist(_ mode: String) {
        let valid = mode == "album" ? "album" : "track"
        scrobblePrimaryArtist = valid
        PlatformSettings.shared.putString(key: "scrobble_primary_artist", value: valid)
    }

    /// The artist a scrobble credits for `entry`.
    ///
    /// "track" sends the full credit as the catalogue gave it. "album" sends
    /// the lead name alone — upstream `PrimaryArtist`, which splits on ",",
    /// "&" and "＆" and takes the first part, so "A, B & C" scrobbles as "A".
    func scrobbleArtist(for entry: QueueEntry) -> String {
        guard scrobblePrimaryArtist == "album" else { return entry.artist }
        let commaFirst = entry.artist.components(separatedBy: ",").first ?? entry.artist
        let ampSplit = commaFirst.components(separatedBy: " & ").first ?? commaFirst
        let fullWidthSplit = ampSplit.components(separatedBy: " ＆ ").first ?? ampSplit
        let lead = fullWidthSplit.trimmingCharacters(in: .whitespaces)
        return lead.isEmpty ? entry.artist : lead
    }

    /// Renders the equaliser settings into the ten-slot curve and hands it to
    /// the engine (upstream `PlaybackService.applyEqualizer`). The make-up
    /// preamp is computed inside the engine, never here.
    func applyEqualizer() {
        let tuning = Self.currentEqTuning()
        try? engine.setEqTuning(
            enabled: tuning.enabled,
            gainsDb: tuning.gains,
            qs: tuning.qs,
            balance: tuning.balance
        )
    }

    /// The equaliser settings as the engine's ten-slot tuning. Reads only
    /// `PlatformSettings`, so it is safe from the engine-startup task.
    nonisolated static func currentEqTuning() -> (enabled: Bool, gains: [Float], qs: [Float], balance: Float) {
        let enabled = PlatformSettings.shared.getBoolean(key: "equalizer_enabled", default: false)
        let dynamic = PlatformSettings.shared.getString(key: "equalizer_mode", default: "Dynamic") == "Dynamic"
        let bands = EqualizerTuning.loadBands()
        let toneX = Int(PlatformSettings.shared.getInt(key: "equalizer_tone_x", default: 0))
        let toneY = Int(PlatformSettings.shared.getInt(key: "equalizer_tone_y", default: 0))
        let focused = PlatformSettings.shared.getBoolean(key: "equalizer_focused", default: false)
        let balance = PlatformSettings.shared.getFloat(key: "equalizer_balance", default: 0)
        let curve = dynamic
            ? EqualizerTuning.toneCurve(x: toneX, y: toneY, focused: focused)
            : EqualizerTuning.manualCurve(bands)
        return (
            enabled: enabled,
            gains: curve.gains.map { Float($0) },
            qs: curve.qs.map { Float($0) },
            balance: balance
        )
    }
}
