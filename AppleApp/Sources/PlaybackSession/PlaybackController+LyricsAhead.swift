import BitChordShared
import Foundation

/// The next song's lyric, found and timed while this one plays.
///
/// Timing a lyric takes listening to the song. Done once it has begun, its
/// first lines are sung before their words can light; done here, they are ready
/// with the first note.
struct LyricsAhead {
    let id: String
    let settings: String
    /// What the lookup brought back, once it has.
    var label: String?
    var lines: [LyricLineDto] = []
    var states: [String: LyricsSourceState] = [:]
    var results: [String: [LyricLineDto]] = [:]
    var looked = false
    /// The same lyric with its opening lines timed, once they have been heard.
    var opening: [LyricLineDto]?
}

extension PlaybackController {
    /// Everything that decides which lyric a track gets.
    static func lyricsSettings(for id: String) -> String {
        let settings = PlatformSettings.shared
        return [
            settings.getString(key: "lyrics_sources", default: ""),
            settings.getString(key: "lyrics_source_order", default: ""),
            String(settings.getBoolean(key: "prioritize_syllable_sync", default: true)),
            storedProviderChoice(for: id) ?? ""
        ].joined(separator: "|")
    }

    /// Shows what is already known about a track's lyric. False when it has to
    /// be looked for.
    func showPreparedLyrics(for entry: QueueEntry, generation: UInt64) -> Bool {
        let settings = Self.lyricsSettings(for: entry.id)
        let ahead = lyricsAhead.flatMap { $0.id == entry.id && $0.settings == settings && $0.looked ? $0 : nil }
        lyricsProviderStates = ahead?.states ?? [:]
        lyricsProviderResults = ahead?.results ?? [:]

        if let done = LyricsAlignmentCache.finished(for: entry.id, settings: settings),
           duration <= 0 || abs(done.seconds - duration) <= 3 {
            lyrics = done.lines
            lyricsSourceLabel = done.label
            lyricsAlignedLocally = done.coverage.total > 0 ? done.coverage : nil
            lyricsAlignmentState = done.coverage.timed == done.coverage.total ? .complete : .partial
            lyricsLoading = false
            attemptedLyrics = true
            debugLog.record("lyrics: ready before the song", about: entry.id)
            return true
        }
        guard let ahead, !ahead.lines.isEmpty else { return false }
        // Found but not timed yet: this song now goes first.
        lyricsAheadTask?.cancel()
        lyricsAheadTask = nil
        if LyricModelFile.compiled != nil { Task(priority: .userInitiated) { await LyricListener.shared.warm() } }
        debugLog.record("lyrics: found before the song", about: entry.id)
        applyLyrics(ahead.lines, label: ahead.label ?? "", entry: entry, generation: generation)
        // Its first words light with the first note; the rest are being heard.
        if lyricsAligning, let opening = ahead.opening { lyrics = opening }
        return true
    }

    /// Looks for the next track's words. Skipped in the background, on metered
    /// connections, and under Battery Saver so ahead lookups never waste radio
    /// or CPU when nobody is reading lyrics.
    func findLyricsAhead(for entry: QueueEntry) {
        let settings = Self.lyricsSettings(for: entry.id)
        guard entry.id != current?.id, !entry.isLocal,
              PlatformSettings.shared.getBoolean(key: "synced_lyrics", default: true),
              NetworkQuality.shared.connected, !NetworkQuality.shared.metered,
              !OfflinePlaybackPolicy.isEnabled,
              !MusicUnderstandingAnalyzer.isBackgrounded,
              !AnalysisResourceGovernor.shared.isBatterySaverActive,
              lyricsAhead?.id != entry.id || lyricsAhead?.settings != settings else { return }
        lyricsAheadTask?.cancel()
        lyricsAheadTask = nil
        lyricsAhead = LyricsAhead(id: entry.id, settings: settings)
        guard LyricsAlignmentCache.finished(for: entry.id, settings: settings) == nil else { return }
        func update(_ change: (inout LyricsAhead) -> Void) {
            guard var ahead = lyricsAhead, ahead.id == entry.id, ahead.settings == settings else { return }
            change(&ahead)
            lyricsAhead = ahead
        }
        LyricsBridge.shared.fetchAheadWithSourceStates(
            title: entry.title, artist: entry.artist, durationMs: Swift.Int64(entry.durationSeconds * 1000),
            album: entry.albumName, videoId: entry.videoId,
            excluded: LyricsSetAside.sources(for: entry.id),
            callback: AttributedLyricsAdapter { _, label, lines in
                Task { @MainActor in
                    update {
                        $0.looked = true
                        $0.label = label
                        $0.lines = lines
                        // The listener's own pick, when it has a lyric.
                        if let choice = Self.storedProviderChoice(for: entry.id),
                           let chosen = $0.results[choice], !chosen.isEmpty {
                            $0.label = choice
                            $0.lines = chosen
                        }
                    }
                }
            },
            onSourceState: SourceStateAdapter { source, _, state, lines in
                Task { @MainActor in
                    update {
                        $0.states[source] = LyricsSourceState(state)
                        if let lines, !lines.isEmpty { $0.results[source] = lines }
                    }
                }
            }
        )
    }

    /// Times the next track's opening lines once its audio is here, so their
    /// words light with the first note. The rest waits until it plays: it may
    /// be skipped. A lyric that came with word times is only kept.
    func timeLyricsAhead(for entry: QueueEntry, source: String, headers: [String: String], duration: Double) {
        findLyricsAhead(for: entry)
        guard !MusicUnderstandingAnalyzer.isBackgrounded,
              !AnalysisResourceGovernor.shared.isBatterySaverActive,
              !NetworkQuality.shared.metered,
              lyricsAheadTask == nil, duration > 0,
              let settings = lyricsAhead?.settings, lyricsAhead?.id == entry.id,
              LyricsAlignmentCache.finished(for: entry.id, settings: settings) == nil else { return }
        let decode = Self.lyricsDecode(engine: engine, source: source, headers: headers, soon: false)
        lyricsAheadTask = Task(priority: .utility) { @MainActor [weak self] in
            // Left in place when cancelled: it is another track's by then.
            var again = false
            defer { if !Task.isCancelled, !again { self?.lyricsAheadTask = nil } }
            for _ in 0..<30 {
                guard let self, !Task.isCancelled, self.lyricsAhead?.id == entry.id else { return }
                if self.lyricsAhead?.looked == true { break }
                try? await Task.sleep(for: .seconds(1))
            }
            guard let ahead = self?.lyricsAhead, ahead.id == entry.id, ahead.looked, !ahead.lines.isEmpty,
                  !Task.isCancelled else { return }
            // Already word/syllable-synced from the provider: cache immediately
            // with zero audio decoding or Core ML work.
            if !ahead.lines.contains(where: LyricsAudioAligner.needsWords) {
                LyricsAlignmentCache.finish(
                    .init(label: ahead.label, seconds: duration, coverage: .init(timed: 0, total: 0), lines: ahead.lines),
                    for: entry.id, settings: settings
                )
                return
            }
            // Only where hearing it is light, and after the song playing now.
            guard source.hasPrefix("/") else { return }
            for _ in 0..<60 {
                guard let self, !Task.isCancelled, self.lyricsAhead?.id == entry.id else { return }
                if !self.lyricsAligning, !Self.holdsEarlyAnalysis { break }
                try? await Task.sleep(for: .seconds(1))
            }
            guard self?.lyricsAligning == false, LyricListener.isLight, !Self.holdsEarlyAnalysis else { return }
            let began = Date()
            let opening = await LyricFitter.prepare(
                ahead.lines, song: entry.id, durationSeconds: duration, decode: decode
            )
            MemoryRelief.soon()
            guard let self, !Task.isCancelled, self.lyricsAhead?.id == entry.id,
                  self.lyricsAhead?.settings == settings else { return }
            switch opening {
            case .nothing:
                return
            case .timed(let lines):
                self.lyricsAhead?.opening = lines
                self.debugLog.record(
                    String(format: "lyrics: opening timed ahead in %.1f s", Date().timeIntervalSince(began)), about: entry.id
                )
            case .needsWhole:
                let fitted = await LyricFitter.fit(
                    ahead.lines, song: entry.id, durationSeconds: duration, soon: false, decode: decode
                )
                MemoryRelief.soon()
                guard let fitted, !Task.isCancelled else { return }
                self.debugLog.record("lyrics: ahead of time, \(fitted.note)", about: entry.id)
                if fitted.coverage.anotherSong, LyricsSetAside.add(ahead.lines, label: ahead.label, for: entry.id) {
                    // The next source's, while there is still time.
                    again = true
                    self.lyricsAheadTask = nil
                    self.lyricsAhead = nil
                    self.timeLyricsAhead(for: entry, source: source, headers: headers, duration: duration)
                    return
                }
                guard fitted.coverage.timed > 0 || fitted.coverage.anotherSong || fitted.coverage.total == 0 else { return }
                LyricsAlignmentCache.finish(
                    .init(label: ahead.label, seconds: duration, coverage: fitted.coverage, lines: fitted.lines),
                    for: entry.id, settings: settings
                )
            }
        }
    }

    /// Word timing was switched on or off, or its model has just arrived or gone:
    /// the song playing is timed the way it is now.
    func lyricsTimingChanged() {
        let usable = LyricModelFile.compiled != nil
        guard usable != lyricsTimingUsable else { return }
        lyricsTimingUsable = usable
        lyricsAheadTask?.cancel()
        lyricsAheadTask = nil
        lyricsAhead = nil
        if let entry = current { fetchLyrics(for: entry) }
        if let next = nextEntry { findLyricsAhead(for: next) }
    }

    /// Asks every source again for the picker, leaving the lyric shown alone.
    func loadLyricsSources() {
        guard !lyricsAllSourcesLoaded, !lyricsLoading, let entry = current, !entry.isLocal else { return }
        lyricsAllSourcesLoaded = true
        let generation = lyricsRequestGeneration
        LyricsBridge.shared.fetchAllSourceStates(
            title: entry.title, artist: entry.artist, durationMs: Swift.Int64(duration * 1000),
            album: entry.albumName, videoId: entry.videoId, excluded: [],
            callback: AttributedLyricsAdapter { _, _, _ in },
            onSourceState: SourceStateAdapter { [weak self] source, _, state, lines in
                Task { @MainActor in
                    guard let self, self.lyricsRequestGeneration == generation else { return }
                    self.lyricsProviderStates[source] = LyricsSourceState(state)
                    if let lines, !lines.isEmpty { self.lyricsProviderResults[source] = lines }
                }
            }
        )
    }
}
