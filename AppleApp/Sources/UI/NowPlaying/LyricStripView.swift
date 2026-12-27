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
    static let backingFontSize: CGFloat = 13
    static let statusFontSize: CGFloat = 13
    static let dotSize: CGFloat = 6
    static let dotSpacing: CGFloat = 5
    static let lineSpacing: CGFloat = 2
}

struct LyricStripView: View {
    let lines: [LyricLineDto]
    let clock: LyricsClock
    let offsetMs: Int32
    let loading: Bool
    let unavailable: Bool
    let hasTrack: Bool
    var onTap: (() -> Void)? = nil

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
        let doc = lines.isEmpty ? nil : document
        let currentFocus = doc.map { effectiveFocus(for: $0) }
        let activeRow: LyricRow? = {
            guard let doc, doc.synced, let currentFocus else { return nil }
            if let activeIndex = currentFocus.active.first, doc.rows.indices.contains(activeIndex) {
                return doc.rows[activeIndex]
            }
            if doc.rows.indices.contains(currentFocus.lead) {
                return doc.rows[currentFocus.lead]
            }
            return nil
        }()
        let activeLineText: String? = {
            guard let doc, let currentFocus else { return nil }
            if !doc.synced { return nil }
            if let activeIndex = currentFocus.active.first, doc.rows.indices.contains(activeIndex) {
                return doc.rows[activeIndex].leadText
            }
            if let gapIndex = currentFocus.gap, doc.rows.indices.contains(gapIndex) {
                return "Instrumental break"
            }
            if doc.rows.indices.contains(currentFocus.lead) {
                return doc.rows[currentFocus.lead].leadText
            }
            return nil
        }()
        let isRTL = activeRow?.rightToLeft ?? false
        let strip = ZStack(alignment: .leading) {
            Text("Ag\nAg")
                .scaledFont(size: LyricStripStyle.fontSize, weight: .semibold, design: .rounded)
                .lineSpacing(LyricStripStyle.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .accessibilityHidden(true)
            if let doc {
                stripContent(for: doc)
                    .background {
                        LyricsFocusTicker(document: doc, clock: clock, offsetMs: offsetMs) { next in
                            if next != focus { focus = next }
                        }
                    }
            } else {
                statusLine
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : LyricStripStyle.settle, value: focus)

        if let onTap {
            Button(action: onTap) {
                strip
                    .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                    .padding(.horizontal, 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(activeLineText == nil && lines.isEmpty)
            .accessibilityLabel(
                activeLineText.map { "Now singing: \($0)" }
                    ?? (loading ? "Looking for lyrics" : "No lyrics")
            )
            .accessibilityHint("Opens the lyrics")
        } else {
            strip
        }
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
            // Word-synced lines sweep on the playback clock; the others are
            // crisp and only hand over.
            sungLine(row: row, sweeps: row.timed && row.leadSwept != nil, alpha: 0.92)
                .transition(lineTransition)
                .id("line-\(activeIndex)")
        } else if document.rows.indices.contains(currentFocus.lead) {
            // Between lines or before the first: show the upcoming line dimmed.
            let row = document.rows[currentFocus.lead]
            sungLine(row: row, sweeps: false, alpha: 0.38)
                .transition(.opacity.animation(.easeInOut(duration: 0.25)))
                .id("lead-\(currentFocus.lead)")
        } else {
            statusLine
        }
    }

    /// A row as the strip shows it: the words, and under them the second voice
    /// that answers. Where the two do not fit on a line each, they run on as one.
    @ViewBuilder
    private func sungLine(row: LyricRow, sweeps: Bool, alpha: Double) -> some View {
        Group {
            if let backing = row.backingText {
                ViewThatFits(in: .horizontal) {
                    VStack(alignment: .leading, spacing: LyricStripStyle.lineSpacing) {
                        words(row.leadText, swept: sweeps ? row.leadSwept : nil, alpha: alpha)
                            .scaledFont(size: LyricStripStyle.fontSize, weight: .semibold, design: .rounded)
                        words(backing, swept: sweeps ? row.backingSwept : nil, alpha: alpha,
                              unsung: LyricStripStyle.unsungAlpha / LyricStyle.backingAlpha)
                            .scaledFont(size: LyricStripStyle.backingFontSize, weight: .semibold, design: .rounded)
                            .opacity(LyricStyle.backingAlpha)
                    }
                    .fixedSize()
                    words(row.leadText + " " + backing, swept: sweeps ? wholeSwept(row, backing: backing) : nil, alpha: alpha)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                words(row.leadText, swept: sweeps ? row.leadSwept : nil, alpha: alpha)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .scaledFont(size: LyricStripStyle.fontSize, weight: .semibold, design: .rounded)
        .lineLimit(2)
        .multilineTextAlignment(.leading)
        .lineSpacing(LyricStripStyle.lineSpacing)
        .environment(\.layoutDirection, row.rightToLeft ? .rightToLeft : .leftToRight)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Both voices as one text. One without word times is lit with the line.
    private func wholeSwept(_ row: LyricRow, backing: String) -> Text? {
        guard let lead = row.leadSwept else { return nil }
        let answer = row.backingSwept ?? Text(verbatim: backing)
            .customAttribute(LyricWordTiming(startMs: row.timeMs, endMs: row.timeMs))
        return Text("\(lead) \(answer)")
    }

    @ViewBuilder
    private func words(_ plain: String, swept: Text?, alpha: Double, unsung: Double = LyricStripStyle.unsungAlpha) -> some View {
        if let swept {
            // Under Reduce Motion the rise and the bloom are gone; the sweep stays,
            // for it is what says which word is being sung.
            SweptLine(text: swept, clock: clock, offsetMs: offsetMs, look: LyricSweepLook(
                unsungAlpha: unsung, rise: reduceMotion ? 0 : LyricStripStyle.wordRise,
                glowAlpha: reduceMotion ? 0 : LyricStripStyle.glowAlpha, glowRadius: LyricStripStyle.glowRadius,
                feather: LyricStripStyle.wipeFeather, heldNoteMs: LyricStripStyle.heldNoteMs, shadow: 0.45
            ))
            .foregroundStyle(.white)
        } else {
            Text(verbatim: plain)
                .foregroundStyle(.white.opacity(alpha))
                .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
        }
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
            SweptDots(fromMs: row.timeMs, untilMs: row.untilMs, size: LyricStripStyle.dotSize,
                      spacing: LyricStripStyle.dotSpacing, shadow: 0.4, clock: clock, offsetMs: offsetMs)
                .frame(maxWidth: .infinity, minHeight: LyricStripStyle.fontSize + 4, alignment: .leading)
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
