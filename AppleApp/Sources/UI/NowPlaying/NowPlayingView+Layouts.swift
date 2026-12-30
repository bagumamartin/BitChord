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

// The iPhone and iPad layouts: portrait, two-column and compact landscape.
extension NowPlayingView {
    // ---- The player's arrangements -----------------------------------------
    //
    // Upstream's portrait player is two things, and the port had them the wrong
    // way up. A *pinned bottom deck* — credits, scrubber, transport, toggles —
    // measured at its natural height and fixed to the foot of the screen, and the
    // space above it, which is whatever the artwork or an open panel needs.
    //
    // What this had instead was one `VStack`: the artwork at full size, then
    // everything else crammed beneath it, then lyrics and queue in a fixed
    // 220-point strip. That put the artwork's size in charge of the layout, left
    // the lyrics with a strip too short to read, and moved the transport
    // depending on what was on screen. Pinned to the foot instead, the deck is
    // in the same place on every screen, and all that is left above it is the
    // stage.
    //
    // There are three arrangements, and they are one set of slots arranged
    // differently: the portrait player, the compact two-column player (a short
    // landscape window), and the wide two-column player (the sleeve and the deck
    // beside an open pane — a landscape window, or a regular-width tablet held
    // upright, which is N1).
    //
    // Everything below this comment is shared by both platforms. Only the two
    // bodies and the two toolbars are platform-specific, and they are the
    // arrangement — which is the only thing that should differ.
    #if os(iOS)
    var iOSBody: some View {
        VideoTheaterCover(controller: controller) {
            iOSPlayer
        }
    }

    /// The player itself; the full-screen video cover and the zoom namespace
    /// the card shares with it are hosted around it by [iOSBody].
    ///
    /// No navigation stack here: the player is already the root of
    /// `PlayerNavigationStack`. A second one inside it hid that stack's pages,
    /// so opening an artist or album pushed a blank warning page.
    private var iOSPlayer: some View {
        // The arrangement is the only thing that differs between the
        // shapes, so the arrangement is the only thing decided here. Every
        // slot below — the sleeve, the panes, the deck — is built once and
        // used by all of them, which is upstream's arrangement and the
        // reason rotating mid-song carries the open pane, the scrub and the
        // translation mode across instead of resetting them.
        GeometryReader { geo in
            ZStack {
                // The blur goes up before the cover has moved and comes
                // away once it has landed. The backdrop beneath continues
                // the cover's lower edge, so it only makes sense with the
                // cover at rest over it.
                ZStack {
                    MeshBackdrop(seed: controller.current?.id.hashValue ?? 0, artwork: controller.current?.artworkData, artworkURL: controller.current?.thumbnailUrl)
                        .ignoresSafeArea()
                    if !isIPad && !PlayerLayout.takesLandscapeShape(width: geo.size.width, height: geo.size.height) && fullBleedOn && !videoShowing {
                        ArtworkContinuation(entry: controller.current, seam: geo.size.width)
                            .modifier(FollowsPlayerScroll(scroll: pageScroll))
                            .ignoresSafeArea(edges: .bottom)
                    }
                    if !isIPad, !videoShowing, !PlayerLayout.takesLandscapeShape(width: geo.size.width, height: geo.size.height) {
                        readabilityFoot(width: geo.size.width)
                            .modifier(FollowsPlayerScroll(scroll: pageScroll))
                            .ignoresSafeArea(edges: .bottom)
                    }
                    // One blurred cover under every pane, with the lyrics'
                    // fullscreen canvas over it when there is a clip.
                    // Always mounted: a removed layer goes at once,
                    // whatever its transition asks for.
                    let blurred = usesBlurredArtworkBackdrop(width: geo.size.width, height: geo.size.height)
                    CanvasBackdrop(
                        entry: controller.current,
                        canvasURL: controller.canvasBackdropURL,
                        fallbackURL: controller.canvasFallbackURL,
                        isPlaying: controller.isPlaying,
                        blurRadius: canvasBackdropBlur,
                        enabled: canvasBackdropEnabled && pane == .lyrics && !VideoPlayback.shared.showsVideo && !VideoPlayback.shared.holdsDeck
                    )
                    .ignoresSafeArea()
                    // Comes up under the cards as well, as the cover leaves.
                    .modifier(ShowsWithPlayerScroll(scroll: pageScroll, shown: blurred))
                    .animation(blurred ? .easeOut(duration: 0.1) : .easeInOut(duration: 0.25).delay(0.2), value: blurred)
                }
                .animation(.easeInOut(duration: 0.28), value: pane)

                // One decision, then one of two arrangements. The
                // cross-fade is bound to `pane` rather than to the shape,
                // so rotating still hard-cuts the way it always has.
                let compact = PlayerLayout.isCompactLandscape(width: geo.size.width, height: geo.size.height)
                // Beside an open panel the page has the rest of the screen.
                let page = CGSize(
                    width: geo.size.width - (side == nil ? 0 : PlayerSidePanel<EmptyView>.width), height: geo.size.height
                )
                playerPage(size: page, foot: geo.safeAreaInsets.bottom, compact: compact) { size in
                    ZStack {
                        if showsTwoColumns(size: page) {
                            twoColumnPlayer(size: size, compact: compact)
                                .transition(.opacity)
                        } else {
                            portraitPlayer
                                .transition(.opacity)
                        }
                    }
                    // The portrait phone's panes bring their own space at the
                    // top. Moving the whole stage for them shifted the cover's
                    // start and end points as it set off.
                    .padding(.top, isIPad ? 16 : (pane != .main && showsTwoColumns(size: geo.size) ? 14 : 0))
                }
                .frame(width: isIPad ? page.width : nil)
                .frame(maxWidth: .infinity, alignment: .leading)
                    #if os(iOS)
                .overlay(alignment: .top) {
                    if !isIPad, fullBleedOn, !videoShowing,
                       geo.safeAreaInsets.top > 0,
                       !PlayerLayout.takesLandscapeShape(width: geo.size.width, height: geo.size.height) {
                        HeroCrown(entry: controller.current, width: geo.size.width, inset: geo.safeAreaInsets.top)
                            .opacity(pane == .main ? 1 : 0)
                            .animation(
                                pane == .main ? .easeInOut(duration: 0.2).delay(0.15) : .easeOut(duration: 0.1),
                                value: pane == .main
                            )
                            .modifier(FollowsPlayerScroll(scroll: pageScroll))
                    }
                }
                    #endif
                .animation(isIPad ? .easeInOut(duration: 0.22) : nil, value: pane)
                // A phone turning to landscape with the inline video on the
                // main pane opens the full-screen player; turning back
                // closes it when the rotation opened it.
                .onChange(of: geo.size) { _, size in
                    VideoTheaterHost.shared.geometryChanged(
                        landscape: PlayerLayout.takesLandscapeShape(width: size.width, height: size.height),
                        videoInline: VideoPlayback.shared.presents && pane == .main,
                        compact: !isIPad
                    )
                }
            }
        }
        .overlay(alignment: .top) {
            GeometryReader { geo in
                let beside = side == nil ? 0 : PlayerSidePanel<EmptyView>.width
                compactBar(wide: geo.size.width - beside >= 560)
                    .frame(maxWidth: 760)
                    .padding(.horizontal, 14)
                    .padding(.trailing, beside)
                    .padding(.top, geo.safeAreaInsets.top > 0 ? 0 : 10)
                    .frame(maxWidth: .infinity)
            }
        }
        .overlay(alignment: .trailing) { sidePanel(head: 44) }
        // Keep the grabber outside the scrollable panes.
        .overlay(alignment: .top) {
            Button { dismiss() } label: {
                Capsule()
                    .fill(.white.opacity(0.45))
                    .frame(width: 42, height: 5)
                    .frame(width: 80, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .opacity(pageScroll.folded && pane == .main ? 0 : 1)
            .animation(.easeInOut(duration: 0.2), value: pageScroll.folded)
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbarTitleDisplayMode(.inline)
        // While the queue pane is up the keyboard overlays the player
        // instead of pushing it: the pinned deck keeps its original screen
        // position and the keyboard slides over the queue's foot. Scoped
        // to the queue pane — the only place in the player a field raises
        // the keyboard; every other surface keeps the system's avoidance.
        .ignoresSafeArea(.keyboard, edges: pane == .queue ? .all : [])
    }
    #endif

    /// The shape test lives in [PlayerLayout] with the rest of the window rules,
    /// so the thresholds have one definition and can be checked without a window.

    /// Whether the player is arranged as two columns: always in a landscape
    /// window, and in a regular-width window while the lyrics or the queue are
    /// open, where the pane sits beside the sleeve rather than over its stage
    /// (`PlayerLayout.putsPaneBesideStage`, N1).
    ///
    /// The main pane is deliberately not two columns on a tablet held upright:
    /// with neither pane open there is nothing to put in the second column, and
    /// an empty one is dead space beside a sleeve that could have used it. That
    /// leaves the portrait player's main pane — the large sleeve and the pinned
    /// deck — exactly as it is.
    private func showsTwoColumns(size: CGSize) -> Bool {
        if PlayerLayout.takesLandscapeShape(width: size.width, height: size.height) {
            return true
        }
        return pane != .main && PlayerLayout.putsPaneBesideStage(
            width: size.width,
            regularWidth: isIPad
        )
    }

    /// The portrait player: stage above, pinned deck below.
    var portraitPlayer: some View {
        VStack(spacing: 0) {
            stage
            if (pane != .lyrics || lyricsControlsOpen || keepsLyricsPlaybackDeckVisible),
               queuePlaybackDeckVisible {
                deck
                    .playerChrome()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: lyricsControlsOpen)
        .animation(.easeInOut(duration: 0.22), value: queuePlaybackDeckVisible)
    }

    /// The two-column player: the sleeve and the deck on the left, the open pane
    /// on the right.
    ///
    /// A short landscape window takes the compact variant, where the pane's
    /// contents share the right column with the credits and the transport.
    /// Everything else — a landscape iPad or Mac window, and a regular-width iPad
    /// held upright with the lyrics or Up Next open — takes the wide variant:
    /// Apple Music's two-column player, transport always on the left and the pane
    /// on the right.
    func twoColumnPlayer(size: CGSize, compact: Bool) -> some View {
        let gutter = PlayerLayout.gutter(compact: compact)
        return Group {
            if compact {
                compactLandscapePlayer(size: size, gutter: gutter)
            } else {
                wideTwoColumnPlayer(size: size, gutter: gutter)
            }
        }
    }

    private func compactLandscapePlayer(size: CGSize, gutter: CGFloat) -> some View {
        HStack(spacing: 0) {
            VStack(spacing: 12) {
                GeometryReader { geo in
                    artworkStage(
                        side: max(80, min(geo.size.width, geo.size.height)),
                        collapsed: false,
                        controlsEnabled: pane == .main
                    )
                    // Cover, video and the mix between them share one centre.
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
                playerActionRow
                    .playerChrome()
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, gutter)

            Group {
                switch pane {
                case .main:
                    VStack(spacing: 14) {
                        creditsRow
                        currentLyricStrip
                        positionControls
                        playerTransport
                    }
                    .transition(.opacity)
                case .lyrics, .queue:
                    panel()
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            .playerChrome()
            .animation(.easeInOut(duration: 0.2), value: pane)
        }
        .frame(maxWidth: PlayerLayout.landscapeMaxWidth)
        .frame(maxWidth: .infinity)
    }

    private func wideTwoColumnPlayer(size: CGSize, gutter: CGFloat) -> some View {
#if os(macOS)
        let maximumWidth = PlayerLayout.macLandscapeMaxWidth
        let artworkMaximum: CGFloat = 460
        let artworkHeightFraction: CGFloat = 0.46
        let leftColumnMaximum: CGFloat = 480
#else
        let maximumWidth = PlayerLayout.ipadLandscapeMaxWidth
        let artworkMaximum: CGFloat = 560
        let artworkHeightFraction: CGFloat = 0.58
        let leftColumnMaximum: CGFloat = 600
#endif
        return HStack(spacing: 36) {
            // Left column: Large Album Artwork + Full Transport Deck
            VStack(spacing: 16) {
                Spacer(minLength: 0)

                GeometryReader { geo in
                    let side = min(geo.size.width, geo.size.height)
                    artworkStage(side: max(180, side), collapsed: false, controlsEnabled: pane == .main)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
                .frame(maxHeight: min(size.height * artworkHeightFraction, artworkMaximum))

                VStack(spacing: 12) {
                    creditsRow

                    // The line being sung, as the phone shows it, while the
                    // lyrics column is closed. With the column open it would
                    // print the same line twice, side by side.
                    if pane != .lyrics {
                        currentLyricStrip
                            .padding(.horizontal, 12)
                    }

                    positionControls
                        .padding(.horizontal, 12)

                    playerTransport

                    #if os(iOS)
                    if !controller.hideVolumeBar {
                        deckVolumeRow
                            .padding(.horizontal, 12)
                    }
                    #endif
                    // The pane-reactive pill lives on every platform: queue
                    // actions in the queue pane, output/party elsewhere. It used
                    // to sit inside the iOS gate below, so macOS never showed
                    // it at all.
                    actionRowPill
                        .onGeometryChange(for: CGFloat.self) { pill in
                            (pill.bounds(of: .named("columns"))?.maxY ?? 0) - pill.size.height / 2
                        } action: { if $0 > 0 { pillRise = $0 } }
                    #if os(iOS)
                    Text(outputCaption)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                        .accessibilityLabel(outputCaption)
                    #endif
                }
                .frame(maxWidth: leftColumnMaximum - 40)
                .playerChrome()

                Spacer(minLength: 0)
            }
            .frame(maxWidth: leftColumnMaximum)
            // No leading inset when the player stands alone: it centers in
            // the full width rather than sitting gutter-shifted.
            .padding(.leading, pane == .main ? 0 : gutter)

            // Right column: Lyrics or Queue — and nothing in the main pane.
            // With neither panel selected the player takes the full width,
            // centered; an empty panel column would just leave dead space.
            if pane != .main {
                Group {
                    if pane == .queue {
                        UpNextPane(
                            onOpenLyrics: { pane = .lyrics },
                            pill: .shown
                        )
                            .transition(.opacity)
                    } else {
                        desktopLyricsPane
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, max(72, pillRise + 34))
                .padding(.trailing, gutter)
                .playerChrome()
                .transition(.opacity)
            }
        }
        .frame(maxWidth: maximumWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .coordinateSpace(.named("columns"))
        .overlay(alignment: .bottomTrailing) {
            // In line with the pill, whatever is under or over that.
            landscapePaneSwitcher
                .frame(height: 0)
                .padding(.trailing, gutter)
                .padding(.bottom, pillRise)
                // The bar has both of them once the page is under way.
                .modifier(LeavesWithPlayerScroll(scroll: pageScroll))
                .playerChrome()
        }
        .animation(.easeInOut(duration: 0.2), value: pane)
    }

    private var landscapePaneSwitcher: some View {
        // Two separate buttons with air between them, like Music: lyrics and
        // queue are mutually exclusive in function but not one joined
        // toggle — no shared capsule, no cramped spacing. Each one toggles:
        // tapping the highlighted pane returns to the main player, so the
        // switcher can always reach the neither-selected state.
        HStack(spacing: 18) {
            actionGlyph(.bchLyrics, selected: pane == .lyrics, label: String(localized: "Lyrics")) {
                Haptics.play(.expand)
                pane = pane == .lyrics ? .main : .lyrics
            }
            queueActionGlyph
        }
    }
}
