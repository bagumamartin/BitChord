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

// Lyrics: fetching, providers, per-track choice and alignment.
extension PlaybackController {
    func fetchLyrics(for entry: QueueEntry) {
        lyricsAlignmentTask?.cancel()
        lyricsAlignmentTask = nil
        lyricsAligning = false
        lyricsAlignedLocally = nil
        lyricsAlignmentState = .idle
        lyricsRequestGeneration &+= 1
        let requestGeneration = lyricsRequestGeneration
        lyricsNeedsDurationRefresh = false
        lyrics = []
        lyricsSourceLabel = nil
        // The picker starts from zero with the track: upstream resets the state
        // map whenever a new lookup begins.
        lyricsProviderStates = [:]
        lyricsProviderResults = [:]
        lyricsAllSourcesLoaded = false
        deferredForegroundLyricsAlignment = false
        lyricsProviderChoice = Self.storedProviderChoice(for: entry.id)
        // Cleared rather than set: a new track has not been looked up yet, and a
        // stale "there are none" from the previous one would say so about this
        // one before anyone had asked.
        attemptedLyrics = false
        // A translation belongs to the lyric it was made from. Carrying it across
        // a track change would show one song's words over another's music, which is
        // worse than having no translation at all.
        lyricsTranslator.reset()
        // A remote library's file is "local" in the sense that it needs no download,
        // but its `source` is an `https` address and cannot be opened for tags. Asking
        // again here is what keeps a remote row from trying to read a URL as a file.
        let localPath = entry.isLocal && !entry.source.isEmpty && !entry.source.hasPrefix("http")
            ? entry.source
            : nil
        let allowNetwork = PlatformSettings.shared.getBoolean(key: "synced_lyrics", default: true)
        if !allowNetwork || entry.isPodcast, localPath == nil {
            // Not a search that found nothing — a search that was never going to
            // be made, because the listener has lyrics off. "Unavailable" would
            // be a lie; the strip says nothing was looked for.
            lyricsLoading = false
            attemptedLyrics = true
            return
        }
        if showPreparedLyrics(for: entry, generation: requestGeneration) { return }
        // In the background on iOS (screen off / another app in front), defer
        // network lyrics lookups until the listener returns to the app. Local
        // embedded tags remain free to read.
        if MusicUnderstandingAnalyzer.isBackgrounded, localPath == nil {
            lyricsLoading = false
            return
        }
        // Do not speculatively decode or run Core ML (`openLyrics`) before
        // fetched lyrics arrive — the track may already have complete
        // syllable/word timings or no lyrics at all.
        let asked = Date()
        lyricsLoading = true
        // Compare provider timelines with the decoded audio that is playing.
        // Queue metadata can describe a longer video upload or another edition.
        let knownDuration = duration > 0 ? duration : entry.durationSeconds
        let durationMs = Swift.Int64(knownDuration * 1000)
        lyricsNeedsDurationRefresh = durationMs <= 0
        LyricsBridge.shared.fetchWithSourceStates(
            title: entry.title,
            artist: entry.artist,
            durationMs: durationMs,
            album: entry.albumName,
            videoId: entry.videoId,
            localPath: localPath,
            excluded: LyricsSetAside.sources(for: entry.id),
            callback: AttributedLyricsAdapter { [weak self] _, label, lines in
                Task { @MainActor in
                    guard let self,
                          self.current?.id == entry.id,
                          self.lyricsRequestGeneration == requestGeneration
                    else { return }
                    self.debugLog.record(
                        String(format: "lyrics: found in %.1f s", Date().timeIntervalSince(asked)), about: entry.id
                    )
                    // The listener's choice outranks the race: when both the
                    // winner and the chosen source have lines, the chosen one
                    // is what this track sings.
                    let chosen = self.lyricsProviderChoice
                    if let chosen, chosen != label,
                       let chosenLines = self.lyricsProviderResults[chosen], !chosenLines.isEmpty {
                        self.applyLyrics(chosenLines, label: chosen, entry: entry, generation: requestGeneration)
                        return
                    }
                    self.applyLyrics(lines, label: label, entry: entry, generation: requestGeneration)
                }
            },
            onSourceState: SourceStateAdapter { [weak self] source, label, state, lines in
                Task { @MainActor in
                    guard let self,
                          self.current?.id == entry.id,
                          self.lyricsRequestGeneration == requestGeneration
                    else { return }
                    self.lyricsProviderStates[source] = LyricsSourceState(state)
                    if let lines, !lines.isEmpty {
                        self.lyricsProviderResults[source] = lines
                    }
                }
            }
        )
    }

    /// Listens to where the song is while its lyric is looked for, so its words
    /// can light as soon as they are on screen.
    private func openLyrics(for entry: QueueEntry) {
        guard LyricModelFile.compiled != nil else { return }
        let seconds = duration > 0 ? duration : entry.durationSeconds
        guard seconds > 0, let source = loadedSourcePath, !source.isEmpty else {
            Task(priority: .userInitiated) { await LyricListener.shared.warm() }
            return
        }
        let decode = Self.lyricsDecode(engine: engine, source: source, headers: loadedSourceHeaders, soon: true)
        let start = position
        Task(priority: .userInitiated) {
            await LyricListener.shared.open(entry.id, durationSeconds: seconds, from: start, decode: decode)
        }
    }

    /// One place for what a finished lookup does, so the race's winner and the
    /// listener's choice land the same way.
    func applyLyrics(
        _ lines: [LyricLineDto],
        label: String,
        entry: QueueEntry,
        generation: UInt64
    ) {
        lyricsAlignmentTask?.cancel()
        lyricsAlignmentTask = nil
        lyricsAligning = false
        lyricsAlignedLocally = nil
        lyricsAlignmentState = .idle
        lyrics = lines
        lyricsSourceLabel = label.isEmpty ? nil : label
        lyricsLoading = false
        // The search finished either way, which is what the deck's
        // strip reads to tell "none" apart from "looking".
        attemptedLyrics = true
        alignFetchedLyricsIfNeeded(
            lines,
            for: entry,
            requestGeneration: generation
        )
    }

    /// Applies a FOUND source the listener tapped, instantly, from the lines
    /// the race already brought back — upstream's `showLyricsResult` — and
    /// remembers the choice for this track across devices.
    func selectLyricsProvider(named source: String) {
        guard let entry = current,
              let lines = lyricsProviderResults[source] ?? LyricsSetAside.lines(for: entry.id, source: source),
              !lines.isEmpty else { return }
        lyricsProviderChoice = source
        Self.storeProviderChoice(source, for: entry.id)
        lyricsRequestGeneration &+= 1
        applyLyrics(lines, label: source, entry: entry, generation: lyricsRequestGeneration)
    }

    // MARK: Per-track provider choice (O1)

    /// Provider choices sync through iCloud KVS and fall back to local defaults
    /// when cloud data is not available on this device.
    private static let lyricsChoiceStore: any LyricsChoiceStore = UbiquitousLyricsChoiceStore()

    static func storedProviderChoice(for videoId: String) -> String? {
        lyricsChoiceStore.choice(for: videoId)
    }

    private static func storeProviderChoice(_ source: String, for videoId: String) {
        lyricsChoiceStore.remember(source, for: videoId)
    }

    /// Times the words in the background against the song itself. The fetched
    /// text stays the authority. Already word/syllable-aligned lyrics are used
    /// directly without decoding or reprocessing audio unless the listener
    /// explicitly asks to re-align.
    func alignFetchedLyricsIfNeeded(
        _ lines: [LyricLineDto],
        for entry: QueueEntry,
        requestGeneration: UInt64,
        allowPermissionRequest: Bool = false,
        useCache: Bool = true
    ) {
        // Respect Word Timing off across every alignment backend (Core ML,
        // Apple SpeechTranscriber, and SFSpeechRecognizer). Only an explicit
        // manual retry (`allowPermissionRequest`) runs when switched off.
        guard LyricModelFile.wanted || allowPermissionRequest else {
            lyricsAlignmentState = .idle
            return
        }
        let trackDuration = duration > 0 ? duration : entry.durationSeconds
        let missingWords = lines.contains(where: LyricsAudioAligner.needsWords)
        // If the provider already supplied complete word/syllable timings, do
        // not decode audio or re-run the model — display and cache directly.
        if !missingWords && !allowPermissionRequest {
            lyricsAlignmentState = .complete
            if trackDuration > 0 {
                let cacheKey = LyricsAlignmentCache.key(
                    trackId: entry.id, provider: lyricsSourceLabel, durationSeconds: trackDuration, lines: lines
                )
                LyricsAlignmentCache.insert(lines, for: cacheKey)
                LyricsAlignmentCache.finish(
                    .init(label: lyricsSourceLabel, seconds: trackDuration, coverage: .init(timed: 0, total: 0), lines: lines),
                    for: entry.id, settings: Self.lyricsSettings(for: entry.id)
                )
            }
            return
        }
        // Not while nobody can see it, nor when it would cost too much power.
        if !allowPermissionRequest,
           (MusicUnderstandingAnalyzer.isBackgrounded || Self.batterySaverHoldsLyrics) {
            if MusicUnderstandingAnalyzer.isBackgrounded {
                deferredForegroundLyricsAlignment = true
                lyricsAlignmentState = .idle
            } else {
                lyricsAlignmentState = .batterySaver
                let now = AnalysisResourceGovernor.shared.snapshot
                debugLog.record(
                    "lyrics: word timing held back by Battery Saver (\(BatterySaverMode.current.rawValue), low power \(now.isLowPowerMode), heat \(now.thermalState.rawValue))",
                    about: entry.id
                )
            }
            return
        }
        guard lines.contains(where: {
            LyricsAudioAligner.needsWords($0) || (allowPermissionRequest && LyricModelFile.compiled != nil && !$0.isGap)
        }),
              let source = loadedSourcePath,
              !source.isEmpty
        else { lyricsAlignmentState = .idle; return }

        guard trackDuration > 0 else { lyricsAlignmentState = .audioUnavailable; return }
        let cacheKey = LyricsAlignmentCache.key(
            trackId: entry.id, provider: lyricsSourceLabel, durationSeconds: trackDuration, lines: lines
        )
        if useCache, let cached = LyricsAlignmentCache.value(for: cacheKey) {
            lyrics = cached
            let total = lines.filter(LyricsAudioAligner.needsWords).count
            guard total > 0 else { lyricsAlignmentState = .complete; return }
            let timed = zip(lines, cached).filter { pair in
                LyricsAudioAligner.needsWords(pair.0) && !pair.1.words.isEmpty
            }.count
            lyricsAlignedLocally = LyricsAudioAligner.Coverage(timed: timed, total: total)
            lyricsAlignmentState = timed == total ? .complete : .partial
            return
        }
        let decode = Self.lyricsDecode(engine: engine, source: source, headers: loadedSourceHeaders, soon: true)

        lyricsAligning = true
        lyricsAlignmentState = .analyzing
        lyricsAlignmentTask = Task { @MainActor [weak self] in
            if !allowPermissionRequest {
                // A song skipped at once is never heard. On the CPU it also
                // stays clear of a transition or a music video loading; on the
                // GPU it is light enough not to miss the first lines for them.
                let light = LyricListener.isLight
                try? await Task.sleep(for: .seconds(light ? 1 : 3))
                while !light, let self, !Task.isCancelled,
                      self.smartMixInProgress || VideoPlayback.shared.isLoading {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                guard let self,
                      !Task.isCancelled,
                      self.current?.id == entry.id,
                      self.lyricsRequestGeneration == requestGeneration
                else { return }
            }
            let coverage = await LyricsAudioAligner.align(
                lines: lines,
                song: entry.id,
                durationSeconds: trackDuration,
                decode: decode,
                playhead: { [weak self] in self?.position ?? 0 },
                allowPermissionRequest: allowPermissionRequest,
                onState: { [weak self] state in
                    guard let self,
                          !Task.isCancelled,
                          self.current?.id == entry.id,
                          self.lyricsRequestGeneration == requestGeneration
                    else { return }
                    self.lyricsAlignmentState = state
                },
                onUpdate: { [weak self] updated in
                    guard let self,
                          !Task.isCancelled,
                          self.current?.id == entry.id,
                          self.lyricsRequestGeneration == requestGeneration
                    else { return }
                    self.lyrics = updated
                }
            )
            MemoryRelief.soon()
            guard let self,
                  !Task.isCancelled,
                  self.current?.id == entry.id,
                  self.lyricsRequestGeneration == requestGeneration
            else { return }
            if coverage.anotherSong, LyricsSetAside.add(lines, label: self.lyricsSourceLabel, for: entry.id) {
                PlaybackDebugLog.shared.record(
                    "lyrics: set aside \(self.lyricsSourceLabel ?? ""), another song's words", about: entry.id
                )
                self.fetchLyrics(for: entry)
                return
            }
            self.lyricsAligning = false
            // The mark is the honest one: it says the word timings came from
            // this app's ears, not the provider's, so a listener who finds a
            // badly-synced line knows whom to tell.
            self.lyricsAlignedLocally = coverage.total > 0 ? coverage : nil
            if coverage.timed > 0 || coverage.anotherSong || (coverage.total == 0 && self.lyricsAlignmentState == .complete) {
                LyricsAlignmentCache.insert(self.lyrics, for: cacheKey)
                LyricsAlignmentCache.finish(
                    .init(label: self.lyricsSourceLabel, seconds: trackDuration, coverage: coverage, lines: self.lyrics),
                    for: entry.id, settings: Self.lyricsSettings(for: entry.id)
                )
            }
            if coverage.timed == 0, coverage.total > 0, self.lyricsAlignmentState == .analyzing {
                self.lyricsAlignmentState = .noMatch
            }
            self.lyricsAlignmentTask = nil
            PlaybackDebugLog.shared.record(
                "lyrics: local alignment timed \(coverage.timed) of \(coverage.total) lines",
                about: entry.id
            )
        }
    }

    /// Whether the song being heard goes without word times to save power. On
    /// Auto it does not: on the GPU it is a few seconds' work for a song being
    /// read. It does when the saver was turned on by hand, when only the CPU
    /// could do it, and when the device is close to shutting down from heat.
    static var batterySaverHoldsLyrics: Bool {
        let governor = AnalysisResourceGovernor.shared
        guard governor.isBatterySaverActive else { return false }
        return BatterySaverMode.current == .on || !LyricListener.isLight || governor.snapshot.thermalState == .critical
    }

    /// Times the song being heard once Battery Saver, which held it back, ends.
    func resumeLyricsAfterBatterySaver() {
        guard lyricsAlignmentState == .batterySaver, let entry = current, !lyrics.isEmpty,
              !MusicUnderstandingAnalyzer.isBackgrounded,
              !Self.batterySaverHoldsLyrics else { return }
        alignFetchedLyricsIfNeeded(lyrics, for: entry, requestGeneration: lyricsRequestGeneration)
    }

    /// How the aligner reads a song. `soon` for the one being listened to.
    static func lyricsDecode(
        engine: PlayerEngine, source: String, headers: [String: String], soon: Bool
    ) -> LyricsAudioAligner.Decode {
        { start, length in
            // 16 kHz is what speech recognition takes; bytes cross the bridge
            // in one copy where a float array is read back one at a time.
            guard let region = engine.decodeRegionPcm(
                source: source,
                startSeconds: start,
                durationSeconds: length,
                headers: headers,
                targetRate: 16_000,
                soon: soon
            ) else { return nil }
            let count = region.pcm.count / MemoryLayout<Float>.size
            let samples = [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
                region.pcm.withUnsafeBytes { raw in
                    UnsafeMutableRawBufferPointer(buffer).copyMemory(
                        from: UnsafeRawBufferPointer(rebasing: raw.prefix(count * MemoryLayout<Float>.size))
                    )
                }
                initialized = count
            }
            return LyricsAudioAligner.Region(
                samples: samples,
                sampleRate: Double(region.sampleRate),
                startSeconds: region.startSeconds
            )
        }
    }

    func retryLyricsAlignment() {
        guard let entry = current, !lyrics.isEmpty else { return }
        lyricsAlignmentTask?.cancel()
        lyricsAlignmentTask = nil
        lyricsAligning = false
        lyricsAlignedLocally = nil
        lyricsAlignmentState = .idle
        alignFetchedLyricsIfNeeded(
            lyrics,
            for: entry,
            requestGeneration: lyricsRequestGeneration,
            allowPermissionRequest: true,
            useCache: false
        )
    }
}
