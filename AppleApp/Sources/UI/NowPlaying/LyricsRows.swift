import SwiftUI
import BitChordShared

// How the lyric list is drawn, and how little of it has to move.
//
// The list used to sit inside a frame clock: every display frame re-ran the
// whole pane, asked the shared module three times which lines were being sung
// (each call walking the bridged list), re-split every line's words and rebuilt
// every row. That was one core, flat out, for as long as the lyrics were open.
//
// Now the work is split by how often it actually changes:
// - the document (rows, words, timings) is prepared once per lyric;
// - which lines are sung is read by a ticker that sleeps until the next line,
//   draws nothing and only hands the pane a new focus when it differs;
// - the line being sung is lit by Core Animation on the song's own timeline
//   ([SweptLine]) — nothing is drawn by the app between one line and the next.

/// Where the transport is, for the views that need to know between ticks.
///
/// Handed down rather than a position, so reading the clock is something only
/// the line being sung (and the ticker) does. A position parameter re-ran the
/// whole pane every time it moved.
struct LyricsClock {
    var playing: Bool
    /// How fast the song runs, for what keeps its own time.
    var rate: Double = 1
    var read: (Date) -> Double

    /// The lyric clock in milliseconds: the transport, `offsetMs` behind.
    func lyricMs(at date: Date, offsetMs: Int32) -> Int64 {
        max(0, Int64(read(date) * 1000) - Int64(offsetMs))
    }
}

/// Which lines are being sung, the line the list follows, and the break that is
/// playing. Equatable so the ticker only reports a change.
struct LyricFocusState: Equatable {
    var document: ObjectIdentifier?
    var active: [Int] = []
    var lead = 0
    var gap: Int?
}

/// The shared module's [LyricFocus] over plain arrays.
///
/// The same rules, line for line (`activeRows`, `scrollLead`, `leadRow`), but
/// read from arrays built once per document instead of from a bridged Kotlin
/// list on every frame. `LyricFocusTest` in the shared module is still the
/// specification; change both together.
struct LyricTimeline {
    private let starts: [Int64]
    private let ends: [Int64]
    private let holds: [Bool]
    private let gaps: [Bool]
    let synced: Bool

    static let scrollLeadMinMs: Int64 = 350
    static let scrollLeadMaxMs: Int64 = 500

    init(lines: [LyricLineDto], synced: Bool) {
        var starts: [Int64] = [], ends: [Int64] = [], holds: [Bool] = [], gaps: [Bool] = []
        starts.reserveCapacity(lines.count)
        ends.reserveCapacity(lines.count)
        holds.reserveCapacity(lines.count)
        gaps.reserveCapacity(lines.count)
        starts = Self.startTimes(lines)
        for line in lines {
            ends.append(line.endMs)
            holds.append(line.hasKnownEnd || line.background?.hasKnownEnd == true)
            gaps.append(line.isGap)
        }
        self.starts = starts
        self.ends = ends
        self.holds = holds
        self.gaps = gaps
        self.synced = synced
    }

    /// `LyricFocus.startTimes`: an untimed line in a partly timed lyric sits
    /// between the timed lines around it (a few seconds a line past the last
    /// one) instead of reading as "started at zero", which made the last
    /// untimed line in the song the current one and threw the highlight to a
    /// chorus minutes away while BitChord was still timing the words.
    static func startTimes(_ lines: [LyricLineDto]) -> [Int64] {
        let raw = lines.map(startMs)
        let known = raw.indices.map { $0 == 0 || raw[$0] > 0 }
        if known.allSatisfy({ $0 }) { return raw }
        var starts = raw
        var previous = 0
        var index = 1
        while index < lines.count {
            if known[index] {
                previous = index
                index += 1
                continue
            }
            var next = index
            while next < lines.count, !known[next] { next += 1 }
            let base = raw[previous]
            for missing in index..<next {
                let steps = Int64(missing - previous)
                starts[missing] = next < lines.count
                    ? base + max(raw[next] - base, 0) * steps / Int64(next - previous)
                    : base + untimedLineMs * steps
            }
            index = next
        }
        return starts
    }

    private static let untimedLineMs: Int64 = 4_000

    /// A missing line stamp falls back to the first word's.
    static func startMs(_ line: LyricLineDto) -> Int64 {
        guard line.timeMs == 0 else { return line.timeMs }
        if let first = line.words.map(\.startMs).min() { return first }
        if let first = line.background?.words.map(\.startMs).min() { return first }
        return line.timeMs
    }

    private func lastStarted(by ms: Int64, skippingGaps: Bool = false) -> Int {
        var index = starts.count - 1
        while index >= 0 {
            if starts[index] <= ms, !(skippingGaps && gaps[index]) { return index }
            index -= 1
        }
        return -1
    }

    func focus(at ms: Int64, document: ObjectIdentifier?) -> LyricFocusState {
        guard synced, !starts.isEmpty else { return LyricFocusState(document: document) }
        let latest = lastStarted(by: ms)
        var active: [Int] = []
        if latest >= 0 {
            for index in 0...latest where !gaps[index] {
                if index == latest || (holds[index] && starts[index] <= ms && ms < ends[index]) {
                    active.append(index)
                }
            }
        }
        let lead: Int
        if let first = active.first {
            lead = first
        } else {
            lead = lastStarted(by: ms + scrollLead(latest: latest), skippingGaps: true)
        }
        return LyricFocusState(
            document: document,
            active: active,
            lead: lead < 0 ? 0 : min(lead, starts.count - 1),
            gap: latest >= 0 && gaps[latest] ? latest : nil
        )
    }

    /// The next moment the focus can differ: a line starting or ending, or the
    /// list moving ahead to the coming one.
    func nextChange(after ms: Int64) -> Int64? {
        guard synced else { return nil }
        var next: Int64?
        func offer(_ time: Int64) {
            if time > ms, next.map({ time < $0 }) ?? true { next = time }
        }
        let ahead = ms + scrollLead(latest: lastStarted(by: ms))
        if let coming = starts.first(where: { $0 > ahead }) { offer(ms + coming - ahead) }
        for index in starts.indices {
            offer(starts[index])
            if holds[index] { offer(ends[index]) }
            if starts[index] > ms + 10_000 { break }
        }
        return next
    }

    private func scrollLead(latest: Int) -> Int64 {
        guard latest >= 0, latest + 1 < starts.count else { return Self.scrollLeadMinMs }
        return min(max(starts[latest + 1] - ends[latest], Self.scrollLeadMinMs), Self.scrollLeadMaxMs)
    }
}

struct LyricWord: Equatable {
    let text: String
    let startMs: Int64
    let endMs: Int64
}

/// One lyric line, prepared for drawing: everything the row needs that does not
/// depend on the clock.
struct LyricRow: Identifiable {
    let id: Int
    let isGap: Bool
    /// The line has its own timings. False for the rows of a transcript that
    /// on-device alignment has not reached yet; those stay crisp.
    let timed: Bool
    let secondVoice: Bool
    let rightToLeft: Bool
    /// What the row shows while it is not being sung. The words joined when
    /// there are words, so the line does not reflow as it starts.
    let leadText: String
    let backingText: String?
    /// The same words with their timings attached, for the sweep. Built once
    /// here: the frame clock only changes how they are drawn.
    let leadSwept: Text?
    let backingSwept: Text?
    let timeMs: Int64
    /// Where the break that this row stands for ends, for its dots.
    let untilMs: Int64
}

/// The lyric document as the pane draws it, rebuilt only when the lines do.
final class PreparedLyrics {
    let identity: [ObjectIdentifier]
    let rows: [LyricRow]
    let timeline: LyricTimeline
    let synced: Bool
    /// Some line is sung from the other side, so both voices keep a lane.
    let duet: Bool
    /// Every lyric row has timings (no "partially synced" credit).
    let fullyTimed: Bool

    init(lines: [LyricLineDto]) {
        identity = lines.map(ObjectIdentifier.init)
        let synced = LyricFocus.shared.isSynced(lines: lines)
        self.synced = synced
        timeline = LyricTimeline(lines: lines, synced: synced)
        var rows: [LyricRow] = []
        rows.reserveCapacity(lines.count)
        let starts = LyricTimeline.startTimes(lines)
        for (index, line) in lines.enumerated() {
            rows.append(Self.row(line, at: index, synced: synced,
                                 until: index + 1 < lines.count ? starts[index + 1] : line.endMs))
        }
        self.rows = rows
        duet = lines.contains { $0.alignment == .end }
        let lyricRows = rows.filter { !$0.isGap }
        fullyTimed = lyricRows.allSatisfy(\.timed)
    }

    private static func row(_ line: LyricLineDto, at index: Int, synced: Bool, until: Int64) -> LyricRow {
        let leadText: String
        let backingText: String?
        let leadWords: [LyricWord]
        let backingWords: [LyricWord]
        if let background = line.background, !background.text.isEmpty {
            leadText = line.text
            backingText = background.text.replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
            leadWords = line.words.map(word)
            backingWords = background.words.map(word)
        } else {
            let split = splitBackground(line.text)
            leadText = split.lead
            backingText = line.words.isEmpty ? split.backing : nil
            let backing = backingTokens(line.words.map(\.text))
            leadWords = zip(line.words, backing).filter { !$1 }.map { word($0.0) }
            backingWords = zip(line.words, backing).filter { $1 }.map { word($0.0) }
        }
        let timed = line.timeMs > 0 || line.sungUntilMs != nil ||
            line.words.contains(where: { $0.startMs > 0 || $0.endMs > 0 }) ||
            (line.background?.timeMs ?? 0) > 0 ||
            line.background?.words.contains(where: { $0.startMs > 0 || $0.endMs > 0 }) == true ||
            // A timed document's first line may really start at zero.
            (index == 0 && synced)
        let shown = leadWords.isEmpty ? leadText : LyricLetters.text(leadWords.map(\.text))
        let backingShown = backingWords.isEmpty ? backingText : LyricLetters.text(backingWords.map(\.text))
        return LyricRow(
            id: index,
            isGap: line.isGap,
            timed: timed,
            secondVoice: line.alignment == .end,
            rightToLeft: lyricTextIsRightToLeft(line.text),
            leadText: shown.isEmpty ? "♪" : shown,
            backingText: backingShown.flatMap { $0.isEmpty ? nil : $0 },
            leadSwept: swept(leadWords),
            backingSwept: swept(backingWords),
            timeMs: line.timeMs,
            untilMs: until
        )
    }

    private static func word(_ dto: LyricWordDto) -> LyricWord {
        LyricWord(
            text: dto.text.replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: ""),
            startMs: dto.startMs,
            endMs: dto.endMs
        )
    }

    /// The words as one `Text`, each carrying its timing for the renderer.
    private static func swept(_ words: [LyricWord]) -> Text? {
        guard !words.isEmpty else { return nil }
        var text = Text(verbatim: "")
        for (index, word) in words.enumerated() {
            let piece = Text(verbatim: word.text)
                .customAttribute(LyricWordTiming(startMs: word.startMs, endMs: word.endMs))
            text = index == 0 ? piece
                : LyricLetters.joined(words[index - 1].text, word.text) ? Text("\(text)\(piece)")
                : Text("\(text) \(piece)")
        }
        return text
    }

    /// Which words stand inside brackets, those between the first and the last
    /// too. None do when the brackets hold the whole line: it is what is sung
    /// there, not an answer to something.
    static func backingTokens(_ words: [String]) -> [Bool] {
        let none = words.map { _ in false }
        var depth = 0
        var inside: [Bool] = []
        for word in words {
            let opens = word.trimmingCharacters(in: .whitespaces).hasPrefix("(")
            inside.append(depth > 0 || opens)
            for character in word {
                if character == "(" { depth += 1 }
                if character == ")" { depth -= 1 }
                if depth < 0 { return none }
            }
        }
        return depth != 0 || inside.allSatisfy(\.self) ? none : inside
    }

    /// The same split for a line without words.
    static func splitBackground(_ text: String) -> (lead: String, backing: String?) {
        var depth = 0
        var lead = "", backing = ""
        for character in text {
            switch character {
            case "(":
                depth += 1
                if depth == 1, !backing.isEmpty { backing += " " }
            case ")":
                depth -= 1
                if depth < 0 { return (text, nil) }
            default:
                if depth > 0 { backing.append(character) } else { lead.append(character) }
            }
        }
        func tidy(_ part: String) -> String {
            part.split(separator: " ").joined(separator: " ")
        }
        lead = tidy(lead)
        backing = tidy(backing)
        guard depth == 0, !backing.isEmpty else { return (text, nil) }
        return lead.isEmpty ? (backing, nil) : (lead, backing)
    }
}

/// Holds the prepared document between renders. Not observable: it is a memo,
/// and replacing its contents is never itself a reason to redraw.
final class LyricsDocumentCache {
    private var current: PreparedLyrics?

    func document(for lines: [LyricLineDto]) -> PreparedLyrics {
        if let current, current.identity.count == lines.count,
           zip(current.identity, lines).allSatisfy({ $0 == ObjectIdentifier($1) }) {
            return current
        }
        let prepared = PreparedLyrics(lines: lines)
        current = prepared
        return prepared
    }
}

// MARK: - Look

/// Upstream's lyric motion constants (PlayerLyrics.kt), so the two apps move alike.
enum LyricStyle {
    /// One curve for the dim, the blur, the scale and the scroll.
    static let settle = Animation.timingCurve(0.41, 0, 0.12, 0.99, duration: 0.4)
    static let falloffAlpha: [Double] = [1, 0.8, 0.7, 0.58, 0.46]
    static let falloffAlphaPhone: [Double] = [1, 0.74, 0.6, 0.48, 0.4, 0.34]
    static let falloffBlur: [CGFloat] = [0, 1, 1, 1.7, 2.4]
    static let inactiveScale: CGFloat = 0.98
    static let browsingAlpha = 0.8
    static let unsungAlpha = 0.45
    static let backingAlpha = 0.72
    static let backingScale: CGFloat = 23.0 / 34.0
    static let subScale: CGFloat = 0.55
    static let subAlpha = 0.72
    static let wipeFeather: CGFloat = 30
    static let wordRise: CGFloat = 2
    static let glowAlpha = 0.62
    static let glowRadius: CGFloat = 6
    /// How far past the words a glow is still seen.
    static let glowReach: CGFloat = 20
    /// A note held at least this long glows; quick syllables never do.
    static let heldNoteMs: Int64 = 900
    /// The visible page of lyrics, for telling where a tap landed on it.
    static let page = "lyricsPage"
    static let duetLane: CGFloat = 44
    static let rowInset: CGFloat = 10
}

struct LyricRowLook: Equatable {
    var alpha: Double
    var blur: CGFloat
    var scale: CGFloat
}

// MARK: - Views

/// Reports the focus when it changes. Sleeps until a line is due, waking four
/// times a second in between so a seek is followed too; draws nothing.
struct LyricsFocusTicker: View {
    let document: PreparedLyrics
    let clock: LyricsClock
    let offsetMs: Int32
    let onChange: (LyricFocusState) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: Key(document: ObjectIdentifier(document), playing: clock.playing, offsetMs: offsetMs)) {
                await follow()
            }
    }

    private struct Key: Equatable {
        var document: ObjectIdentifier
        var playing: Bool
        var offsetMs: Int32
    }

    @MainActor
    private func follow() async {
        var last: LyricFocusState?
        while !Task.isCancelled {
            let ms = clock.lyricMs(at: Date(), offsetMs: offsetMs)
            let focus = document.timeline.focus(at: ms, document: ObjectIdentifier(document))
            if focus != last {
                last = focus
                onChange(focus)
            }
            var wait: Int64 = 250
            if clock.playing, let next = document.timeline.nextChange(after: ms) {
                // Closing in by halves keeps the line on time at any speed.
                let left = next - ms
                wait = min(wait, max(12, left > 60 ? left / 2 : left))
            }
            do { try await Task.sleep(for: .milliseconds(wait)) } catch { return }
        }
    }
}

/// What a tap on a row does. Part of the row's equality, so a row that is not
/// redrawn never keeps an out-of-date tap.
enum LyricTapMode: Equatable {
    case pick, seek
}

struct LyricRowView: View, Equatable {
    let row: LyricRow
    let document: ObjectIdentifier
    /// The translation or romanization, small under the words it stands for.
    let sub: String?
    let active: Bool
    let look: LyricRowLook
    let fontSize: CGFloat
    let duet: Bool
    let picked: Bool
    let picking: Bool
    let tapMode: LyricTapMode
    let offsetMs: Int32
    let clock: LyricsClock
    /// Where on the page the tap landed.
    let onTap: (CGPoint) -> Void

    static func == (lhs: LyricRowView, rhs: LyricRowView) -> Bool {
        lhs.row.id == rhs.row.id && lhs.document == rhs.document && lhs.sub == rhs.sub && lhs.active == rhs.active &&
            lhs.look == rhs.look && lhs.fontSize == rhs.fontSize && lhs.duet == rhs.duet &&
            lhs.picked == rhs.picked && lhs.picking == rhs.picking && lhs.tapMode == rhs.tapMode &&
            lhs.offsetMs == rhs.offsetMs && (!lhs.active || (lhs.clock.playing == rhs.clock.playing && lhs.clock.rate == rhs.clock.rate))
    }

    private var trailingSide: Bool { row.secondVoice != row.rightToLeft }

    var body: some View {
        VStack(alignment: row.secondVoice ? .trailing : .leading, spacing: 2) {
            line(row.leadText, swept: row.leadSwept, size: fontSize, unsung: LyricStyle.unsungAlpha, glow: true)
            if let backing = row.backingText {
                line(backing, swept: row.backingSwept, size: fontSize * LyricStyle.backingScale,
                     // As bright as the lead while it waits, under its own dimming.
                     unsung: LyricStyle.unsungAlpha / LyricStyle.backingAlpha, glow: false)
                    .opacity(LyricStyle.backingAlpha)
            }
            if let sub {
                let rightToLeft = lyricTextIsRightToLeft(sub)
                Text(verbatim: sub)
                    .scaledFont(size: fontSize * LyricStyle.subScale, weight: .semibold, design: .default)
                    .foregroundStyle(.white.opacity(LyricStyle.subAlpha))
                    .multilineTextAlignment(row.secondVoice ? .trailing : .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
                    .padding(.top, 2)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: row.secondVoice ? .trailing : .leading)
        .padding(.leading, duet && row.secondVoice ? LyricStyle.duetLane : 0)
        .padding(.trailing, duet && !row.secondVoice ? LyricStyle.duetLane : 0)
        .padding(.vertical, LyricStyle.rowInset * 0.8)
        .padding(.horizontal, LyricStyle.rowInset)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.white.opacity(picked ? 0.16 : (picking ? 0.05 : 0)))
        )
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture(coordinateSpace: .named(LyricStyle.page), perform: onTap)
        .environment(\.layoutDirection, row.rightToLeft ? .rightToLeft : .leftToRight)
        .scaleEffect(look.scale, anchor: trailingSide ? .trailing : .leading)
        .opacity(look.alpha)
        .blur(radius: AnalysisResourceGovernor.shared.isBatterySaverActive ? 0 : look.blur)
        .animation(LyricStyle.settle, value: look)
    }

    @ViewBuilder
    private func line(_ plain: String, swept: Text?, size: CGFloat, unsung: Double, glow: Bool) -> some View {
        Group {
            if active, let swept {
                SweptLine(text: swept, clock: clock, offsetMs: offsetMs, look: LyricSweepLook(
                    unsungAlpha: unsung, rise: LyricStyle.wordRise,
                    glowAlpha: glow ? LyricStyle.glowAlpha : 0, glowRadius: LyricStyle.glowRadius,
                    feather: LyricStyle.wipeFeather, heldNoteMs: LyricStyle.heldNoteMs
                ))
            } else {
                Text(verbatim: plain)
            }
        }
        .scaledFont(size: size, weight: .heavy, design: .default)
        .foregroundStyle(.white)
        .multilineTextAlignment(row.secondVoice ? .trailing : .leading)
        .lineSpacing(size * 0.06)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// An instrumental break, counted out by three dots that light in turn. The row
/// only stands open while the break is playing, so the list carries no hole
/// through the verses either side of it.
struct LyricGapRow: View {
    let row: LyricRow
    let open: Bool
    let look: LyricRowLook
    let offsetMs: Int32
    let clock: LyricsClock
    /// Where on the page the tap landed.
    let onTap: (CGPoint) -> Void

    private let dot: CGFloat = 13
    private let spacing: CGFloat = 5

    var body: some View {
        ZStack(alignment: row.secondVoice ? .trailing : .leading) {
            if open {
                SweptDots(fromMs: row.timeMs, untilMs: row.untilMs, size: dot, spacing: spacing, clock: clock, offsetMs: offsetMs)
                .transition(.opacity.combined(with: .scale(scale: 0.76, anchor: .leading)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: open ? dot + LyricStyle.rowInset * 2 + 16 : 0)
        .padding(.horizontal, LyricStyle.rowInset)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture(coordinateSpace: .named(LyricStyle.page), perform: onTap)
        .opacity(look.alpha)
        .blur(radius: AnalysisResourceGovernor.shared.isBatterySaverActive ? 0 : look.blur)
        .animation(LyricStyle.settle, value: open)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Instrumental break")
        .accessibilityHint("Double-tap to seek to this break")
        .accessibilityAction(named: Text("Seek to instrumental break")) { onTap(.zero) }
    }
}
