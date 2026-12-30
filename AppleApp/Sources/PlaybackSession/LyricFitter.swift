import Foundation
import BitChordShared

/// Times a lyric's words against the song that is playing, whatever language
/// it is in.
///
/// The provider's words are kept as they are. What changes is when: every word
/// is placed where its letters are heard, and a lyric timed for another edition
/// of the song is moved to fit this one.
enum LyricFitter {
    struct Outcome: @unchecked Sendable {
        var lines: [LyricLineDto]
        /// Of the lines that had no word times.
        var coverage: LyricsAudioAligner.Coverage
        var note: String
    }

    /// Below this, on average over its letters, a line was not heard where it
    /// was put. A line kept near its own time by the lyric has little room to
    /// be wrong; one placed by ear alone has the whole song.
    private static let heardGuided: Float = -7
    private static let heardAlone: Float = -4.5
    /// How much better a lyric's words are heard than the same letters in no
    /// order. Over 54 songs the right lyric had at least 0.5, nearly always more
    /// than 1, and nine in ten of other songs' lyrics had less than this.
    private static let sungGain: Float = 0.35
    /// Providers' own word times are moved when they are off by more than this,
    /// and by one amount all through.
    private static let editionMs: Int64 = 90

    /// Hears the song from `start`, where the listener is. With `soon`, for the
    /// song that is playing, it does not wait its turn, and the lines around
    /// `start` are handed to `early` before the rest is done.
    static func fit(
        _ lines: [LyricLineDto], song: String? = nil, durationSeconds: Double, from start: Double = 0, soon: Bool,
        decode: @escaping LyricsAudioAligner.Decode, early: @escaping @MainActor ([LyricLineDto]) -> Void = { _ in }
    ) async -> Outcome? {
        guard let alphabet = await LyricListener.shared.letters() else { return nil }
        let letters = LyricLetters(lines: slots(lines), alphabet: alphabet)
        guard letters.letters.count >= 12 else { return nil }
        let input = Box(lines)
        let began = Date()
        if let checked = await check(
            lines, letters: letters, song: song, durationSeconds: durationSeconds, from: start, soon: soon, decode: decode
        ) {
            var outcome = checked
            outcome.note += String(format: ", in %.1f s", Date().timeIntervalSince(began))
            return outcome
        }
        if Task.isCancelled { return nil }
        // For partially word-synced documents that already have line times,
        // hear ONLY the contiguous 26 s window spans covering untimed lines,
        // align only the lines inside each heard span, and leave already
        // word-synced provider lines untouched (never feeding zero-filled
        // windows or running `anotherSong` on a partial hearing).
        if let runs = untimedWindowRuns(in: lines, durationSeconds: durationSeconds),
           let partial = await fitPartial(
               lines, letters: letters, runs: runs, song: song,
               durationSeconds: durationSeconds, soon: soon, decode: decode
           ) {
            var outcome = partial
            outcome.note += String(format: ", in %.1f s", Date().timeIntervalSince(began))
            return outcome
        }
        if Task.isCancelled { return nil }
        let edition = Edition()
        guard let hearing = await LyricListener.shared.hear(
            letters.columns, song: song, durationSeconds: durationSeconds, from: start, soon: soon,
            decode: decode,
            soFar: { hearing, seconds in
                guard soon, let part = await trusted(letters, in: hearing, within: seconds, first: edition.shift),
                      !Task.isCancelled else { return false }
                edition.shift = part.shift
                let outcome = timed(input.value, letters: part.letters, by: part.fit)
                PlaybackDebugLog.shared.record(String(
                    format: "lyrics: words for %d-%d s ready in %.1f s, offset %lld ms",
                    seconds.lowerBound, seconds.upperBound, Date().timeIntervalSince(began), part.fit.offsetMs
                ))
                await early(outcome.lines)
                return true
            }
        ), !Task.isCancelled else { return nil }
        return await placeAll(letters, in: hearing, durationSeconds: durationSeconds, shift: edition.shift).map {
            var outcome = anotherSong(input.value, letters: letters, by: $0, durationSeconds: durationSeconds)
                ?? timed(input.value, letters: letters, by: $0)
            outcome.note += String(format: ", in %.1f s", Date().timeIntervalSince(began))
            return outcome
        }
    }

    enum Opening {
        /// Nothing sung in it needs times.
        case nothing
        /// The lyric with its opening lines timed.
        case timed([LyricLineDto])
        /// The opening alone does not say where the words fall.
        case needsWhole
    }

    /// The next song's share of the work, done while this one plays. Usually
    /// only its opening is heard: the rest is heard, faster than it is sung,
    /// once the song is on, and never for a song that is skipped.
    static func prepare(
        _ lines: [LyricLineDto], song: String, durationSeconds: Double, decode: @escaping LyricsAudioAligner.Decode
    ) async -> Opening {
        // Its words can light at once with the times they came with.
        guard lines.contains(where: LyricsAudioAligner.needsWords) else { return .nothing }
        guard let alphabet = await LyricListener.shared.letters() else { return .nothing }
        let letters = LyricLetters(lines: slots(lines), alphabet: alphabet)
        guard letters.letters.count >= 12 else { return .nothing }
        guard letters.lines.allSatisfy({ $0.startMs >= 0 }) else { return .needsWhole }
        guard let hearing = await LyricListener.shared.hear(
            letters.columns, song: song, windows: 0..<LyricListener.openingWindows,
            durationSeconds: durationSeconds, soon: false, decode: decode
        ) else { return .nothing }
        let opening = 0..<min(LyricListener.openingWindows * LyricListener.step, Int(durationSeconds.rounded(.up)))
        // Too few lines agree yet: only the whole song tells where they go.
        guard let part = await trusted(letters, in: hearing, within: opening) else {
            return whole(letters, within: opening) == nil ? .nothing : .needsWhole
        }
        return .timed(timed(lines, letters: part.letters, by: part.fit).lines)
    }

    /// Part of a lyric, and where it was heard. `shift` is how far its lines
    /// were moved before it was fitted.
    private struct Part {
        let letters: LyricLetters
        let fit: LyricFitRec
        let shift: Int64
        /// Lines that agree with the lyric's own times.
        var agreeing: Float { fit.support * Float(letters.lines.count) }
        /// A long part may be believed on a smaller share: that many lines do
        /// not agree by chance.
        var believed: Bool {
            (fit.support >= earlySupport && agreeing >= 5) || (fit.support >= clearSupport && agreeing.rounded() >= 10)
        }
    }

    /// The shift that has been found for the song being heard.
    private final class Edition: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64 = 0
        var shift: Int64 {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    /// Where the lines of a part of the song fall, when enough of them agree
    /// with the lyric's own times for the part to be believed by itself. A
    /// lyric timed for another edition, with a longer intro say, is believed
    /// when its lines agree on one shift and no other comes close.
    private static func trusted(
        _ letters: LyricLetters, in hearing: LyricListener.Hearing, within seconds: Range<Int>, first: Int64 = 0
    ) async -> Part? {
        func part(by shift: Int64) async -> Part? {
            guard let some = whole(letters, within: seconds, by: shift),
                  let fit = await place(some, in: hearing, from: seconds.lowerBound, by: shift), fit.guided else { return nil }
            return Part(letters: some, fit: fit, shift: shift)
        }
        let start = await part(by: first)
        if let start, start.fit.support >= earlySupport { return start }
        var tried = [start].compactMap { $0 }
        for shift in stride(from: -furthestShift, through: furthestShift, by: 2_000) where shift != first {
            if Task.isCancelled { return nil }
            if let part = await part(by: shift) { tried.append(part) }
        }
        guard let best = tried.max(by: { $0.agreeing < $1.agreeing }),
              best.believed else { return nil }
        let next = tried.filter { abs($0.fit.offsetMs - best.fit.offsetMs) > 400 }.map(\.agreeing).max() ?? 0
        return best.agreeing - next >= 3 ? best : nil
    }

    /// Where every line of the song falls. A lyric too far off for its times to
    /// guide the fit is moved first, by the shift found while listening or, for
    /// a song heard before, by the one its opening gives.
    private static func placeAll(
        _ letters: LyricLetters, in hearing: LyricListener.Hearing, durationSeconds: Double, shift: Int64
    ) async -> LyricFitRec? {
        func moved(by shift: Int64) async -> LyricFitRec? {
            guard shift != 0, let fit = await place(letters, in: hearing, from: 0, by: shift),
                  fit.guided, fit.support >= clearSupport else { return nil }
            return fit
        }
        if let fit = await moved(by: shift) { return fit }
        let fit = await place(letters, in: hearing, from: 0)
        guard let fit, !fit.guided, letters.lines.allSatisfy({ $0.startMs >= 0 }) else { return fit }
        let opening = 0..<min(80, Int(durationSeconds.rounded(.up)))
        let rows = Int(Double(opening.upperBound) * 1000 / LyricListener.frameMs)
        let part = LyricListener.Hearing(
            values: Data(hearing.values.prefix(rows * hearing.columns * MemoryLayout<Float32>.size)), columns: hearing.columns
        )
        guard let found = await trusted(letters, in: part, within: opening) else { return fit }
        return await moved(by: found.shift) ?? fit
    }

    /// For a lyric that came with a time for every word: two half minutes of the
    /// song, one near its start and one near its end, say whether those times
    /// belong to this recording. Nil when they do not settle it, and the whole
    /// song has to be heard.
    private static func check(
        _ lines: [LyricLineDto], letters: LyricLetters, song: String?, durationSeconds: Double,
        from start: Double, soon: Bool, decode: @escaping LyricsAudioAligner.Decode
    ) async -> Outcome? {
        guard !lines.contains(where: LyricsAudioAligner.needsWords) else { return nil }
        let seconds = Int(durationSeconds.rounded(.up))
        let windows = stride(from: 0, to: seconds, by: LyricListener.step).map { from -> (range: Range<Int>, words: Int) in
            let range = from..<min(seconds, from + LyricListener.step)
            return (range, whole(letters, within: range)?.letterWords.last.map { Int($0) + 1 } ?? 0)
        }
        // Enough words that half of them, clearly heard, still settle it.
        let full = windows.indices.filter { windows[$0].words >= 40 }
        let here = Int(start) / LyricListener.step
        guard let one = full.first(where: { $0 >= here }) ?? full.first,
              let two = full.last(where: { $0 >= one + 2 }) ?? full.first(where: { $0 + 2 <= one })
        else { return nil }
        var shifts: [Int64] = []
        for window in [one, two] {
            let range = windows[window].range
            guard let some = whole(letters, within: range),
                  let hearing = await LyricListener.shared.hear(
                    some.columns, song: song, window: window, durationSeconds: durationSeconds, soon: soon, decode: decode
                  ),
                  let fit = await place(some, in: hearing, from: range.lowerBound), fit.guided,
                  let shift = agreed(lines, letters: some, by: fit) else { return nil }
            shifts.append(shift)
        }
        guard abs(shifts[0] - shifts[1]) <= editionMs else { return nil }
        let shift = (shifts[0] + shifts[1]) / 2
        let moved = abs(shift) >= editionMs
        return Outcome(
            lines: moved ? lines.map { line in copy(line, by: shift, background: line.background.map { copy($0, by: shift, background: nil) }) } : lines,
            coverage: .init(timed: 0, total: 0),
            note: "the provider's words checked" + (moved ? ", moved \(shift) ms" : "")
        )
    }

    /// For a partially word-synced lyric with reliable line timestamps, returns
    /// sorted contiguous 26 s window ranges covering untimed lines (with
    /// 1-window padding for anchor context). Returns nil when the whole song
    /// should be heard instead.
    private static func untimedWindowRuns(in lines: [LyricLineDto], durationSeconds: Double) -> [Range<Int>]? {
        let hasProviderWords = lines.contains { !$0.isGap && !$0.words.isEmpty }
        guard hasProviderWords else { return nil }
        let seconds = Int(durationSeconds.rounded(.up))
        let count = (seconds + LyricListener.step - 1) / LyricListener.step
        guard count >= 3 else { return nil }
        var windows = Set<Int>()
        for (index, line) in lines.enumerated() where LyricsAudioAligner.needsWords(line) {
            guard line.timeMs > 0 || index == 0 else { return nil }
            let startSec = max(0, Int(line.timeMs / 1000))
            let endSec: Int
            if let nextStart = lines.dropFirst(index + 1).first(where: { $0.timeMs > 0 })?.timeMs {
                endSec = max(startSec, Int(nextStart / 1000))
            } else {
                endSec = min(seconds, startSec + 15)
            }
            let firstWin = max(0, startSec / LyricListener.step - 1)
            let lastWin = min(count - 1, endSec / LyricListener.step + 1)
            for w in firstWin...lastWin { windows.insert(w) }
        }
        guard !windows.isEmpty, windows.count < count else { return nil }
        let sorted = windows.sorted()
        var runs: [Range<Int>] = []
        var runStart = sorted[0]
        var runEnd = sorted[0] + 1
        for w in sorted.dropFirst() {
            if w == runEnd {
                runEnd = w + 1
            } else {
                runs.append(runStart..<runEnd)
                runStart = w
                runEnd = w + 1
            }
        }
        runs.append(runStart..<runEnd)
        return runs
    }

    /// Fits only the untimed lines inside each contiguous heard window run,
    /// leaving every already word-synced provider line untouched.
    private static func fitPartial(
        _ lines: [LyricLineDto],
        letters: LyricLetters,
        runs: [Range<Int>],
        song: String?,
        durationSeconds: Double,
        soon: Bool,
        decode: @escaping LyricsAudioAligner.Decode
    ) async -> Outcome? {
        let seconds = Int(durationSeconds.rounded(.up))
        var out = lines
        var timedIndices = Set<Int>()
        var heardAnyRun = false
        for run in runs {
            if Task.isCancelled { return nil }
            let secRange = (run.lowerBound * LyricListener.step)..<min(seconds, run.upperBound * LyricListener.step)
            guard let some = whole(letters, within: secRange) else { continue }
            guard let hearing = await LyricListener.shared.hear(
                some.columns, song: song, windows: run, durationSeconds: durationSeconds, soon: soon, decode: decode
            ) else { return nil }
            heardAnyRun = true
            guard let fit = await place(some, in: hearing, from: secRange.lowerBound), fit.guided else { continue }
            let (words, sure) = heard(some, by: fit)
            for (slot, line) in some.lines.enumerated() where sure[slot] {
                let targetLine = out[line.index]
                let made = zip(line.words, words[slot]).map {
                    LyricWordDto(startMs: $1.startMs, endMs: $1.endMs, text: $0)
                }
                guard let first = made.first, let last = made.last else { continue }
                if line.background {
                    if let bg = targetLine.background, bg.words.isEmpty {
                        let updatedBg = LyricLineDto(
                            timeMs: max(1, first.startMs), text: bg.text, words: made,
                            sungUntilMs: KotlinLong(value: last.endMs), background: nil, alignment: bg.alignment
                        )
                        out[line.index] = copy(targetLine, by: 0, background: updatedBg)
                    }
                } else if targetLine.words.isEmpty {
                    out[line.index] = LyricLineDto(
                        timeMs: max(1, first.startMs), text: targetLine.text, words: made,
                        sungUntilMs: KotlinLong(value: last.endMs), background: targetLine.background, alignment: targetLine.alignment
                    )
                    timedIndices.insert(line.index)
                }
            }
        }
        guard heardAnyRun else { return nil }
        let total = lines.filter(LyricsAudioAligner.needsWords).count
        let timedCount = timedIndices.count
        return Outcome(
            lines: inOrder(out),
            coverage: .init(timed: timedCount, total: total),
            note: String(format: "%d of %d untimed lines fitted (partial windows)", timedCount, total)
        )
    }

    /// How many of the lines heard so far must agree on where the lyric sits
    /// before their words are shown ahead of the rest.
    private static let earlySupport: Float = 0.6
    /// The same for many lines, or the whole song.
    private static let clearSupport: Float = 0.5
    /// Editions of a song seldom start further apart than this.
    private static let furthestShift: Int64 = 20_000

    /// `start` is the second of the song the hearing begins at. The lines are
    /// moved `by` that much first, which the fit's offset then includes.
    private static func place(
        _ letters: LyricLetters, in hearing: LyricListener.Hearing, from start: Int, by moved: Int64 = 0
    ) async -> LyricFitRec? {
        let shift = Int64(start) * 1000
        return await Task.detached(priority: .userInitiated) {
            var fit = fitLyrics(
                emissions: hearing.values, columns: UInt32(hearing.columns), frameMs: LyricListener.frameMs,
                letters: letters.letters, letterWords: letters.letterWords, wordLines: letters.wordLines,
                lineStartsMs: letters.lines.map { $0.startMs < 0 ? -1 : max(0, $0.startMs + moved - shift) }
            )
            if moved != 0, let offset = fit?.offsetMs { fit?.offsetMs = offset + moved }
            if shift > 0, let words = fit?.words {
                fit?.words = words.map {
                    $0.startMs < 0 ? $0
                        : LyricWordFitRec(startMs: $0.startMs + shift, endMs: $0.endMs + shift, confidence: $0.confidence)
                }
            }
            return fit
        }.value
    }

    /// The lines sung from start to end within `seconds`, by their own times
    /// moved `by` that much.
    private static func whole(_ letters: LyricLetters, within seconds: Range<Int>, by shift: Int64 = 0) -> LyricLetters? {
        let from = (seconds.lowerBound == 0 ? 0 : Int64(seconds.lowerBound + 1) * 1000) - shift
        let until = Int64(seconds.upperBound - 1) * 1000 - shift
        guard letters.lines.allSatisfy({ $0.startMs >= 0 }),
              let first = letters.lines.firstIndex(where: { $0.startMs >= from }) else { return nil }
        // A line is over once the next has begun.
        let last = (letters.lines.firstIndex { $0.startMs > until } ?? letters.lines.count) - 1
        guard last - first >= 3 else { return nil }
        return letters.only(first..<last)
    }

    private struct Box: @unchecked Sendable {
        let value: [LyricLineDto]
        init(_ value: [LyricLineDto]) { self.value = value }
    }

    /// Every sung line, and each second voice after the line it answers.
    private static func slots(_ lines: [LyricLineDto]) -> [LyricLetters.Line] {
        let timed = lines.contains { $0.timeMs > 0 }
        return lines.enumerated().flatMap { index, line -> [LyricLetters.Line] in
            guard !line.isGap else { return [] }
            func slot(_ part: LyricLineDto, background: Bool) -> LyricLetters.Line {
                let start = part.words.first?.startMs ?? (part.timeMs > 0 ? part.timeMs : line.timeMs)
                return LyricLetters.Line(
                    index: index, background: background, startMs: timed && (start > 0 || index == 0) ? start : -1,
                    words: part.words.isEmpty ? LyricLetters.words(in: part.text) : part.words.map(\.text)
                )
            }
            return [slot(line, background: false)] + (line.background.map { [slot($0, background: true)] } ?? [])
        }
    }

    /// Every slot's words where they were heard, and whether they were.
    private static func heard(_ letters: LyricLetters, by fit: LyricFitRec) -> (words: [[LyricWordFitRec]], sure: [Bool]) {
        var words: [[LyricWordFitRec]] = Array(repeating: [], count: letters.lines.count)
        for (index, line) in letters.wordLines.enumerated() { words[Int(line)].append(fit.words[index]) }

        let sure = zip(letters.lines, words).map { slot, line -> Bool in
            // A Korean, Chinese or Japanese letter is a whole syllable, two or
            // three sounds that each cost something, and right ones score lower.
            let room: Float = slot.words.contains { $0.unicodeScalars.contains(where: LyricLetters.isSyllable) } ? 1.6 : 1
            let heard = line.map(\.confidence).filter { !$0.isNaN }
            guard !heard.isEmpty, line.allSatisfy({ $0.startMs >= 0 }) else { return false }
            return heard.reduce(0, +) / Float(heard.count) >= (fit.guided ? heardGuided : heardAlone) * room
        }
        return (words, sure)
    }

    /// The lyric as it came, when the song was heard and does not sing it. One
    /// with only part of the song's words cannot be told from another song's,
    /// so it is left alone.
    private static func anotherSong(
        _ lines: [LyricLineDto], letters: LyricLetters, by fit: LyricFitRec, durationSeconds: Double
    ) -> Outcome? {
        guard let gain = fit.gain, gain < sungGain, Double(fit.words.count) >= durationSeconds,
              let last = letters.lines.last,
              last.startMs < 0 || Double(last.startMs) >= durationSeconds * 600 else { return nil }
        return Outcome(
            lines: lines,
            coverage: .init(timed: 0, total: lines.filter(LyricsAudioAligner.needsWords).count, anotherSong: true),
            note: String(format: "another song's words, %.2f better than none", gain)
        )
    }

    static func timed(_ lines: [LyricLineDto], letters: LyricLetters, by fit: LyricFitRec) -> Outcome {
        let (words, sure) = heard(letters, by: fit)
        let given = providerTimes(lines, letters: letters, words: words, sure: sure)

        var fresh: [Int: (lead: [LyricWordDto]?, background: [LyricWordDto]?)] = [:]
        for (slot, line) in letters.lines.enumerated() where sure[slot] {
            let made = zip(line.words, words[slot]).map {
                LyricWordDto(startMs: $1.startMs, endMs: $1.endMs, text: $0)
            }
            if line.background { fresh[line.index, default: (nil, nil)].background = made }
            else { fresh[line.index, default: (nil, nil)].lead = made }
        }

        // Line times follow the recording too, so a line left without word
        // times still changes with its neighbours. Where the lyric had none of
        // use, a doubtful line stands between two that were heard, so where it
        // was put is close; without enough of those the lyric stays as it was.
        let lineShift = fit.guided ? fit.offsetMs : 0
        let placed = !fit.guided && sure.filter { $0 }.count * 2 >= sure.count
        if !fit.guided, !placed { fresh = [:] }
        var coverage = LyricsAudioAligner.Coverage(timed: 0, total: 0)
        var heardAt: [Int: Int64] = [:]
        if placed {
            for (slot, line) in letters.lines.enumerated() where !line.background {
                heardAt[line.index] = words[slot].first { $0.startMs >= 0 }?.startMs
            }
        }
        let out = lines.enumerated().map { index, line -> LyricLineDto in
            func retimed(_ part: LyricLineDto, _ heard: [LyricWordDto]?, _ background: LyricLineDto?) -> LyricLineDto {
                if !part.words.isEmpty, given != .otherRecording {
                    guard case .shifted(let by) = given else { return copy(part, by: 0, background: background) }
                    return copy(part, by: by, background: background)
                }
                guard let heard, let first = heard.first, let last = heard.last else {
                    guard let at = heardAt[index] else { return copy(part, by: lineShift, background: background) }
                    return LyricLineDto(
                        timeMs: max(1, at), text: part.text, words: [], sungUntilMs: nil,
                        background: background, alignment: part.alignment
                    )
                }
                return LyricLineDto(
                    timeMs: max(1, first.startMs), text: part.text, words: heard,
                    sungUntilMs: KotlinLong(value: last.endMs), background: background, alignment: part.alignment
                )
            }
            let background = line.background.map { retimed($0, fresh[index]?.background, nil) }
            if LyricsAudioAligner.needsWords(line) {
                coverage.total += 1
                if fresh[index]?.lead != nil { coverage.timed += 1 }
            }
            return retimed(line, fresh[index]?.lead, background)
        }
        let note = String(
            format: "%d of %d lines, offset %lld ms (%.0f%% agree), %@, fit %.1f%@",
            coverage.timed, coverage.total, fit.offsetMs, fit.support * 100,
            fit.guided ? "by line times" : "by ear", fit.score, given.note
        )
        return Outcome(lines: inOrder(out), coverage: coverage, note: note)
    }

    // MARK: - Word times that came with the lyric

    private enum Given: Equatable {
        case fine, shifted(Int64), otherRecording

        var note: String {
            switch self {
            case .fine: ""
            case .shifted(let by): ", moved the provider's words \(by) ms"
            case .otherRecording: ", the provider's words are for another recording"
            }
        }
    }

    /// How far from the provider's times the words were heard, in order.
    private static func differences(
        _ lines: [LyricLineDto], letters: LyricLetters, words: [[LyricWordFitRec]], sure: [Bool]
    ) -> [Int64] {
        var differences: [Int64] = []
        for (slot, line) in letters.lines.enumerated() where sure[slot] {
            let part = line.background ? lines[line.index].background : lines[line.index]
            guard let part, part.words.count == words[slot].count else { continue }
            for (theirs, ours) in zip(part.words, words[slot]) where ours.confidence > -2 {
                differences.append(ours.startMs - theirs.startMs)
            }
        }
        return differences.sorted()
    }

    /// The one amount the provider's words are off by, when nearly all of those
    /// heard agree on it.
    private static func agreed(_ lines: [LyricLineDto], letters: LyricLetters, by fit: LyricFitRec) -> Int64? {
        let (words, sure) = heard(letters, by: fit)
        let differences = differences(lines, letters: letters, words: words, sure: sure)
        guard differences.count >= 20 else { return nil }
        let middle = differences[differences.count / 2]
        return differences.filter { abs($0 - middle) <= 250 }.count * 10 >= differences.count * 8 ? middle : nil
    }

    /// Whether the provider's word times fit this recording.
    private static func providerTimes(
        _ lines: [LyricLineDto], letters: LyricLetters, words: [[LyricWordFitRec]], sure: [Bool]
    ) -> Given {
        let differences = differences(lines, letters: letters, words: words, sure: sure)
        guard differences.count >= 20 else { return .fine }
        let middle = differences[differences.count / 2]
        let agreeing = differences.filter { abs($0 - middle) <= 250 }.count
        if agreeing * 10 >= differences.count * 6 {
            return abs(middle) >= editionMs ? .shifted(middle) : .fine
        }
        // These are the words heard best. When they hardly ever fall where the
        // provider has them, its times are not this recording's.
        return agreeing * 10 < differences.count * 3 ? .otherRecording : .fine
    }

    private static func copy(_ line: LyricLineDto, by shift: Int64, background: LyricLineDto?) -> LyricLineDto {
        LyricLineDto(
            timeMs: line.timeMs > 0 ? max(1, line.timeMs + shift) : line.timeMs, text: line.text,
            words: line.words.map {
                LyricWordDto(startMs: max(0, $0.startMs + shift), endMs: max(1, $0.endMs + shift), text: $0.text)
            },
            sungUntilMs: line.sungUntilMs.map { KotlinLong(value: max(1, $0.int64Value + shift)) },
            background: background, alignment: line.alignment
        )
    }

    /// A line that kept its given time must not start before one above it that
    /// was heard later: the highlight would run backwards.
    private static func inOrder(_ lines: [LyricLineDto]) -> [LyricLineDto] {
        var next = Int64.max
        return lines.reversed().map { line -> LyricLineDto in
            let start = line.words.first?.startMs ?? line.timeMs
            defer { if start > 0 { next = min(next, max(start, 1)) } }
            guard line.words.isEmpty, line.timeMs > next else { return line }
            return LyricLineDto(
                timeMs: next, text: line.text, words: [], sungUntilMs: line.sungUntilMs,
                background: line.background, alignment: line.alignment
            )
        }.reversed()
    }
}
