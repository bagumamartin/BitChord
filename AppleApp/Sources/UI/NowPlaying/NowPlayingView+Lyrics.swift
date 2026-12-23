import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
import AVKit
import CoreImage
import CoreImage.CIFilterBuiltins
#if os(iOS)
import UIKit
import AVFAudio
#else
import AppKit
#endif

// The lyrics header, the current-line strip, and showing their controls.
extension NowPlayingView {
    /// Compact credits row that stays at the head of the lyrics surface while
    /// the playback deck can independently slide away for focused reading.
    var lyricsHeader: some View {
        HStack(spacing: 12) {
            Button {
                Haptics.play(.tap)
                pane = .main
            } label: {
                SleeveArt(
                    entry: controller.current,
                    canvasURL: controller.canvasURL,
                    squareCanvasURL: controller.canvasSquareURL,
                    fallbackURL: controller.canvasFallbackURL,
                    isPlaying: controller.isPlaying,
                    side: PlayerLayout.sleeveCollapsedSide
                )
                .modifier(NextArtworkWarmer(next: controller.upNextEntry, side: PlayerLayout.sleeveCollapsedSide))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to player")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(controller.current?.title ?? String(localized: "Nothing playing"))
                        .font(.headline.weight(.semibold))
                        .lineLimit(1)
                    if controller.current?.isExplicit == true {
                        ExplicitMark(color: .white.opacity(0.65), size: 13)
                    }
                }
                ArtistCreditText(
                    credit: controller.current?.artist ?? "",
                    artistId: controller.current?.artistId,
                    font: .subheadline,
                    color: .white.opacity(0.7)
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if auth.signedIn, controller.current?.videoId != nil {
                GlassCircleButton(
                    system: controller.isLiked ? "star.fill" : "star",
                    selected: controller.isLiked,
                    label: controller.isLiked ? String(localized: "Remove Like") : String(localized: "Like")
                ) { controller.toggleLike() }
            }
            // The mic opens Karaoke. Its icon shows what Karaoke is doing:
            // off, preparing (the model or this part of the song's shares are
            // still on their way), or on. Sing's own level tints it too, since
            // Sing remains the fallback inside the same sheet.
            GlassCircleButton(
                system: karaokeMicIcon,
                selected: controller.karaokeEnabled || controller.singLevel > 0.001,
                label: String(localized: "Karaoke")
            ) { showSing = true }
            .help(String(localized: "Karaoke and vocal reduction"))
            .sheet(isPresented: $showSing) {
                KaraokeSheet().environment(controller)
            }
            if controller.displayedLyrics.isEmpty {
                moreMenu
            } else {
                // Upstream 89912638/aa5ff748: with lyrics up the header's
                // three-dot becomes the share entry, since a card quotes *this*
                // lyric — and becomes the way out while lines are picked.
                GlassCircleButton(
                    system: sharePicking ? "xmark" : "square.and.arrow.up",
                    label: sharePicking ? String(localized: "Stop picking lyrics") : String(localized: "Share lyrics")
                ) {
                    Haptics.play(.tap)
                    sharePicking.toggle()
                }
                .help(sharePicking ? "Stop picking lyrics" : "Share lyrics")
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 14)
        .foregroundStyle(.white)
    }

    /// The lyrics header's mic icon: off, preparing, or on, with Sing's own
    /// level reflected when Karaoke is off.
    private var karaokeMicIcon: String {
        if controller.karaokeEnabled {
            return controller.karaokeStatus == .preparing ? "mic.fill" : "mic.slash.fill"
        }
        return controller.singLevel > 0.001 ? "mic.slash.fill" : "mic"
    }

    /// One line of the lyric being sung now — or why there is not one.
    ///
    /// A button, because tapping it opens the lyrics. That is the whole
    /// interaction: the strip is a preview of a pane rather than a display of its
    /// own, and a line of text that looks like the lyrics but cannot be reached
    /// by tapping it is the one part of the player a listener would try and fail.
    @ViewBuilder
    var currentLyricStrip: some View {
        // Settings › Lyrics on Player. Hidden, nothing holds its place, so the
        // controls close up under the credits.
        // It follows the playhead, so it reads on its own: read in the player's
        // body, every step would rebuild the player and its queue.
        if showsLyricLine { ReadsAlone { lyricStripButton } }
    }

    private var lyricStripButton: some View {
        Button {
            Haptics.play(.expand)
            pane = pane == .lyrics ? .main : .lyrics
        } label: {
            LyricStripView(
                lines: controller.displayedLyrics,
                clock: lyricsClock,
                offsetMs: lyricsOffsetMs,
                loading: controller.lyricsLoading,
                unavailable: controller.lyricsUnavailable,
                hasTrack: controller.current != nil
            )
            // Full width, hugging the leading edge like the title and artist
            // above it. .leading follows the layout direction, so a
            // right-to-left lyric right-aligns itself.
            .environment(
                \.layoutDirection,
                currentLyricIsRightToLeft ? .rightToLeft : .leftToRight
            )
            .padding(.horizontal, 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(currentLyric == nil)
        .accessibilityLabel(
            currentLyric.map { "Now singing: \($0)" }
                ?? (controller.lyricsLoading ? "Looking for lyrics" : "No lyrics")
        )
        .accessibilityHint("Opens the lyrics")
    }

    /// The line at the playhead, from the same set the lyrics pane shows and on
    /// the same adjusted clock — the offset applies to both, since they are
    /// showing the same thing in two sizes.
    private var currentLyric: String? {
        CurrentLyricLine.line(
            in: controller.displayedLyrics,
            at: controller.positionSecond,
            offsetMs: lyricsOffsetMs
        )
    }

    /// Use the first strong letter's direction for the compact preview. Checking
    /// script ranges rather than the device locale keeps mixed-language songs
    /// readable when the app itself is set to another language.
    private var currentLyricIsRightToLeft: Bool {
        guard let currentLyric else { return false }
        for scalar in currentLyric.unicodeScalars {
            let value = scalar.value
            guard CharacterSet.letters.contains(scalar) else { continue }
            return (0x0590...0x08FF).contains(value) ||
                (0xFB1D...0xFDFF).contains(value) ||
                (0xFE70...0xFEFF).contains(value) ||
                (0x1EE00...0x1EEFF).contains(value)
        }
        return false
    }

    func revealLyricsControls() {
        lyricsControlsOpen = true
        lyricsControlActivity += 1
    }

    func hideLyricsControls() {
        lyricsControlsOpen = false
    }
}

/// Evaluates its content in a body of its own, so what the content observes
/// redraws the content and not the view around it.
struct ReadsAlone<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}
