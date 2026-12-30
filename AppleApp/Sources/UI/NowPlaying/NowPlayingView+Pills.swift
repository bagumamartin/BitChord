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

// Credits, the action row, and the output/party and queue-mode pills.
extension NowPlayingView {
    /// Title and artist, with the like and the overflow menu beside them.
    var creditsRow: some View {
        // Upstream's portrait credits: title and artist at the same 20pt, the
        // title bold and white, the artist medium at 55% white, each crawling
        // when it overflows (the artist a beat behind a crawling title), and
        // the star and the menu beside them as two 34pt glyph discs.
        let current = controller.current
        let artistColor = Color.white.opacity(0.55)
        return HStack(alignment: .center, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Marquee(onOverflowChange: { titleCrawls = $0 }) {
                        Text(current?.title ?? String(localized: "Nothing playing"))
                            .font(.system(size: 20, weight: .bold))
                            .tracking(-0.2)
                            .foregroundStyle(.white)
                            // Legibility shadow: white text over a bright sleeve.
                            .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard let current, current.canOpenAlbum else { return }
                        appModel.openAlbum(of: current)
                    }
                    .accessibilityAddTraits(current?.canOpenAlbum == true ? .isButton : [])
                    // Explicit badge trails the title, matching Apple Music and
                    // Spotify. It stays outside the Marquee so a crawling title
                    // does not drag the badge with it.
                    if current?.isExplicit == true {
                        ExplicitMark(color: artistColor)
                            .layoutPriority(1)
                    }
                }
                ArtistCreditText(
                    credit: current?.artist ?? "",
                    artistId: current?.artistId,
                    font: .system(size: 20, weight: .medium),
                    color: artistColor,
                    marquee: (true, titleCrawls ? 0.6 : 0)
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .id(current?.id)
            .transition(.opacity)
            .animation(.easeInOut(duration: 0.3), value: current?.id)
            Spacer(minLength: 10)
            if auth.signedIn, current?.videoId != nil {
                GlassCircleButton(
                    system: controller.isLiked ? "star.fill" : "star",
                    selected: controller.isLiked,
                    label: controller.isLiked ? String(localized: "Remove from Liked") : String(localized: "Like")
                ) {
                    Haptics.play(.tap)
                    controller.toggleLike()
                }
                .help(controller.isLiked ? "Remove from Liked Music" : "Like")
                .padding(.trailing, 8)
            }
            moreMenu
        }
        .padding(.horizontal, 24)
    }

    /// Below-volume pill, pane-reactive on every layout that carries one:
    /// the queue-modes pill (shuffle · repeat · AutoPlay · AutoMix) in the
    /// queue pane, output/party everywhere else. One definition so the
    /// portrait deck, compact landscape and desktop columns cannot disagree
    /// about which pill a pane shows — the desktop column used to hardcode
    /// the output pill, which is why pane toggles never changed anything on
    /// iPad landscape or macOS.
    var actionRowPill: some View {
        Group {
            if pane == .queue {
                queueModesPill
            } else {
                outputPartyPill
            }
        }
        .transition(.opacity.combined(with: .scale(scale: 0.94)))
    }

    /// Which of the three panes is showing.
    ///
    /// The artwork toggle is here rather than implied by the artwork's size: a
    /// control that only exists while a panel is closed cannot be used to open
    /// the first one, and one that only exists while a panel is open cannot be
    /// used to leave it.
    /// Lyrics and Up Next stay at the two ends. The middle pill follows the
    /// pane through `actionRowPill`, the same definition every layout uses.
    var playerActionRow: some View {
        VStack(spacing: 10) {
            GeometryReader { geometry in
                let edgeInset = actionRowEdgeInset(width: geometry.size.width)
                HStack {
                    actionGlyph(.bchLyrics, selected: pane == .lyrics, label: String(localized: "Lyrics")) {
                        Haptics.play(.expand)
                        pane = pane == .lyrics ? .main : .lyrics
                    }
                    Spacer(minLength: 0)
                    // The queue pane swaps the output/party pill for the
                    // queue-modes pill (shuffle · repeat · AutoPlay · AutoMix).
                    // This is the pill's only home, and it is per platform and
                    // pane alike: iPad used to be excluded here, which is why its
                    // queue pane showed output controls instead of these.
                    actionRowPill
                    Spacer(minLength: 0)
                    queueActionGlyph
                }
                .padding(.horizontal, edgeInset)
            }
            .frame(height: 44)

            if !outputCaption.isEmpty {
                Text(outputCaption)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                    .accessibilityLabel(outputCaption)
            }

            if let error = controller.lastError, !error.isEmpty {
                HStack(spacing: 10) {
                    Text(userFacingPlaybackError(error))
                        .font(.caption)
                        .lineLimit(2)
                        .foregroundStyle(.white.opacity(0.76))
                    if !controller.isBuffering {
                        Button("Retry") { controller.togglePlayPause() }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                            .tint(.white.opacity(0.22))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 2)
                .accessibilityElement(children: .contain)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func userFacingPlaybackError(_ error: String) -> String {
        if error.localizedCaseInsensitiveContains("offline playback is on") { return error }
        if error.localizedCaseInsensitiveContains("waiting for the network")
            || error.localizedCaseInsensitiveContains("notconnected")
            || error.localizedCaseInsensitiveContains("network") { return String(localized: "Waiting for a connection.") }
        return String(localized: "Playback couldn't continue.")
    }

    /// Where the action row's two 44pt glyph buttons start in from either edge.
    func actionRowEdgeInset(width: CGFloat) -> CGFloat {
        max(0, (width - (44 * 2 + 158)) / 4)
    }

    /// Where the Lyrics and Up Next glyphs' ink starts in from either edge:
    /// the button inset, the 26pt image's place in its 44pt button, and the
    /// 2 of 24 units each drawing leaves clear at its outer side.
    func actionGlyphInkInset(width: CGFloat) -> CGFloat {
        actionRowEdgeInset(width: width) + (44 - 26) / 2 + 26 * 2 / 24
    }

    func actionGlyph(
        _ image: ImageResource,
        selected: Bool,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(image)
                .resizable()
                .scaledToFit()
                .frame(width: 26, height: 26)
                .foregroundStyle(selected ? Theme.accent : .white.opacity(0.75))
                .frame(width: 44, height: 44)
                .background(selected ? .white.opacity(0.20) : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    /// The Up Next glyph with a mark for every queue mode that is on. They go
    /// while the queue is open: the modes pill beside the glyph says the same.
    var queueActionGlyph: some View {
        let queueOpen = pane == .queue
        return actionGlyph(.bchQueue, selected: queueOpen, label: String(localized: "Up Next")) {
            Haptics.play(.expand)
            pane = queueOpen ? .main : .queue
        }
        .modifier(QueueStateMarks(outset: 0, shown: !queueOpen))
    }

    private var outputPartyPill: some View {
        HStack(spacing: 0) {
            Button {
                Haptics.play(.tap)
                showOutputDevice = true
            } label: {
                Image(systemName: AudioRouteState.shared.routeSymbol)
                    .scaledFont(size: 23, weight: .regular)
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: outputPartyButtonWidth, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Audio output")
            .contextMenu {
                if AudioRouteState.shared.earbuds != nil {
                    @Bindable var route = AudioRouteState.shared
                    Picker("Earbud icon", selection: $route.earbudSide) {
                        Text("Automatic").tag(EarbudIcon.Side.automatic)
                        Text("Left only").tag(EarbudIcon.Side.left)
                        Text("Right only").tag(EarbudIcon.Side.right)
                        Text("Both").tag(EarbudIcon.Side.both)
                    }
                    .pickerStyle(.inline)
                }
            }

            pillDivider

#if os(iOS)
            if pane == .main {
                Button {
                    let enabled = !controller.mixWithOtherAudio
                    Haptics.play(enabled ? .toggleOn : .toggleOff)
                    controller.toggleMixWithOtherAudioSayingSo()
                } label: {
                    Image(systemName: "waveform")
                        .scaledFont(size: 23, weight: .regular)
                        .foregroundStyle(controller.mixWithOtherAudio ? Theme.accent : .white.opacity(0.75))
                        .frame(width: outputPartyButtonWidth, height: 44)
                        .background(controller.mixWithOtherAudio ? .white.opacity(0.14) : .clear)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("player.audioMixing")
                .accessibilityLabel("Mix with Other Apps")
                .accessibilityValue(controller.mixWithOtherAudio ? "On" : "Off")
                .accessibilityHint(controller.mixWithOtherAudio
                    ? "Turn off to give BitChord audio priority. Other apps may pause."
                    : "Turn on to keep other apps audible.")
                .accessibilityAddTraits(controller.mixWithOtherAudio ? .isSelected : [])
                .help(controller.mixWithOtherAudio ? "Mixing on" : "BitChord audio priority")

                pillDivider
            }
#endif

            if pane == .main {
                let loading = videoRequested && VideoPlayback.shared.isLoading
                Button {
                    let enabled = !videoRequested
                    Haptics.play(enabled ? .toggleOn : .toggleOff)
                    if !enabled && !showMusicVideos {
                        VideoPlayback.shared.requestAutoVideo(for: nil)
                    } else {
                        showMusicVideos = enabled
                        if enabled, controller.current?.videoId == nil {
                            toast.show(String(localized: "No music video for this song"), kind: .info)
                        }
                    }
                } label: {
                    ZStack {
                        Image(systemName: videoRequested ? "play.rectangle.fill" : "play.rectangle")
                            .scaledFont(size: 22, weight: .regular)
                            .foregroundStyle(videoRequested ? Theme.accent : .white.opacity(0.75))
                        if loading {
                            VideoLoadingRing()
                        }
                    }
                    .frame(width: outputPartyButtonWidth, height: 44)
                    .background(videoRequested ? .white.opacity(0.14) : .clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("player.musicVideos")
                .accessibilityLabel(String(localized: "Music Videos"))
                .accessibilityValue(
                    loading
                        ? String(localized: "Loading")
                        : (videoRequested ? String(localized: "On") : String(localized: "Off"))
                )
                .accessibilityAddTraits(videoRequested ? .isSelected : [])
                .help(
                    videoRequested
                        ? String(localized: "Music videos on")
                        : String(localized: "Music videos off")
                )

                pillDivider
            }

            if pane == .lyrics {
                lyricsPillButton("stopwatch", label: String(localized: "Lyrics Timing")) { showLyricsOffset = true }
                pillDivider
                lyricsPillButton("text.badge.checkmark", label: String(localized: "Lyrics Source")) { showLyricsSources = true }
                pillDivider
            }

            Button {
                Haptics.play(.tap)
                // Presented from the player itself: the root-hosted sheet
                // cannot rise over Now Playing on iPhone, so the root's flag
                // only surfaced after minimizing the player.
                showListenTogether = true
            } label: {
                Image(systemName: "person.fill")
                    .scaledFont(size: 22, weight: .regular)
                    .foregroundStyle(party.inParty ? Theme.accent : .white.opacity(0.75))
                    .frame(width: outputPartyButtonWidth, height: 44)
                    .background(party.inParty ? .white.opacity(0.14) : .clear)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(party.inParty ? "People listening" : "Listen Together")
        }
        .background(.white.opacity(0.12))
        .clipShape(Capsule())
        .accessibilityElement(children: .contain)
    }

    private func lyricsPillButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.play(.tap)
            action()
        } label: {
            Image(systemName: symbol)
                .scaledFont(size: 21, weight: .regular)
                .foregroundStyle(.white.opacity(0.75))
                .frame(width: outputPartyButtonWidth, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(controller.current == nil)
        .accessibilityLabel(label)
        .help(label)
    }

    private var outputPartyButtonWidth: CGFloat {
#if os(iOS)
        52
#else
        pane == .lyrics ? 52 : 64
#endif
    }

    /// The phone queue keeps its established shuffle/repeat/AutoPlay pill.
    /// iPad and desktop show these modes with the queue itself instead.
    var queueModesPill: some View {
        HStack(spacing: 0) {
            Button {
                Haptics.play(controller.shuffleEnabled ? .toggleOff : .toggleOn)
                controller.toggleShuffleSayingSo()
            } label: {
                Image(systemName: "shuffle")
                    .scaledFont(size: 20, weight: .regular)
                    .foregroundStyle(controller.shuffleEnabled ? Theme.accent : .white.opacity(0.75))
                    .frame(width: 52, height: 44)
                    .background(controller.shuffleEnabled ? .white.opacity(0.14) : .clear)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.shuffleEnabled ? "Shuffle on" : "Shuffle off")

            pillDivider

            Button {
                Haptics.play(.select)
                // Inside a spring animation so the repeat glyph's replace
                // transition plays smoothly as the mode cycles off → all → one.
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) { controller.cycleRepeatSayingSo() }
            } label: {
                Image(systemName: controller.repeatMode == .one ? "repeat.1" : "repeat")
                    .scaledFont(size: 20, weight: .regular)
                    .foregroundStyle(controller.repeatMode == .off ? .white.opacity(0.75) : Theme.accent)
                    .frame(width: 52, height: 44)
                    .background(controller.repeatMode == .off ? .clear : .white.opacity(0.14))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(repeatLabel)

            pillDivider

            Button {
                Haptics.play(controller.autoplayEnabled ? .toggleOff : .toggleOn)
                controller.toggleAutoplaySayingSo()
            } label: {
                Image(systemName: "infinity")
                    .scaledFont(size: 20, weight: .regular)
                    .foregroundStyle(controller.autoplayEnabled ? Theme.accent : .white.opacity(0.75))
                    .frame(width: 52, height: 44)
                    .background(controller.autoplayEnabled ? .white.opacity(0.14) : .clear)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.autoplayEnabled ? "AutoPlay on" : "AutoPlay off")

            pillDivider

            // AutoMix is the fourth and last slot, at the right end of the pill.
            Button {
                Haptics.play(controller.automixEnabled ? .toggleOff : .toggleOn)
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) { controller.toggleAutomixSayingSo() }
            } label: {
                AutomixGlyph(size: 20)
                    .foregroundStyle(controller.automixEnabled ? Theme.accent : .white.opacity(0.75))
                    .frame(width: 52, height: 44)
                    .background(controller.automixEnabled ? .white.opacity(0.14) : .clear)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.automixEnabled ? "AutoMix on" : "AutoMix off")
            .help(controller.automixEnabled
                ? "AutoMix blends the end of one track into the next"
                : "AutoMix off, tracks change at the end")
        }
        .background(.white.opacity(0.12))
        .clipShape(Capsule())
        .accessibilityElement(children: .contain)
    }

    private var pillDivider: some View {
        Rectangle().fill(.white.opacity(0.20)).frame(width: 1, height: 44)
    }

    /// A small progress ring around the video glyph while a music video is
    /// being found, so the switch never looks dead. Static under Reduce Motion.
    private struct VideoLoadingRing: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var angle = 0.0

        var body: some View {
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(Theme.accent, lineWidth: 1.5)
                .frame(width: 30, height: 30)
                .rotationEffect(.degrees(angle))
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                        angle = 360
                    }
                }
        }
    }

    var outputCaption: String {
        // The live route as AudioRouteState last refreshed it — refresh runs on
        // every route-change notification (PlaybackController's route
        // observers), so the caption names the output actually playing. The
        // built-in speaker reads "iPhone Speaker" / "iPad Speaker" / "Mac
        // Speaker" through displayName rather than the generic port name.
        let routeName = AudioRouteState.shared.displayName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = routeName.lowercased()
        if controller.outputDevice.started, !routeName.isEmpty,
           !lowered.contains("default output") {
            return routeName
        }
        if party.inParty { return party.state.you?.name ?? String(localized: "Playing together") }
        return String(localized: "Default Device")
    }
}
