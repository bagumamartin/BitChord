import SwiftUI
import BitChordShared

/// The player while its page is scrolled: one glass capsule with the song and
/// the controls most wanted. The song goes back up.
struct PlayerCompactBar: View {
    /// With room for the whole transport, the progress and the two panes.
    let wide: Bool
    let toTop: () -> Void
    /// What is open beside the page, whose button is lit.
    let side: PlayerPane?
    let openLyrics: () -> Void
    let openQueue: () -> Void
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth

    private var height: CGFloat {
        #if os(macOS)
        44
        #else
        wide ? 58 : 60
        #endif
    }

    var body: some View {
        HStack(spacing: wide ? 16 : 10) {
            Button(action: toTop) { song }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to player")
                .frame(maxWidth: wide ? 240 : .infinity, alignment: .leading)

            if wide {
                HStack(spacing: 8) {
                    glyph(.bchPrevious, size: 28, label: String(localized: "Previous track"), off: !controller.canPlayPrevious) {
                        Haptics.play(.skipPrevious)
                        controller.previous()
                    }
                    playPause
                    glyph(.bchNext, size: 28, label: String(localized: "Next track"), off: !controller.canPlayNext) {
                        Haptics.play(.skipNext)
                        controller.next()
                    }
                }
                .leftToRightAlways()
                BarProgress().frame(maxWidth: .infinity)
                glyph(.bchLyrics, size: 20, label: String(localized: "Lyrics"), lit: side == .lyrics, action: openLyrics)
                glyph(.bchQueue, size: 20, label: String(localized: "Up Next"), lit: side == .queue, action: openQueue)
            } else {
                if auth.signedIn, controller.current?.videoId != nil {
                    Button {
                        Haptics.play(.tap)
                        controller.toggleLike()
                    } label: {
                        Image(systemName: controller.isLiked ? "star.fill" : "star")
                            .scaledFont(size: 18, weight: .medium)
                            .frame(width: 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(controller.isLiked ? "Remove from Liked" : "Like")
                }
                playPause
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, wide ? 8 : 9)
        .padding(.trailing, wide ? 16 : 12)
        .frame(height: height)
        .overlay(alignment: .bottom) {
            if !wide {
                BarProgress().padding(.leading, 62).padding(.trailing, 30).padding(.bottom, 5)
            }
        }
        .contentShape(Capsule())
        .chromeGlass(in: Capsule())
        .shadow(color: .black.opacity(0.22), radius: 16, y: 6)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    private var song: some View {
        let side = height - 16
        return HStack(spacing: 10) {
            ArtworkView(entry: controller.current, side: side)
                .clipShape(.rect(cornerRadius: side * 0.24, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(controller.current?.title ?? "")
                    .scaledFont(size: wide ? 13 : 15, weight: .semibold)
                Text(controller.current?.artist ?? "")
                    .scaledFont(size: wide ? 11.5 : 13)
                    .foregroundStyle(.white.opacity(0.65))
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var playPause: some View {
        glyph(
            controller.isPlaying ? .bchTransportPause : .bchTransportPlay, size: wide ? 32 : 36,
            label: controller.isPlaying ? String(localized: "Pause") : String(localized: "Play"),
            off: controller.current == nil
        ) {
            Haptics.play(controller.isPlaying ? .pause : .resume)
            controller.togglePlayPause()
        }
    }

    private func glyph(
        _ image: ImageResource, size: CGFloat, label: String, off: Bool = false, lit: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(lit ? Theme.accent : .white)
                .frame(width: max(size, 34), height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(off)
        .opacity(off ? 0.4 : 1)
        .accessibilityLabel(label)
        .accessibilityAddTraits(lit ? .isSelected : [])
        .help(label)
    }
}

/// On its own, so that a second passing redraws a line and not the bar.
private struct BarProgress: View {
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        let share = controller.duration > 0 ? min(max(controller.positionSecond / controller.duration, 0), 1) : 0
        Capsule()
            .fill(.white.opacity(0.22))
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    Capsule().fill(.white.opacity(0.9)).frame(width: geo.size.width * share)
                }
            }
            .frame(height: 2.5)
            .leftToRightAlways()
            .accessibilityHidden(true)
    }
}
