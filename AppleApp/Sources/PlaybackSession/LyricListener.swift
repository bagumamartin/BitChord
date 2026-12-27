import CoreML
import Foundation

/// Runs the lyric model over a song: how much each 20 ms sounds like each of
/// the lyric's letters.
///
/// The full mix goes in as it is. Fitting known words needs only the order of
/// the letters' likelihoods, and that survives a band well enough that
/// separating the voice first gained about a point of accuracy.
actor LyricListener {
    static let shared = LyricListener()

    /// What the model takes: 30 s at 16 kHz, and what the last frame looks past
    /// its end.
    private static let rate = 16_000
    private static let window = 480_080
    /// Heard at both ends of a window and thrown away: the model hears the
    /// edges poorly.
    private static let context = 2
    static let step = 26
    private static let framesPerSecond = 50
    static let frameMs = 20.0

    struct Hearing: Sendable {
        /// Little-endian `f32`, a row per frame.
        var values: Data
        var columns: Int
    }

    private var model: MLModel?
    private var loadedFrom: URL?
    private var loadedComputeUnits: MLComputeUnits = .cpuOnly
    private var alphabet: LyricAlphabet?
    private var releaseTask: Task<Void, Never>?
    private var opening: Opening?

    /// The window a song starts in, heard for every letter the model knows
    /// before there is a lyric to say which ones matter.
    private struct Opening {
        let id = UUID()
        let song: String
        let window: Int
        let frames: Int
        let heard: Task<MLMultiArray?, Never>
    }

    /// The letters the installed model knows, or nil when there is none.
    func letters() -> LyricAlphabet? {
        guard let url = LyricModelFile.compiled else { return nil }
        if let alphabet, loadedFrom == url { return alphabet }
        guard load() != nil else { return nil }
        release()
        return alphabet
    }

    /// Has the model in memory before the lyric that needs it arrives.
    func warm() {
        guard load() != nil else { return }
        scheduleRelease()
    }

    /// Hears where a song starts while its lyric is still being looked for, so
    /// the first lines' words are ready about when the lyric itself is.
    func open(_ song: String, durationSeconds: Double, from start: Double, decode: @escaping LyricsAudioAligner.Decode) {
        guard load() != nil else { return }
        scheduleRelease()
        let seconds = Int(durationSeconds.rounded(.up))
        guard seconds > 0 else { return }
        let window = Self.window(at: start, of: seconds)
        if let opening, opening.song == song, opening.window == window { return }
        opening?.heard.cancel()
        let made = Opening(
            song: song, window: window, frames: Self.frames(in: window, of: seconds),
            heard: Task {
                guard let audio = await self.audio(
                    from: window * Self.step - Self.context, durationSeconds: durationSeconds, decode: decode
                ), !Task.isCancelled, !MusicUnderstandingAnalyzer.isBackgrounded else { return nil }
                return self.logits(audio)
            }
        )
        opening = made
        // Tens of megabytes: not kept for a song that turns out to have no lyric.
        Task {
            try? await Task.sleep(for: .seconds(30))
            if self.opening?.id == made.id { self.opening = nil }
        }
    }

    private static func window(at start: Double, of seconds: Int) -> Int {
        min((seconds + step - 1) / step - 1, max(0, Int(start) / step))
    }

    private static func frames(in window: Int, of seconds: Int) -> Int {
        min(step, seconds - window * step) * framesPerSecond
    }

    /// Hears the whole song, beginning where the listener is. Nil when it could
    /// not be read or the model gave no answer.
    ///
    /// `soFar` is given what has been heard in one piece from there, after the
    /// first window and the third: enough for the verse being sung
    /// while the rest is still being heard, or is still arriving.
    func hear(
        _ columns: [[Int]],
        song: String? = nil,
        durationSeconds: Double,
        from start: Double = 0,
        soon: Bool,
        decode: @escaping LyricsAudioAligner.Decode,
        soFar: @Sendable (Hearing, _ seconds: Range<Int>) async -> Void = { _, _ in }
    ) async -> Hearing? {
        let seconds = Int(durationSeconds.rounded(.up))
        let count = (seconds + Self.step - 1) / Self.step
        guard count > 0 else { return nil }
        var first = Self.window(at: start, of: seconds)
        // Begun a moment ago, before the lyric came: one window back still
        // covers the line being sung as the next begins.
        if let opening, opening.song == song, opening.window == first - 1 { first -= 1 }
        let order = Array(first..<count) + Array(0..<first)
        var parts = [Data?](repeating: nil, count: count)
        // Decode each window sequentially rather than overlapping PCM decoding
        // with Core ML inference, so CPU never stacks decode + BNNS together.
        defer {
            release()
            MemoryRelief.soon()
        }
        for (index, window) in order.enumerated() {
            if Task.isCancelled { return nil }
            guard let part = await part(
                window, columns: columns, song: song, durationSeconds: durationSeconds, soon: soon,
                decode: decode, reading: nil
            ) else { return nil }
            parts[window] = part
            if window >= first, index + 1 < order.count, [1, 3].contains(index + 1) {
                let piece = parts[first...window].reduce(into: Data()) { $0.append($1 ?? Data()) }
                await soFar(
                    Hearing(values: piece, columns: columns.count),
                    first * Self.step..<min(seconds, (window + 1) * Self.step)
                )
            }
            // Pace subsequent 26 s windows after the opening verse lands so
            // alignment stays ~20-30% CPU (still >25x faster than real-time)
            // instead of pegging CPU/thermal budgets back-to-back.
            if index > 0, index + 1 < order.count {
                let restMs = loadedComputeUnits == .cpuOnly ? 900 : 400
                try? await Task.sleep(for: .milliseconds(restMs))
            }
        }
        return Hearing(values: parts.reduce(into: Data()) { $0.append($1 ?? Data()) }, columns: columns.count)
    }

    /// Hears a contiguous range of 26 s windows without synthesizing blank
    /// rows for skipped spans (used for partial word-synced documents).
    func hear(
        _ columns: [[Int]],
        song: String? = nil,
        windows: Range<Int>,
        durationSeconds: Double,
        soon: Bool,
        decode: @escaping LyricsAudioAligner.Decode
    ) async -> Hearing? {
        let seconds = Int(durationSeconds.rounded(.up))
        let count = (seconds + Self.step - 1) / Self.step
        let clampedLower = max(0, min(count, windows.lowerBound))
        let clampedUpper = max(clampedLower, min(count, windows.upperBound))
        guard clampedLower < clampedUpper else { return nil }
        let slice = Array(clampedLower..<clampedUpper)
        var parts = [Data?](repeating: nil, count: slice.count)
        defer {
            release()
            MemoryRelief.soon()
        }
        for (index, window) in slice.enumerated() {
            if Task.isCancelled { return nil }
            guard let part = await part(
                window, columns: columns, song: song, durationSeconds: durationSeconds, soon: soon,
                decode: decode, reading: nil
            ) else { return nil }
            parts[index] = part
            if index + 1 < slice.count {
                let restMs = loadedComputeUnits == .cpuOnly ? 900 : 400
                try? await Task.sleep(for: .milliseconds(restMs))
            }
        }
        return Hearing(values: parts.reduce(into: Data()) { $0.append($1 ?? Data()) }, columns: columns.count)
    }

    /// Hears one window and nothing else.
    func hear(
        _ columns: [[Int]], song: String?, window: Int, durationSeconds: Double, soon: Bool,
        decode: @escaping LyricsAudioAligner.Decode
    ) async -> Hearing? {
        defer {
            release()
            MemoryRelief.soon()
        }
        return await part(
            window, columns: columns, song: song, durationSeconds: durationSeconds, soon: soon, decode: decode
        ).map { Hearing(values: $0, columns: columns.count) }
    }

    /// What has been heard of a few songs, so that no part of one is heard
    /// twice: the next song's opening, or a song returned to half way.
    private struct Heard {
        let song: String
        let seconds: Int
        let columns: [[Int]]
        var parts: [Int: Data] = [:]
    }
    private var heard: [Heard] = []

    private func known(_ window: Int, columns: [[Int]], song: String?, seconds: Int) -> Data? {
        heard.first { $0.song == song && $0.seconds == seconds && $0.columns == columns }?.parts[window]
    }

    private func remember(_ part: Data, window: Int, columns: [[Int]], song: String?, seconds: Int) {
        guard let song else { return }
        var entry = Heard(song: song, seconds: seconds, columns: columns)
        if let at = heard.firstIndex(where: { $0.song == song && $0.seconds == seconds && $0.columns == columns }) {
            entry = heard.remove(at: at)
        }
        entry.parts[window] = part
        heard.append(entry)
        if heard.count > 3 { heard.removeFirst() }
    }

    private func needsAudio(_ window: Int, columns: [[Int]], song: String?, seconds: Int) -> Bool {
        if let opening, opening.song == song, opening.window == window { return false }
        return known(window, columns: columns, song: song, seconds: seconds) == nil
    }

    /// One window's rows: from what is known, from what was begun before the
    /// lyric came, or heard now.
    private func part(
        _ window: Int, columns: [[Int]], song: String?, durationSeconds: Double, soon: Bool,
        decode: @escaping LyricsAudioAligner.Decode, reading: Task<[Float]?, Never>? = nil
    ) async -> Data? {
        let seconds = Int(durationSeconds.rounded(.up))
        let frames = Self.frames(in: window, of: seconds)
        guard frames > 0 else { return nil }
        if let part = known(window, columns: columns, song: song, seconds: seconds) { return part }
        if let opening, opening.song == song, opening.window == window, opening.frames == frames {
            let made = await opening.heard.value
            if self.opening?.id == opening.id { self.opening = nil }
            if Task.isCancelled, made == nil { return nil }
            if let made, let part = Self.pick(columns, from: made, frames: frames) {
                remember(part, window: window, columns: columns, song: song, seconds: seconds)
                return Task.isCancelled ? nil : part
            }
        }
        let reading = reading ?? Task {
            await self.audio(from: window * Self.step - Self.context, durationSeconds: durationSeconds, decode: decode)
        }
        guard let audio = await withTaskCancellationHandler(
            operation: { await reading.value }, onCancel: { reading.cancel() }
        ), !Task.isCancelled else { return nil }
        // None of it while iOS has the app in the background.
        while MusicUnderstandingAnalyzer.isBackgrounded {
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return nil }
        }
        // A second's work for a lyric being read now: it does not queue behind
        // the minute a transition can take to plan.
        let turn = UUID()
        if soon { await AnalysisTurns.shared.hurry(turn) }
        guard let part = await AnalysisTurns.take(id: turn, {
            await Task.isCancelled ? nil : self.predict(audio, columns: columns, frames: frames)
        }) else { return nil }
        remember(part, window: window, columns: columns, song: song, seconds: seconds)
        return Task.isCancelled ? nil : part
    }

    /// A window of the song, silent where it runs past either end. A song still
    /// arriving is waited for.
    private func audio(
        from start: Int, durationSeconds: Double, decode: @escaping LyricsAudioAligner.Decode
    ) async -> [Float]? {
        let from = Double(max(0, start))
        let until = min(durationSeconds, Double(start) + Double(Self.window) / Double(Self.rate))
        var samples = [Float](repeating: 0, count: Self.window)
        guard until > from else { return samples }
        var had = 0, stuck = 0
        for attempt in 0..<72 {
            if Task.isCancelled { return nil }
            let region = await Task.detached(priority: .utility) { decode(from, until - from) }.value
            // The last second may be missing: durations are rounded. When more
            // is, and no more comes, the file is shorter than it was said to be.
            let count = region?.samples.count ?? 0
            stuck = count == had ? stuck + 1 : 0
            had = count
            let ended = stuck >= 29 && until >= durationSeconds
            if ended, count == 0 { return samples }
            if let region, Int(region.sampleRate) == Self.rate,
               ended || Double(count) / region.sampleRate >= until - from - 1.5 {
                let offset = Int(((region.startSeconds - Double(start)) * Double(Self.rate)).rounded())
                for (index, sample) in region.samples.enumerated()
                where samples.indices.contains(index + offset) {
                    samples[index + offset] = sample
                }
                return samples
            }
            // The start of a song arrives within a moment of its first note.
            try? await Task.sleep(for: .seconds(attempt < 12 ? 0.25 : 1))
        }
        return nil
    }

    private func predict(_ audio: [Float], columns: [[Int]], frames: Int) -> Data? {
        autoreleasepool { logits(audio).flatMap { Self.pick(columns, from: $0, frames: frames) } }
    }

    /// How likely every letter is in every frame.
    private func logits(_ audio: [Float]) -> MLMultiArray? {
        guard let model = load() else { return nil }
        defer { scheduleRelease() }
        return autoreleasepool {
            var mean: Float = 0, power: Float = 0
            for sample in audio { mean += sample }
            mean /= Float(audio.count)
            for sample in audio { power += (sample - mean) * (sample - mean) }
            let scale = 1 / ((power / Float(audio.count)).squareRoot() + 1e-5)
            do {
                let input = try MLMultiArray(shape: [1, NSNumber(value: Self.window)], dataType: .float16)
                #if arch(arm64)
                input.withUnsafeMutableBufferPointer(ofType: Float16.self) { target, _ in
                    for index in audio.indices { target[index] = Float16((audio[index] - mean) * scale) }
                }
                #else
                let target = input.dataPointer.bindMemory(to: UInt16.self, capacity: audio.count)
                for index in audio.indices { target[index] = Self.float32ToFloat16Bits((audio[index] - mean) * scale) }
                #endif
                let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": input]))
                guard let logits = output.featureValue(for: "logits")?.multiArrayValue,
                      logits.dataType == .float16, logits.shape.count == 3,
                      logits.shape[1].intValue >= (Self.context + Self.step) * Self.framesPerSecond
                else { return nil }
                return logits
            } catch {
                PlaybackDebugLog.shared.record("lyrics: the word timing model failed: \(error.localizedDescription)")
                return nil
            }
        }
    }

    /// The rows of a window that are its own, and the letters the lyric uses.
    private static func pick(_ columns: [[Int]], from logits: MLMultiArray, frames: Int) -> Data? {
        let first = context * framesPerSecond
        var out = [Float](repeating: 0, count: frames * columns.count)
        let row = logits.strides[1].intValue, cell = logits.strides[2].intValue
        #if arch(arm64)
        logits.withUnsafeBufferPointer(ofType: Float16.self) { source in
            for frame in 0..<frames {
                let base = (first + frame) * row
                for (index, same) in columns.enumerated() {
                    // Several columns for one letter: any of them.
                    var top = -Float.infinity
                    for column in same { top = max(top, Float(source[base + column * cell])) }
                    out[frame * columns.count + index] = top
                }
            }
        }
        #else
        let source = logits.dataPointer.bindMemory(to: UInt16.self, capacity: logits.count)
        for frame in 0..<frames {
            let base = (first + frame) * row
            for (index, same) in columns.enumerated() {
                var top = -Float.infinity
                for column in same { top = max(top, Self.float16BitsToFloat32(source[base + column * cell])) }
                out[frame * columns.count + index] = top
            }
        }
        #endif
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    #if !arch(arm64)
    /// IEEE-754 binary32 → binary16 bit conversion so Intel Macs (`x86_64`),
    /// where Swift's `Float16` type is unavailable, can run the float16 Core ML
    /// lyric timing model natively.
    private static func float32ToFloat16Bits(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127
        let mantissa = bits & 0x007F_FFFF
        if exp == 128 {
            return sign | 0x7C00 | (mantissa != 0 ? 0x0200 : 0)
        }
        if exp > 15 { return sign | 0x7C00 }
        if exp >= -14 {
            let halfExp = UInt16(exp + 15) << 10
            let halfMant = UInt16((mantissa + 0x1000) >> 13)
            return sign | (halfExp &+ halfMant)
        }
        if exp >= -24 {
            let shifted = (mantissa | 0x0080_0000) >> UInt32(-14 - exp + 13)
            return sign | UInt16(shifted)
        }
        return sign
    }

    /// IEEE-754 binary16 → binary32 bit conversion for Intel Macs (`x86_64`).
    private static func float16BitsToFloat32(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = UInt32((bits >> 10) & 0x1F)
        let mantissa = UInt32(bits & 0x03FF)
        if exp == 0 {
            if mantissa == 0 { return Float(bitPattern: sign) }
            var m = mantissa
            var e: UInt32 = 127 - 14
            while (m & 0x0400) == 0 { m <<= 1; e -= 1 }
            return Float(bitPattern: sign | (e << 23) | ((m & 0x03FF) << 13))
        }
        if exp == 31 {
            return Float(bitPattern: sign | 0x7F80_0000 | (mantissa << 13))
        }
        return Float(bitPattern: sign | ((exp + (127 - 15)) << 23) | (mantissa << 13))
    }
    #endif

    // MARK: - The model

    private func load() -> MLModel? {
        guard let url = LyricModelFile.compiled else { model = nil; loadedFrom = nil; return nil }
        // On Apple Silicon, route to the Apple Neural Engine (`.cpuAndNeuralEngine`,
        // never `.all` / `.cpuAndGPU` which bloats Metal MPSGraph buffers to >2 GB).
        // On Intel Macs (`x86_64`, no Neural Engine), use paced `.cpuOnly` so
        // word timing runs cleanly without bloating GPU VRAM.
        #if arch(x86_64)
        let desiredUnits: MLComputeUnits = .cpuOnly
        #else
        let desiredUnits: MLComputeUnits = AnalysisResourceGovernor.shared.budget.allowCoreMLAccelerator
            ? .cpuAndNeuralEngine
            : .cpuOnly
        #endif
        if let model, loadedFrom == url, loadedComputeUnits == desiredUnits { return model }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = desiredUnits
        let began = Date()
        guard let loaded = try? MLModel(contentsOf: url, configuration: configuration) else {
            PlaybackDebugLog.shared.record("lyrics: the word timing model did not load")
            return nil
        }
        if alphabet == nil || loadedFrom != url {
            let made = loaded.modelDescription.metadata[.creatorDefinedKey] as? [String: String]
            guard let json = made?["letters"]?.data(using: .utf8),
                  let tokens = try? JSONDecoder().decode([String].self, from: json) else { return nil }
            alphabet = LyricAlphabet(tokens: tokens)
        }
        model = loaded
        loadedFrom = url
        loadedComputeUnits = desiredUnits
        let seconds = Date().timeIntervalSince(began)
        if seconds > 1 {
            PlaybackDebugLog.shared.record(String(format: "lyrics: word timing model ready in %.1f s", seconds))
        }
        return loaded
    }

    /// Needed for seconds a song. Releasing promptly once a pass completes
    /// frees hundreds of MB of Core ML buffers before Automix or playback
    /// allocates its own working memory.
    private func scheduleRelease() {
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            await self?.release()
        }
    }

    private func release() {
        releaseTask?.cancel()
        releaseTask = nil
        model = nil
    }

    /// Releases the Core ML model and cached emission arrays immediately when
    /// entering the background on iOS to cut background memory footprint and
    /// reduce Jetsam risk.
    func releaseForBackground() {
        releaseTask?.cancel()
        releaseTask = nil
        opening?.heard.cancel()
        opening = nil
        heard.removeAll(keepingCapacity: false)
        model = nil
    }
}

/// Where the compiled lyric model lives once it has been downloaded, and
/// whether the listener wants it used.
enum LyricModelFile {
    /// Off until asked for: local on-device word alignment (Core ML or Apple
    /// Speech) only runs when enabled here or requested manually; already
    /// word-synced provider lyrics always display word-by-word automatically.
    static let switchKey = "lyric_word_timing"
    static var wanted: Bool { UserDefaults.standard.bool(forKey: switchKey) }

    static let name = AutomixModelStore.ModelSpec.lyricsCompiledName

    static var url: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("BitChord/Models/\(name)", isDirectory: true)
    }

    /// Nil when it is switched off or not here: nothing then loads it.
    static var compiled: URL? { wanted && FileManager.default.fileExists(atPath: url.path) ? url : nil }
}
