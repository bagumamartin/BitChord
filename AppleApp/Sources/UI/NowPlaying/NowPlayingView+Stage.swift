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
                lines: controller.lyrics,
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
        LyricsClock(playing: controller.isPlaying, rate: controller.playbackRate) { [controller] in controller.livePosition(at: $0) }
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

    /// The scrim over the raw mesh from the cover's foot to the foot of the
    /// screen, under the blurred backdrop. It belongs to the backdrop and to the
    /// window rather than to the stage and the deck: their shared edge moves as
    /// the credits come and go with the panes, and a scrim cut there showed
    /// that edge sliding across the picture.
    func readabilityFoot(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: width)
            LinearGradient(
                stops: usesHero(width: width) ? ReadabilityScrim.underHero : ReadabilityScrim.underSleeve,
                startPoint: .top, endPoint: .bottom
            )
        }
        .allowsHitTesting(false)
    }

    /// Full Bleed remains a phone preference; the iPad keeps its contained
    /// sleeve even when the preference is enabled.
    private func usesHero(width: CGFloat) -> Bool {
        !isIPad && PlayerLayout.usesFullBleedArtwork(width: width, preferenceEnabled: fullBleedOn)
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
            let hero = !collapsed && usesHero(width: geo.size.width)
            // On iPad portrait, the panel takes the whole stage above the
            // pinned transport; it is part of the player page, not a nested sheet.
            VStack(spacing: 0) {
                if pane == .lyrics {
                    lyricsHeader
                        .playerChrome()
                        .padding(.top, paneInset)
                } else if pane == .main {
                    if isIPad {
                        artworkStage(side: full, collapsed: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                            .transition(docking(side: full, stage: geo.size))
                    } else {
                        artworkStage(
                            side: hero ? geo.size.width : full,
                            collapsed: false,
                            hero: hero
                        )
                        .transition(docking(side: hero ? geo.size.width : full, stage: geo.size, hero: hero))
                    }
                }
                if collapsed {
                    panel(collapsesQueueDeck: collapsesQueuePlaybackDeck)
                        .padding(.top, pane == .queue ? paneInset : 0)
                        // Puts the words under the header's own leading edge.
                        .padding(.horizontal, pane == .lyrics && !isIPad ? 12 : 0)
                        .playerChrome()
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(.snappy(duration: 0.28), value: pane)
            .modifier(StageSwipe(pane: $pane))
        }
    }

    /// Clears the grabber above a pane on an upright phone.
    private var paneInset: CGFloat { isIPad ? 0 : 14 }

    /// How the large cover leaves for, and returns from, the thumbnail at the
    /// head of the lyrics and of the queue. Both sit in the same corner.
    private func docking(side: CGFloat, stage: CGSize, hero: Bool = false) -> AnyTransition {
        guard !motionReduced, !videoShowing else { return .opacity }
        let target = CGRect(
            x: 24, y: 8 + paneInset,
            width: PlayerLayout.sleeveCollapsedSide, height: PlayerLayout.sleeveCollapsedSide
        )
        let cover: CGRect, origin: CGPoint
        if isIPad {
            // Centred in a view that fills the stage, 12 above and 20 below.
            cover = CGRect(x: (stage.width - side) / 2, y: (stage.height - side - 32) / 2 + 12, width: side, height: side)
            origin = .zero
        } else {
            cover = CGRect(x: 0, y: hero ? 0 : 12, width: side, height: side)
            origin = CGPoint(x: (stage.width - side) / 2, y: 0)
        }
        func state(_ progress: CGFloat) -> ArtworkDocking {
            ArtworkDocking(progress: progress, entry: controller.current, cover: cover, viewOrigin: origin, target: target)
        }
        return .modifier(active: state(1), identity: state(0))
    }

    /// The artwork sleeve, or the music-video card when a picture is wanted.
    ///
    /// A button exactly when there is somewhere to go back to, which is the whole
    /// point of the collapse: upstream shrinks the artwork into a header when a
    /// panel is up, and the shrunk artwork is the way back to the player. In the
    /// main pane it is not a button, because a big artwork that does nothing when
    /// tapped is a control that lies about being one.
    ///
    /// At rest the card is [SleeveArt] — still art with the canvas over it and the
    /// paused shrink inside a fixed slot — unless full-bleed is on and the
    /// window is one the setting acts on, in which case it is the [HeroArtwork]
    /// banner, edge to edge with its bottom dissolved into the mesh. From the
    /// moment a picture is wanted ([VideoPlayback.presents]) the cover gives way
    /// to a [VideoCard] in the picture's own shape; the collapsed header always
    /// keeps the still sleeve, so opening a pane puts the picture away.
    @ViewBuilder
    func artworkStage(side: CGFloat, collapsed: Bool, hero: Bool = false, controlsEnabled: Bool = true) -> some View {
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
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to player")
            .padding(.top, 8)
            .padding(.bottom, 4)
        } else {
            // The cover and the picture are one thing with one shape. The cover
            // is always there; the picture lies over it, and as it comes up the
            // two take its shape together, and give it back when it goes.
            let video = VideoPlayback.shared
            let presents = video.presents
            let up = presents && pictureUp
            GeometryReader { geo in
                let full = Self.pictureSize(
                    aspect: CGFloat(video.aspectRatio / video.shownShare), side: side, width: geo.size.width - 24
                )
                let size = up ? full : CGSize(width: side, height: side)
                ZStack {
                    stageCover(side: side, size: size, hero: hero, up: up)
                        .opacity(pictureMixing ? 0 : 1)
                        .accessibilityHidden(up)
                    if presents || cardMounted {
                        VideoCard(size: size, fullHeight: full.height, pictureUp: $pictureUp, controlsEnabled: controlsEnabled)
                            .opacity(pictureMixing ? 0 : 1)
                            .allowsHitTesting(presents)
                    }
                    PictureMixLayer(cover: .init(radius: hero ? 0 : 12), covering: $pictureMixing)
                        .frame(height: side)
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .opacity(theaterCarries ? 0 : 1)
                .artFlight(size: size, drawn: up || controller.isPlaying ? 1 : 0.86)
                .animation(
                    motionReduced ? .easeInOut(duration: 0.2) : .spring(response: 0.5, dampingFraction: 0.88),
                    value: MorphShape(up: up, aspect: up ? full.width / max(full.height, 1) : 1)
                )
            }
            .frame(height: side)
            .task(id: presents) {
                // The card stays for the way back to the cover.
                if presents { cardMounted = true; return }
                try? await Task.sleep(for: .milliseconds(650))
                if !Task.isCancelled { cardMounted = false }
            }
            .overlay(alignment: .top) {
                if hero, !up, let caption = playbackOriginCaption {
                    Text(caption)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .shadow(color: .black.opacity(0.55), radius: 5, y: 1)
                        .padding(.top, 22)
                }
            }
            .padding(.top, hero ? 0 : 12)
            .padding(.bottom, hero ? 0 : 20)
            .overlay(alignment: .bottom) {
                BestPartPill()
                    .padding(.bottom, hero ? 16 : 28)
                    .playerChrome()
            }
            .overlay {
                if let notice = video.notice {
                    VideoNoticeCaption(notice: notice)
                        .playerChrome()
                }
            }
            .accessibilityLabel(controller.current?.title ?? String(localized: "Nothing playing"))
        }
    }

    /// What has to change for the shape to be worth animating: not the window.
    private struct MorphShape: Equatable {
        let up: Bool
        let aspect: CGFloat
    }

    /// The picture's own shape without the bars inside its frame, kept inside
    /// sane bounds, as large as the cover's height and the player's width allow.
    private static func pictureSize(aspect: CGFloat, side: CGFloat, width: CGFloat) -> CGSize {
        let shape = min(max(aspect, 0.5), 2.8)
        let wide = max(min(width, side * shape), 1)
        return CGSize(width: wide, height: wide / shape)
    }

    /// The Mac's larger video is on its way from here or back, or up.
    private var theaterCarries: Bool {
        #if os(macOS)
        MacTheaterFlight.shared.carries
        #else
        false
        #endif
    }

    @ViewBuilder
    private func stageCover(side: CGFloat, size: CGSize, hero: Bool, up: Bool) -> some View {
        // Animated artwork goes on until a picture really covers it, not from
        // the moment one is looked for.
        let moves = !up && !VideoTheaterHost.shared.presented
        if hero {
            HeroArtwork(
                entry: controller.current,
                canvasURL: controller.canvasURL,
                fallbackURL: controller.canvasFallbackURL,
                isPlaying: controller.isPlaying,
                canvasActive: moves,
                readabilityScrim: needsReadabilityScrim(width: side),
                melted: !up
            )
            .modifier(NextArtworkWarmer(next: controller.upNextEntry, side: side))
            .frame(width: side, height: side)
            .scaleEffect(max(size.width, size.height) / max(side, 1))
            .frame(width: size.width, height: size.height)
            .clipShape(.rect(cornerRadius: up ? 12 : 0, style: .continuous))
        } else {
            SleeveArt(
                entry: controller.current,
                canvasURL: controller.canvasURL,
                fallbackURL: controller.canvasFallbackURL,
                isPlaying: controller.isPlaying || up,
                canvasActive: moves,
                side: side,
                size: size,
                artist: artistPhoto
            )
            .modifier(NextArtworkWarmer(next: controller.upNextEntry, side: side))
        }
    }

    /// On the Mac the cover's place can show who is playing instead.
    private var artistPhoto: ArtistPhoto? {
        #if os(macOS)
        guard showsArtistPhoto, let current = controller.current, SongInfoLoader.supports(current) else { return nil }
        let known = feed.songId == current.id
        return ArtistPhoto(
            name: current.artist, url: known ? feed.portrait : nil, waiting: !known || feed.loadingPortrait
        )
        #else
        return nil
        #endif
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
                lines: controller.lyrics,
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
                // The deck it sits in steps aside while songs are picked.
                pill: !collapsesQueueDeck || queuePlaybackDeckVisible ? .shown : .hidden,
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
            if pane == .main {
                creditsRow
                    .transition(.opacity.animation(.easeInOut(duration: 0.2)))
            }
            // The sung line sits above the scrubber whenever the lyrics pane
            // itself is not showing it — iPad included: a player that knows
            // the words and only shows them behind a button reads as having
            // none.
            if pane != .lyrics {
                currentLyricStrip
                    .transition(.opacity.animation(.easeInOut(duration: 0.2)))
            }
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
            // Over the raw mesh `readabilityFoot` does this work instead.
            GeometryReader { geo in
                let raw = needsReadabilityScrim(width: geo.size.width)
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.30), location: 0.5),
                    .init(color: .black.opacity(0.55), location: 1),
                ], startPoint: .top, endPoint: .bottom)
                // Over the cards' page the backdrop is dark enough, and a
                // wash that stops where they start would show its edge.
                .opacity(raw || (pane == .main && hasFeed) ? 0 : 1)
                // In step with the blur it sits over.
                .animation(raw ? .easeInOut(duration: 0.25).delay(0.2) : .easeOut(duration: 0.1), value: raw)
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }
}
