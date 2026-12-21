import SwiftUI
import BitChordShared

// The compact now-singing strip on the Now Playing screen.
//
// Three kinds of lyric, three kinds of strip:
//
// - Word-synced: each word lights as it is sung, swept by a feathered
//   wavefront on the playback clock — the same technique the full lyrics
//   pane uses, scaled down for a one-or-two-line strip.
// - Line-synced: the active line hands over with a vertical slide and
//   crossfade (crossfade alone under Reduce Motion), and an instrumental
//   break counts itself out with three dots that light in turn.
// - Unsynced or absent: a plain status line — looking, none, or off.
//
// The strip draws only the content. The tap target and accessibility live in
// the caller, so the whole row stays one button.

/// Visual constants for the compact strip, scaled down from `LyricStyle`
/// (which is tuned for the 34 pt full-pane rows).
enum LyricStripStyle {
    static let settle = Animation.timingCurve(0.41, 0, 0.12, 0.99, duration: 0.35)
    static let unsungAlpha = 0.40
    static let wordRise: CGFloat = 1.5
    static let glowAlpha = 0.5
    static let glowRadius: CGFloat = 3
    static let wipeFeather: CGFloat = 16
    static let heldNoteMs: Int64 = 700
    static let fontSize: CGFloat = 15
    static let statusFontSize: CGFloat = 13
    static let dotSize: CGFloat = 6
    static let dotSpacing: CGFloat = 5
    static let lineSpacing: CGFloat = 2
}

/// A word's timing, carried on its glyph run to the strip renderer.
/// Mirrors `LyricWordTiming` but kept local so the strip owns its constants.
struct LyricStripWordTiming: TextAttribute {
    let startMs: Int64
    let endMs: Int64
}

/// Draws one line of the compact strip: words ahead of the singer held back
/// at reduced opacity, the sung part lit by a feathered wavefront, each word
/// lifting slightly as it is reached, and a soft bloom on notes held long
/// enough to see. Drawing only — layout is the `Text`'s own.
///
/// Under Reduce Motion the decorative parts — the per-word rise and the held-
/// note bloom — are suppressed; the wavefront sweep itself stays because it
/// is the functional indication of which word is being sung, not decoration.
struct LyricStripSweepRenderer: TextRenderer {
    var ms: Int64
    var glow: Bool
    var reduceMotion: Bool = false

    var displayPadding: EdgeInsets {
        let room = LyricStripStyle.glowRadius * 2
        return EdgeInsets(top: room, leading: room, bottom: room, trailing: room)
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                guard let timing = run[LyricStripWordTiming.self] else {
                    var dim = context
                    dim.opacity = LyricStripStyle.unsungAlpha
                    dim.draw(run)
                    continue
                }
                draw(run, timing: timing, in: context)
            }
        }
    }

    private func draw(_ run: Text.Layout.Run, timing: LyricStripWordTiming, in base: GraphicsContext) {
        let span = max(1, timing.endMs - timing.startMs)
        let progress = min(1, max(0, Double(ms - timing.startMs) / Double(span)))
        var context = base
        if progress > 0, !reduceMotion {
            let rise = 1 - pow(1 - min(1, progress * 3), 3)
            context.translateBy(x: 0, y: -LyricStripStyle.wordRise * rise)
        }
        if progress >= 1 {
            context.draw(run)
            return
        }
        var dim = context
        dim.opacity = LyricStripStyle.unsungAlpha
        dim.draw(run)
        guard progress > 0 else { return }

        let rect = run.typographicBounds.rect
        if glow, !reduceMotion, span >= LyricStripStyle.heldNoteMs {
            let envelope = sin(Double.pi * progress)
            var halo = context
            halo.addFilter(.blur(radius: LyricStripStyle.glowRadius))
            halo.opacity = LyricStripStyle.glowAlpha * envelope
            halo.draw(run)
        }

        let feather = LyricStripStyle.wipeFeather
        let travel = rect.width + feather
        let rtl = run.layoutDirection == .rightToLeft
        let edge = rtl ? rect.maxX + feather - progress * travel : rect.minX - feather + progress * travel
        let band = rect.insetBy(dx: -feather, dy: -LyricStripStyle.glowRadius)
        var lit = context
        lit.clipToLayer { mask in
            mask.fill(
                Path(band),
                with: .linearGradient(
                    Gradient(colors: [.white, .white.opacity(0)]),
                    startPoint: CGPoint(x: edge, y: band.midY),
                    endPoint: CGPoint(x: rtl ? edge - feather : edge + feather, y: band.midY)
                )
            )
        }
        lit.draw(run)
    }
}

struct LyricStripView: View {
    let lines: [LyricLineDto]
    let clock: LyricsClock
    let offsetMs: Int32
    let loading: Bool
    let unavailable: Bool
    let hasTrack: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cache = LyricsDocumentCache()
    @State private var focus = LyricFocusState()

    private var document: PreparedLyrics {
        cache.document(for: lines)
    }

    /// The focus the ticker last reported, or — for a document it has not seen
    /// yet — one read straight off the clock, so a new lyric opens on the right
    /// line instead of on the first one for a frame.
    private func effectiveFocus(for document: PreparedLyrics) -> LyricFocusState {
        if focus.document == ObjectIdentifier(document) { return focus }
        return document.timeline.focus(
            at: clock.lyricMs(at: Date(), offsetMs: offsetMs),
            document: ObjectIdentifier(document)
        )
    }

    /// The handover between lines: a vertical slide and crossfade, or a bare
    /// crossfade when Reduce Motion is on.
    private var lineTransition: AnyTransition {
        reduceMotion
            ? .opacity.animation(.easeInOut(duration: 0.25))
            : .asymmetric(
                insertion: .opacity.combined(with: .offset(y: 10)),
                removal: .opacity.combined(with: .offset(y: -10))
            ).animation(LyricStripStyle.settle)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Text("Ag\nAg")
                .scaledFont(size: LyricStripStyle.fontSize, weight: .semibold, design: .rounded)
                .lineSpacing(LyricStripStyle.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .accessibilityHidden(true)
            if lines.isEmpty {
                statusLine
            } else {
                let doc = document
                stripContent(for: doc)
                    .background {
                        LyricsFocusTicker(document: doc, clock: clock, offsetMs: offsetMs) { next in
                            if next != focus { focus = next }
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : LyricStripStyle.settle, value: focus)
    }

    @ViewBuilder
    private func stripContent(for document: PreparedLyrics) -> some View {
        let currentFocus = effectiveFocus(for: document)

        if !document.synced {
            // Unsynced transcript: no line is "current" at any playhead, so
            // the strip shows the same status the old text strip showed.
            statusLine
        } else if let gapIndex = currentFocus.gap,
           document.rows.indices.contains(gapIndex) {
            // Instrumental break — three dots counting through the gap.
            gapDots(for: document.rows[gapIndex])
                .transition(.opacity.animation(.easeInOut(duration: 0.3)))
                .id("gap-\(gapIndex)")
        } else if let activeIndex = currentFocus.active.first,
                  document.rows.indices.contains(activeIndex) {
            let row = document.rows[activeIndex]
            if row.timed, let swept = strippedSweptText(for: row) {
                // Word-synced: sweep each word on the playback clock.
                wordSweptLine(row: row, swept: swept)
                    .transition(lineTransition)
                    .id("line-\(activeIndex)")
            } else {
                // Line-synced only: crisp text with a handover transition.
                plainLine(row: row)
                    .transition(lineTransition)
                    .id("line-\(activeIndex)")
            }
        } else if document.rows.indices.contains(currentFocus.lead) {
            // Between lines or before the first: show the upcoming line dimmed.
            let row = document.rows[currentFocus.lead]
            Text(verbatim: row.leadText)
                .scaledFont(size: LyricStripStyle.fontSize, weight: .semibold, design: .rounded)
                .foregroundStyle(.white.opacity(0.38))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .lineSpacing(LyricStripStyle.lineSpacing)
                .environment(\.layoutDirection, row.rightToLeft ? .rightToLeft : .leftToRight)
                .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                .id("lead-\(currentFocus.lead)")
        } else {
            statusLine
        }
    }

    /// The row's words as one `Text`, each carrying its timing for the strip
    /// renderer. Built here rather than reusing `LyricRow.leadSwept` because
    /// the strip carries its own attribute type with its own constants.
    ///
    /// Mirrors the lead/backing split in `PreparedLyrics.row()`: a line with
    /// an explicit `background` keeps all its words on the lead; otherwise
    /// parenthesised tokens are backing vocals and stay out of the sweep.
    private func strippedSweptText(for row: LyricRow) -> Text? {
        guard lines.indices.contains(row.id) else { return nil }
        let sourceLine = lines[row.id]
        let words: [LyricWordDto]
        if let background = sourceLine.background, !background.text.isEmpty {
            words = sourceLine.words
        } else {
            words = sourceLine.words.filter { word in
                let trimmed = word.text.trimmingCharacters(in: .whitespaces)
                return !trimmed.hasPrefix("(") && !trimmed.hasSuffix(")")
            }
        }
        guard !words.isEmpty else { return nil }
        var text = Text(verbatim: "")
        for (index, word) in words.enumerated() {
            let cleaned = word.text
                .replacingOccurrences(of: "(", with: "")
                .replacingOccurrences(of: ")", with: "")
            let piece = Text(verbatim: cleaned)
                .customAttribute(LyricStripWordTiming(startMs: word.startMs, endMs: word.endMs))
            text = index == 0 ? piece : Text("\(text) \(piece)")
        }
        return text
    }

    @ViewBuilder
    private func wordSweptLine(row: LyricRow, swept: Text) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !clock.playing)) { timeline in
            swept
                .textRenderer(LyricStripSweepRenderer(
                    ms: clock.lyricMs(at: timeline.date, offsetMs: offsetMs),
                    glow: true,
                    reduceMotion: reduceMotion
                ))
                .scaledFont(size: LyricStripStyle.fontSize, weight: .semibold, design: .rounded)
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .lineSpacing(LyricStripStyle.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.layoutDirection, row.rightToLeft ? .rightToLeft : .leftToRight)
                .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func plainLine(row: LyricRow) -> some View {
        Text(verbatim: row.leadText)
            .scaledFont(size: LyricStripStyle.fontSize, weight: .semibold, design: .rounded)
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .lineSpacing(LyricStripStyle.lineSpacing)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.layoutDirection, row.rightToLeft ? .rightToLeft : .leftToRight)
            .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// An instrumental break, counted out by three dots that light in turn.
    /// Under Reduce Motion the dots hold at a steady mid-opacity rather than
    /// cycling — the break is announced by the accessibility label either way.
    @ViewBuilder
    private func gapDots(for row: LyricRow) -> some View {
        if reduceMotion {
            HStack(spacing: LyricStripStyle.dotSpacing) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(.white.opacity(0.55))
                        .frame(width: LyricStripStyle.dotSize, height: LyricStripStyle.dotSize)
                        .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: LyricStripStyle.fontSize + 4, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Instrumental break")
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !clock.playing)) { timeline in
                let now = clock.lyricMs(at: timeline.date, offsetMs: offsetMs)
                let span = max(1, row.untilMs - row.timeMs)
                let through = min(1, max(0, Double(now - row.timeMs) / Double(span)))
                HStack(spacing: LyricStripStyle.dotSpacing) {
                    ForEach(0..<3, id: \.self) { index in
                        let lit = min(1, max(0, through * 3 - Double(index)))
                        Circle()
                            .fill(.white.opacity(0.25 + 0.75 * lit))
                            .frame(width: LyricStripStyle.dotSize, height: LyricStripStyle.dotSize)
                            .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: LyricStripStyle.fontSize + 4, alignment: .leading)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Instrumental break")
        }
    }

    private var statusLine: some View {
        Group {
            if loading {
                Text("Looking for lyrics…")
                    .foregroundStyle(.white.opacity(0.5))
            } else if unavailable {
                Text("No lyrics for this track")
                    .foregroundStyle(.white.opacity(0.5))
            } else {
                Text(hasTrack ? "Lyrics off" : "")
                    .foregroundStyle(.white.opacity(0.4))
            }
        }
        .scaledFont(size: LyricStripStyle.statusFontSize, weight: .medium, design: .rounded)
        .lineLimit(1)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
    }
}
