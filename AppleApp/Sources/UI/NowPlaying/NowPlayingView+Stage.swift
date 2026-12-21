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

// The stage: artwork or lyrics, the side panel, and the playback deck.
extension NowPlayingView {
    /// The local audio file URL for the current track, when the audio is a
    /// file on disk this process can read — a local library file or a finished
    /// download. Streamed, stream-cached, and remote-library (WebDAV/SMB)
    /// audio is never returned: the lyric video export reads only from a file
    /// the caller supplies, and a remote row's `source` is an `https` address,
    /// not a path on this device.
    var permittedLocalAudioURL: URL? {
        guard let current = controller.current else { return nil }

        // A local library file: the entry's own source is a filesystem path.
        if current.isLocal, current.source.hasPrefix("/"),
           FileManager.default.isReadableFile(atPath: current.source) {
            return URL(fileURLWithPath: current.source)
        }

        // A downloaded file: the resolved origin is local (not a stream cache)
        // and the loaded source is a readable filesystem path.
        if controller.resolvedOrigin[current.id] == .local,
           let path = controller.loadedSourcePath,
           path.hasPrefix("/"),
           FileManager.default.isReadableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }

        return nil
    }

    var desktopLyricsPane: some View {
            LyricsPane(
                lines: controller.displayedLyrics,
                originalLines: controller.lyrics,
                loading: controller.lyricsLoading,
                clock: lyricsClock,
                hasTrack: controller.current != nil,
                sourceLabel: controller.lyricsSourceLabel,
                alignmentInProgress: controller.lyricsAligning,
                alignedLocally: controller.lyricsAlignedLocally,
                alignmentState: controller.lyricsAlignmentState,
                onRetryAlignment: { controller.retryLyricsAlignment() },
                onChooseSource: { showLyricsSources = true },
                onSeek: { controller.seek(to: $0) },
                translator: controller.lyricsTranslator,
                trackId: controller.current?.id ?? "",
                offsetMs: lyricsOffsetMs,
                sourceVisible: true,
                onChangeSource: { showLyricsSources = true },
                onRevealControls: {},
                onFocusLyrics: {},
                trackTitle: controller.current?.title ?? "",
                trackArtist: controller.current?.artist ?? "",
                artworkData: controller.current?.artworkData,
                artworkUrl: controller.current?.thumbnailUrl,
                localAudioURL: permittedLocalAudioURL
            )
    }

    var lyricsClock: LyricsClock {
        LyricsClock(playing: controller.isPlaying) { [controller] in controller.livePosition(at: $0) }
    }

    /// Whether the stage and deck sit over the raw artwork mesh — and, in
    /// full bleed, the cover's own continued bottom edge — rather than the
    /// pre-darkened blurred backdrop. A bright, even pure-white, cover then
    /// leaves the white credits, badge and lyric strip with nothing to
    /// contrast against, so these layouts carry the strengthened readability
    /// scrim; the blurred backdrop brings its own dark wash and keeps the
    /// original lighter scrim.
    ///
    /// The height is forced just over the width: stage and deck only ever lay
    /// out in the portrait player, and their own heights are far shorter than
    /// the window's, which the landscape-shape test would misread.
    func needsReadabilityScrim(width: CGFloat) -> Bool {
        !usesBlurredArtworkBackdrop(width: width, height: width + 1)
    }

    /// The scrim across the foot of the stage: the stretch between the
    /// artwork and the deck, where the raw mesh would otherwise show through
    /// un-scrimmed between the hero's own foot scrim and the deck's head. It
    /// meets both at `ReadabilityScrim.handoff`, so hero foot, stage foot and
    /// deck head read as one continuous scrim. Draws nothing when the blurred
    /// backdrop is up or the artwork fills the stage.
    @ViewBuilder
    private func stageFootScrim(width: CGFloat, height: CGFloat, hero: Bool, artworkSide: CGFloat) -> some View {
        if needsReadabilityScrim(width: width) {
            // The artwork block's foot in stage coordinates: the hero is
            // top-aligned and side tall; the contained sleeve carries 12pt
            // above and 20pt below it.
            let artworkFoot = hero ? artworkSide : artworkSide + 32
            let gap = height - artworkFoot
            if gap > 0 {
                LinearGradient(
                    stops: hero
                        ? [
                            .init(color: .black.opacity(ReadabilityScrim.handoff), location: 0),
                            .init(color: .black.opacity(ReadabilityScrim.handoff), location: 1),
                        ]
                        : [
                            .init(color: .black.opacity(0), location: 0),
                            .init(color: .black.opacity(ReadabilityScrim.handoff * 0.55), location: 0.55),
                            .init(color: .black.opacity(ReadabilityScrim.handoff), location: 1),
                        ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: gap)
                .allowsHitTesting(false)
            }
        }
    }

    /// Everything above the deck: the artwork, or whichever panel is open.
    ///
    /// Takes all the height the deck has left, so the artwork is as large as the
    /// window allows on a tall phone and the panels get the full column on a
    /// short one — which is the trade upstream makes, in the opposite direction
    /// from a fixed strip.
    var stage: some View {
        GeometryReader { geo in
            let collapsed = pane != .main
            // The largest square that fits, with the gutters the player keeps.
            // Measured rather than assumed, so a short window shrinks the
            // artwork instead of pushing the deck off the bottom.
            let full = PlayerLayout.portraitArtworkSide(
                stageWidth: geo.size.width,
                stageHeight: geo.size.height,
                maximumSide: isIPad
                    ? min(
                        PlayerLayout.ipadPortraitArtworkMaxSide,
                        geo.size.width * PlayerLayout.ipadPortraitArtworkWidthFraction
                    )
                    : nil
            )
            // Full Bleed remains a phone preference; the iPad keeps its
            // contained sleeve even when the preference is enabled.
            let hero = !isIPad && !collapsed && PlayerLayout.usesFullBleedArtwork(
                width: geo.size.width, preferenceEnabled: fullBleedOn
            )
            // On iPad portrait, the panel takes the whole stage above the
            // pinned transport; it is part of the player page, not a nested sheet.
            VStack(spacing: 0) {
                if pane == .lyrics {
                    lyricsHeader
                } else if pane == .main {
                    if isIPad {
                        artworkStage(side: full, collapsed: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    } else {
                        artworkStage(
                            side: hero ? geo.size.width : full,
                            collapsed: false,
                            hero: hero
                        )
                    }
                }
                if collapsed {
                    panel(collapsesQueueDeck: collapsesQueuePlaybackDeck)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .bottomTrailing) {
                if pane == .lyrics {
                    lyricsToolsButton
                        .padding(.trailing, 20)
                        .padding(.bottom, 12)
                }
            }
            .animation(.snappy(duration: 0.28), value: pane)
            .overlay(alignment: .bottom) {
                stageFootScrim(
                    width: geo.size.width,
                    height: geo.size.height,
                    hero: hero,
                    artworkSide: hero ? geo.size.width : full
                )
            }
            // Additive sleeve swipe, upstream's vertical drag: up past 60pt
            // opens Up Next, down while a panel is up returns to the player.
            // The pane buttons stay the primary control; this never replaces
            // them. A plain `gesture` so an open panel's own scroll wins the
            // touch first.
            .gesture(
                DragGesture(minimumDistance: 30)
                    .onEnded { value in
                        let dy = value.translation.height
                        let dx = value.translation.width
                        // Clearly vertical before it counts.
                        guard abs(dy) > abs(dx) else { return }
                        if dy < -60 && pane == .main {
                            Haptics.play(.expand)
                            pane = .queue
                        } else if dy > 60 && pane != .main {
                            Haptics.play(.tap)
                            pane = .main
                        }
                    }
            )
            .accessibilityHint("Swipe up for Up Next, swipe down to return to the player.")
        }
    }

    /// The artwork sleeve.
    ///
    /// A button exactly when there is somewhere to go back to, which is the whole
    /// point of the collapse: upstream shrinks the artwork into a header when a
    /// panel is up, and the shrunk artwork is the way back to the player. In the
    /// main pane it is not a button, because a big artwork that does nothing when
    /// tapped is a control that lies about being one.
    ///
    /// The card is [SleeveArt] — still art with the canvas over it and the
    /// paused shrink inside a fixed slot — unless full-bleed is on and the
    /// window is one the setting acts on, in which case it is the [HeroArtwork]
    /// banner, edge to edge with its bottom dissolved into the mesh.
    @ViewBuilder
    func artworkStage(side: CGFloat, collapsed: Bool, hero: Bool = false) -> some View {
        if collapsed {
            Button {
                Haptics.play(.tap)
                pane = .main
            } label: {
                SleeveArt(
                    entry: controller.current,
                    canvasURL: controller.canvasURL,
                    fallbackURL: controller.canvasFallbackURL,
                    isPlaying: controller.isPlaying,
                    side: side
                )
                .id(controller.current?.id)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to player")
            .padding(.top, 8)
            .padding(.bottom, 4)
        } else if hero {
            HeroArtwork(
                entry: controller.current,
                canvasURL: controller.canvasURL,
                fallbackURL: controller.canvasFallbackURL,
                isPlaying: controller.isPlaying,
                canvasActive: !VideoPlayback.shared.showsVideo,
                readabilityScrim: needsReadabilityScrim(width: side)
            )
            .id(controller.current?.id)
            // Hero size is the actual viewport width, independent of the
            // remaining height above the controls.
            .frame(width: side, height: side)
            .overlay(alignment: .top) {
                if let caption = playbackOriginCaption {
                    Text(caption)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .shadow(color: .black.opacity(0.55), radius: 5, y: 1)
                        .padding(.top, 22)
                }
            }
            .overlay(alignment: .bottom) {
                BestPartPill()
                    .padding(.bottom, 16)
            }
            .accessibilityLabel(controller.current?.title ?? "Nothing playing")
        } else {
            VideoSurface(cornerRadius: 12, announcesLoading: true, presentation: .card) {
                SleeveArt(
                    entry: controller.current,
                    canvasURL: controller.canvasURL,
                    fallbackURL: controller.canvasFallbackURL,
                    isPlaying: controller.isPlaying,
                    canvasActive: !VideoPlayback.shared.showsVideo,
                    side: side
                )
            }
            .id(controller.current?.id)
            .padding(.top, 12)
            .padding(.bottom, 20)
            .overlay(alignment: .bottom) {
                BestPartPill()
                    .padding(.bottom, 28)
            }
            .accessibilityLabel(controller.current?.title ?? "Nothing playing")
        }
    }

    /// The selected content pane, filling the portrait stage or the requested
    /// portion of a compact landscape layout.
    @ViewBuilder
    func panel(collapsesQueueDeck: Bool = false) -> some View {
        switch pane {
        case .main:
            Color.clear
        case .lyrics:
            // The pane gets the clock, not a position: only the line being
            // sung reads it every frame (upstream drives the sweep from a frame
            // clock too), and the list redraws once per line. Handing it a
            // position from a frame-rate TimelineView redrew the whole list on
            // every display frame.
            LyricsPane(
                lines: controller.displayedLyrics,
                originalLines: controller.lyrics,
                loading: controller.lyricsLoading,
                clock: lyricsClock,
                hasTrack: controller.current != nil,
                sourceLabel: controller.lyricsSourceLabel,
                alignmentInProgress: controller.lyricsAligning,
                alignedLocally: controller.lyricsAlignedLocally,
                alignmentState: controller.lyricsAlignmentState,
                onRetryAlignment: { controller.retryLyricsAlignment() },
                onChooseSource: { showLyricsSources = true },
                onSeek: { controller.seek(to: $0) },
                translator: controller.lyricsTranslator,
                trackId: controller.current?.id ?? "",
                offsetMs: lyricsOffsetMs,
                sourceVisible: lyricsControlsOpen,
                sharePicking: sharePicking,
                onSharePicking: { sharePicking = $0 },
                onChangeSource: { showLyricsSources = true },
                onRevealControls: { revealLyricsControls() },
                onFocusLyrics: { hideLyricsControls() },
                trackTitle: controller.current?.title ?? "",
                trackArtist: controller.current?.artist ?? "",
                artworkData: controller.current?.artworkData,
                artworkUrl: controller.current?.thumbnailUrl,
                localAudioURL: permittedLocalAudioURL
            )
        case .queue:
            UpNextPane(
                onOpenLyrics: { pane = .lyrics },
                collapsesPlaybackDeckOnScroll: collapsesQueueDeck,
                onRevealPlaybackControls: {
                    guard !controller.queueSelection.active else { return }
                    queueControlsOpen = true
                },
                onHidePlaybackControls: { queueControlsOpen = false }
            )
        }
    }

    /// The pinned playback deck: credits, scrubber, transport, volume and actions.
    ///
    /// Measured at its natural height and fixed to the foot, so opening the
    /// lyrics does not shove the transport down. The pane toggles live here
    /// rather than floating over the artwork: they are *which pane* is showing,
    /// which is the same question the rest of this block answers.
    /// The volume row runs edge to edge with the action row's two glyphs on
    /// an upright iPad whose window fills the screen, while neither pane is
    /// open.
    private var volumeSpansActionGlyphs: Bool {
        #if os(iOS)
        guard isIPad, pane == .main,
              let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
        else { return false }
        let screen = scene.screen.bounds.size
        let window = scene.coordinateSpace.bounds.size
        return screen.width < screen.height && window == screen
        #else
        false
        #endif
    }

    var deck: some View {
        VStack(spacing: 14) {
            // Credits, status and strip live on the main player only. Upstream's
            // queue screen goes Lyrics link straight to the scrubber — the song
            // title and the sung line sitting over the queue is this codebase's
            // invention, and it is what buried the list.
            if pane == .main { creditsRow }
            // The sung line sits above the scrubber whenever the lyrics pane
            // itself is not showing it — iPad included: a player that knows
            // the words and only shows them behind a button reads as having
            // none.
            if pane != .lyrics { currentLyricStrip }
            // The playback-origin caption rides in the timestamp row, on the
            // main player only, still hidden by `hide_song_status`.
            positionControls(showsStatus: pane == .main)
                .padding(.horizontal, 32)
            playerTransport
            // The volume capsule between transport and toggles, flanked by
            // speaker icons in the hairline style of `ThinSlider`. Gone when
            // `hide_volume_bar` is on, the same as upstream.
            if !controller.hideVolumeBar {
                if volumeSpansActionGlyphs {
                    // Ends at the Lyrics glyph's left edge and Up Next's
                    // right, measured on the same width as the action row.
                    GeometryReader { geometry in
                        volumeRow(hugsGlyphs: true)
                            .padding(.horizontal, actionGlyphInkInset(width: geometry.size.width))
                    }
                    .frame(height: 16)
                } else {
                    deckVolumeRow
                        .padding(.horizontal, 32)
                }
            }
            playerActionRow
        }
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background {
            // A scrim rather than a blur: the backdrop is already a mesh, and a
            // material over it muddies the colours the artwork set up. Short
            // enough to read as the foot of the screen rather than a sheet.
            //
            // Over the raw mesh a bright cover leaves the white credits and
            // lyric strip nothing to contrast against, so those layouts get a
            // stronger multi-stop scrim whose head meets the stage foot scrim
            // at `ReadabilityScrim.handoff` — one continuous scrim from the
            // hero's dissolve to the transport. Layouts over the pre-darkened
            // blurred backdrop keep the original lighter scrim.
            GeometryReader { geo in
                LinearGradient(
                    stops: needsReadabilityScrim(width: geo.size.width)
                        ? DeckScrim.strong
                        : DeckScrim.mild,
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }
}

/// Stop sets for the deck's background scrim.
private enum DeckScrim {
    /// The original scrim, kept for layouts over the pre-darkened blurred
    /// backdrop.
    static let mild: [Gradient.Stop] = [
        .init(color: .clear, location: 0),
        .init(color: .black.opacity(0.30), location: 0.5),
        .init(color: .black.opacity(0.55), location: 1),
    ]

    /// The strengthened scrim for layouts over the raw mesh: heads at the
    /// handoff opacity the stage's foot scrim ends at, then deepens enough
    /// that the white credits, explicit badge and lyric strip stay crisp even
    /// over a pure-white cover.
    static let strong: [Gradient.Stop] = [
        .init(color: .black.opacity(ReadabilityScrim.handoff), location: 0),
        .init(color: .black.opacity(0.55), location: 0.12),
        .init(color: .black.opacity(0.60), location: 0.35),
        .init(color: .black.opacity(0.66), location: 0.7),
        .init(color: .black.opacity(0.72), location: 1),
    ]
}
