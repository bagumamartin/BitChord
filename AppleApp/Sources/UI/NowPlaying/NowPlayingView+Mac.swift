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

// The Mac player: the window's whole area, under the traffic lights.
extension NowPlayingView {
    #if os(macOS)
    /// The titlebar's height. The toolbar is not there while the player is, and
    /// in full screen nothing is, but the row keeps its place.
    private static var bar: CGFloat { 52 }

    var macOSBody: some View {
        // The same arrangement decision iOS makes, and for the same reason: the
        // two shapes are one set of slots arranged differently, so a Mac window
        // that is not wide enough gets the portrait player rather than a
        // two-column layout whose columns cannot hold what they are given.
        GeometryReader { geo in
            // Beside an open panel the page has the rest of the window.
            let beside = side == nil ? 0 : PlayerSidePanel<EmptyView>.width
            let page = CGSize(width: geo.size.width - beside, height: geo.size.height)
            let wide = PlayerLayout.takesLandscapeShape(width: page.width, height: page.height)
            ZStack {
                macBackdrop(size: geo.size)
                    .modifier(MacPlayerShell())
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                // Anywhere without a control of its own is a place to drag.
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                playerPage(size: page, foot: geo.safeAreaInsets.bottom) { size in
                    Group {
                        if wide {
                            twoColumnPlayer(
                                size: size,
                                compact: PlayerLayout.isCompactLandscape(width: page.width, height: page.height)
                            )
                        } else {
                            portraitPlayer
                        }
                    }
                    .padding(.top, max(0, Self.bar - geo.safeAreaInsets.top))
                }
                .frame(width: page.width)
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(!VideoTheaterHost.shared.presented)
                .accessibilityHidden(VideoTheaterHost.shared.presented)

                if !VideoTheaterHost.shared.presented {
                    sidePanel(head: max(0, Self.bar - geo.safeAreaInsets.top))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .zIndex(5)
                }

                // The full-screen video player fills the window as an overlay,
                // not a sheet: the window stays in place, and the video grows
                // out of its place in the player and goes back into it.
                if MacTheaterFlight.shared.mounted {
                    VideoTheaterView(controller: controller)
                        .modifier(MacTheaterShell())
                        .ignoresSafeArea()
                        .allowsHitTesting(VideoTheaterHost.shared.presented)
                        .zIndex(10)
                }
            }
            .onChange(of: VideoTheaterHost.shared.presented, initial: true) { _, presented in
                if presented { MacTheaterFlight.shared.present() } else { MacTheaterFlight.shared.dismiss() }
            }
            .onDisappear {
                VideoTheaterHost.shared.close()
                MacTheaterFlight.shared.reset()
            }
            .overlay(alignment: .top) {
                if !VideoTheaterHost.shared.presented {
                    // The folded player sits in the title row where there is
                    // room between its buttons, and under it where there is not.
                    let trailing = max(beside + 14, 222)
                    let roomy = geo.size.width - trailing >= 222 + 500
                    ZStack(alignment: .top) {
                        TitleRowFade(scroll: pageScroll, shown: pane == .main)
                            .padding(.trailing, beside)
                            .playerChrome()
                        macBar(holding: roomy ? trailing : nil)
                            .playerChrome()
                        if !roomy {
                            compactBar(wide: page.width >= 640)
                                .frame(maxWidth: 680)
                                .padding(.horizontal, 20)
                                .padding(.trailing, beside)
                                .padding(.top, Self.bar + 4)
                        }
                    }
                    .ignoresSafeArea()
                    .transition(.opacity.animation(.easeInOut(duration: 0.2)))
                }
            }
            .gesture(macPull(wide: wide, width: geo.size.width))
            .background {
                MacPlayerSwipe(
                    takes: { point, size in
                        macTakesPull(at: point, wide: wide, width: size.width)
                    },
                    close: { appModel.nowPlayingPresented = false }
                )
            }
        }
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func macBackdrop(size: CGSize) -> some View {
        ZStack {
            MeshBackdrop(seed: controller.current?.id.hashValue ?? 0, artwork: controller.current?.artworkData, artworkURL: controller.current?.thumbnailUrl)
            if needsReadabilityScrim(width: size.width),
               !PlayerLayout.takesLandscapeShape(width: size.width, height: size.height) {
                readabilityFoot(width: size.width)
            }
            if usesBlurredArtworkBackdrop(width: size.width, height: size.height) {
                if pane == .lyrics {
                    CanvasBackdrop(
                        entry: controller.current,
                        canvasURL: controller.canvasBackdropURL,
                        fallbackURL: controller.canvasFallbackURL,
                        isPlaying: controller.isPlaying,
                        blurRadius: canvasBackdropBlur,
                        enabled: canvasBackdropEnabled && !VideoPlayback.shared.showsVideo && !VideoPlayback.shared.holdsDeck
                    )
                    .transition(.opacity)
                } else {
                    FullArtworkBlurBackdrop(entry: controller.current)
                        .transition(.opacity)
                }
            }
        }
    }

    // ---- Pulling the player down --------------------------------------------

    /// The lyrics and the queue keep their own drags and scrolling.
    private func macTakesPull(at point: CGPoint, wide: Bool, width: CGFloat) -> Bool {
        guard !VideoTheaterHost.shared.presented, !mixViewOpen else { return false }
        // Scrolled, the page's own scrolling comes first.
        return (pane == .main && pageScroll.atTop) || (wide && pane != .main && point.x < width * 0.45)
    }

    private func macPull(wide: Bool, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { drag in
                let morph = MacPlayerMorph.shared
                if pulls == nil {
                    let down = drag.translation.height > abs(drag.translation.width)
                    pulls = down && macTakesPull(at: drag.startLocation, wide: wide, width: width) && morph.beginPull()
                }
                if pulls == true { morph.pull(drag.translation.height) }
            }
            .onEnded { drag in
                let pulled = pulls == true
                pulls = nil
                if pulled, MacPlayerMorph.shared.endPull(speed: drag.velocity.height) {
                    appModel.nowPlayingPresented = false
                }
            }
    }

    // ---- The row beside the traffic lights ----------------------------------

    /// `trailing` is the room the folded player leaves at its end, when it is in
    /// this row. It belongs to the row itself: laid over it from outside, the
    /// row's own window dragging took its clicks.
    private func macBar(holding trailing: CGFloat?) -> some View {
        HStack(spacing: 10) {
            Button {
                appModel.nowPlayingPresented = false
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    // Settles a chevron's weight, which sits low in its box.
                    .offset(y: 1)
            }
            .buttonStyle(MacBarButtonStyle())
            .keyboardShortcut(.cancelAction)
            .help("Close Player")
            .accessibilityLabel("Close Player")

            MacFullScreenButton()
                .buttonStyle(MacBarButtonStyle())

            // Only while the cover it changes is in sight.
            if !pageScroll.folded, let current = controller.current, SongInfoLoader.supports(current) {
                Button { showsArtistPhoto.toggle() } label: {
                    Image(systemName: showsArtistPhoto ? "person.fill" : "person")
                        .font(.system(size: 13, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(MacBarButtonStyle())
                .help(showsArtistPhoto ? "Show Artwork" : "Show Artist Photo")
                .accessibilityLabel("Show Artist Photo")
                .accessibilityAddTraits(showsArtistPhoto ? .isSelected : [])
                .transition(.opacity)
            }

            Spacer(minLength: 12)

            if !controller.hideVolumeBar {
                ToolbarVolumeSlider(volume: Binding(
                    get: { controller.sliderVolume },
                    set: { controller.sliderVolume = $0 }
                ))
                .disabled(controller.volumeSliderDisabled)
                .help(controller.volumeSliderDisabledReason ?? String(localized: "Volume"))
                .padding(.horizontal, 12)
                .frame(height: 32)
                .modifier(MacBarGlass(shape: Capsule()))
                .scrollsVolume { controller.nudgeSliderVolume(by: $0) }
            }

            OutputPickerButton()
                .buttonStyle(MacBarButtonStyle())

            if let side {
                Button { openBeside(side) } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(MacBarButtonStyle())
                .help("Close")
                .accessibilityLabel("Close")
                .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, macFullScreen ? 16 : 92)
        .padding(.trailing, 16)
        .frame(height: Self.bar)
        .overlay {
            if let trailing {
                compactBar(wide: true, inTitleRow: true)
                    .frame(maxWidth: 680)
                    .padding(.leading, 222)
                    .padding(.trailing, trailing)
            }
        }
        .modifier(MacTitleRow(taken: pageScroll.folded && pane == .main ? trailing.map { (222, $0) } : nil))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in macFullScreen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in macFullScreen = false }
        .onAppear { macFullScreen = MacFullScreenButton.playerWindow?.styleMask.contains(.fullScreen) ?? false }
    }
    #endif
}

#if os(macOS)
/// A round button in the title row, the whole of which takes the click.
private struct MacBarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 32, height: 32)
            .contentShape(Circle())
            .modifier(MacBarGlass(shape: Circle()))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private struct MacBarGlass<S: Shape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: shape)
        } else {
            content.background(.ultraThinMaterial, in: shape)
        }
    }
}
#endif
