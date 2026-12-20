import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// One timed line as it appears in the exported video: the text, its optional
/// translation, and the window of time it is on screen.
struct TimedShareLine: Sendable {
    var text: String
    var subText: String? = nil
    /// When the line starts being the focused line, in seconds from the start
    /// of the export.
    var startSeconds: Double
    /// When the line stops being the focused line. The last line's end is the
    /// end of the video.
    var endSeconds: Double
    /// A skipped passage between two picked lines, drawn as the editorial
    /// omission mark rather than as a lyric.
    var isGap: Bool = false
}

/// The picture a single frame of a timed lyric video becomes: the sleeve's
/// colours, the quoted lines with the one being sung now bright and sharp,
/// and the song they came from.
///
/// This is the video counterpart of [LyricShareCard]. Where the static card
/// draws every picked line at full strength, the video card draws the line
/// being sung at the playhead bright and its neighbours receded — the same
/// treatment as the Android panel and the in-app lyric strip — so the exported
/// video reads as a performance rather than a screenshot.
///
/// A view rather than a drawn image so `ImageRenderer` can produce each frame
/// at the export's own scale. The exporter calls this once per frame on the
/// main actor with the frame's timestamp; the view is otherwise stateless.
struct LyricShareVideoCard: View {
    /// All lines in the export, timed.
    let lines: [TimedShareLine]
    /// The index of the line being sung at this frame's timestamp, or nil when
    /// the playhead is between lines (a gap, or before the first line).
    let activeLineIndex: Int?
    /// The frame's timestamp in seconds, used for the fade envelope.
    let timeSeconds: Double
    let title: String
    let artist: String
    let tint: ArtworkPalette.PageTint
    let artwork: Data?
    let artworkUrl: String?
    /// The output pixel size. The card lays itself out to fill this exactly.
    let size: CGSize

    /// How long a line takes to fade in when it becomes active, in seconds.
    private static let fadeInDuration: Double = 0.35
    /// How long a line takes to fade out when it stops being active.
    private static let fadeOutDuration: Double = 0.25
    /// The opacity a non-active line is drawn at.
    private static let inactiveOpacity: Double = 0.38

    /// The opacity the active line is drawn at, following a short fade in from
    /// when it became active. A line that just started is still arriving; one
    /// that has been up for a moment is at full strength.
    private func activeOpacity(for index: Int) -> Double {
        guard index == activeLineIndex else { return Self.inactiveOpacity }
        let line = lines[index]
        let elapsed = timeSeconds - line.startSeconds
        guard elapsed < Self.fadeInDuration else { return 1 }
        return max(Self.inactiveOpacity, elapsed / Self.fadeInDuration)
    }

    /// The slight upward drift a line gets as it becomes active, so a new line
    /// arriving reads as motion rather than a pop.
    private func activeOffset(for index: Int) -> CGFloat {
        guard index == activeLineIndex else { return 0 }
        let line = lines[index]
        let elapsed = timeSeconds - line.startSeconds
        guard elapsed < Self.fadeInDuration else { return 0 }
        let progress = elapsed / Self.fadeInDuration
        return (1 - progress) * 12
    }

    /// The lyric font size, scaled to the output size and the amount of text,
    /// matching the static card's approach.
    private var lyricFontSize: CGFloat {
        let quoteCharacterCount = lines.filter { !$0.isGap }.reduce(0) { $0 + $1.text.count }
        let base: CGFloat
        switch quoteCharacterCount {
        case ..<80: base = 36
        case ..<160: base = 32
        default: base = 28
        }
        // Scale relative to the 540pt-wide static card.
        return base * (size.width / 540)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: size.width > size.height ? 22 : 18) {
            // Header: artwork, title, artist — same as the static card.
            HStack(spacing: 12) {
                ArtworkView(url: artworkUrl, data: artwork, side: 56 * (size.width / 540))
                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(artist)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            // The lyric lines. The active line is bright and sharp; the others
            // recede. Each line carries its own layout direction so a
            // right-to-left lyric right-aligns even in an otherwise LTR card.
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    if line.isGap {
                        Text("(…)")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.4))
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(line.text)
                                .font(.system(size: lyricFontSize, weight: .semibold))
                                .foregroundStyle(.white)
                                .fixedSize(horizontal: false, vertical: true)
                            if let sub = line.subText {
                                Text(sub)
                                    .font(.system(size: lyricFontSize * 0.68, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.72))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .environment(
                            \.layoutDirection,
                            lyricTextIsRightToLeft(line.text) ? .rightToLeft : .leftToRight
                        )
                        .opacity(activeOpacity(for: index))
                        .offset(y: activeOffset(for: index))
                        .animation(.easeOut(duration: Self.fadeInDuration), value: activeLineIndex)
                    }
                }
            }

            Spacer(minLength: 0)

            // Footer: app name and artist, same as the static card.
            HStack {
                Text("BitChord")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer(minLength: 8)
                Text(artist)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            }
        }
        .padding(28 * (size.width / 540))
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background {
            ZStack {
                tint.wash
                LinearGradient(
                    colors: [tint.accent.opacity(0.38), tint.wash, .black.opacity(0.86)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
        // The card is rendered off-screen by ImageRenderer for export; it is
        // not itself an accessibility element. The export UI carries the
        // accessible experience.
        .accessibilityHidden(true)
    }
}

/// Builds the timed lines for a video export from the picked lyric selection.
///
/// A jump over unchosen lines becomes a gap entry, so the video says the verse
/// was cut rather than letting two distant halves read as if they ran on — the
/// same rule the static card follows. Lines without timings are assigned a
/// nominal duration so an untimed pick still produces a watchable video rather
/// than failing.
enum TimedShareLineBuilder {
    /// The nominal seconds an untimed line is shown for.
    static let nominalLineDuration: Double = 3.5
    /// The seconds a gap mark is shown for.
    static let gapDuration: Double = 1.2

    /// - Parameters:
    ///   - selectedIndices: The picked line indices, sorted ascending.
    ///   - lines: The full lyric line list the indices refer into.
    ///   - originalLines: The pre-translation lines, when a translation is
    ///     showing in the pane. The card quotes the original and carries the
    ///     translation as its sub-line.
    ///   - translatedLines: The translation, when one is active.
    ///   - startOffsetSeconds: Where in the track the export begins. Timings
    ///     are relative to this.
    /// - Returns: Timed lines ready for the exporter, or nil when the selection
    ///   is empty.
    static func build(
        selectedIndices: [Int],
        lines: [LyricLineDto],
        originalLines: [LyricLineDto]? = nil,
        translatedLines: [LyricLineDto]? = nil,
        startOffsetSeconds: Double = 0
    ) -> [TimedShareLine]? {
        guard !selectedIndices.isEmpty else { return nil }

        let source = originalLines ?? lines
        let subLines = translatedLines
        let subbed = subLines?.count == lines.count

        var out: [TimedShareLine] = []
        var previous = -1
        var cursor: Double = 0

        for index in selectedIndices.sorted() {
            guard source.indices.contains(index) else { continue }

            // A jump over unchosen lines becomes the omission mark.
            if previous >= 0, index > previous + 1 {
                out.append(TimedShareLine(
                    text: "",
                    startSeconds: cursor,
                    endSeconds: cursor + gapDuration,
                    isGap: true
                ))
                cursor += gapDuration
            }

            let line = source[index]
            let original = line.text
            let sub = subbed ? subLines?[index].text : nil
            let trimmedSub = sub.flatMap {
                let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty || trimmed == original ? nil : trimmed
            }

            // Timing: use the line's own timestamp when it has one, relative to
            // the export's start offset. Untimed lines get a nominal duration.
            let lineStart: Double
            let lineEnd: Double
            if line.timeMs > 0 || line.hasKnownEnd {
                lineStart = max(0, Double(line.timeMs) / 1000.0 - startOffsetSeconds)
                let rawEnd = line.endMs > line.timeMs
                    ? Double(line.endMs) / 1000.0 - startOffsetSeconds
                    : lineStart + nominalLineDuration
                lineEnd = max(lineStart + 0.5, rawEnd)
            } else {
                lineStart = cursor
                lineEnd = cursor + nominalLineDuration
            }

            // Keep the timeline monotonic: a line never starts before the
            // previous one ended.
            let adjustedStart = max(lineStart, cursor)
            let adjustedEnd = max(adjustedStart + 0.5, lineEnd)

            out.append(TimedShareLine(
                text: original,
                subText: trimmedSub,
                startSeconds: adjustedStart,
                endSeconds: adjustedEnd
            ))
            cursor = adjustedEnd
            previous = index
        }

        return out.isEmpty ? nil : out
    }
}
