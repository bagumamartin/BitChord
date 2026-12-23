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
            let wide = PlayerLayout.takesLandscapeShape(width: geo.size.width, height: geo.size.height)
            ZStack {
                macBackdrop(size: geo.size)
                    .modifier(MacPlayerShell())
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                // Anywhere without a control of its own is a place to drag.
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                Group {
                    if wide { twoColumnPlayer(size: geo.size) } else { portraitPlayer }
                }
                .padding(.top, max(0, Self.bar - geo.safeAreaInsets.top))

                // The full-screen video player fills the window as an overlay,
                // not a sheet: the window stays in place.
                if VideoTheaterHost.shared.presented {
                    VideoTheaterView(controller: controller)
                        .ignoresSafeArea()
                        .transition(.opacity)
                        .zIndex(10)
                }
            }
            .animation(.easeInOut(duration: 0.25), value: VideoTheaterHost.shared.presented)
            .overlay(alignment: .top) {
                if !VideoTheaterHost.shared.presented {
                    macBar
                        .playerChrome()
                        .ignoresSafeArea()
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
                        enabled: canvasBackdropEnabled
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
        return pane == .main || (wide && point.x < width * 0.45)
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

    private var macBar: some View {
        HStack(spacing: 10) {
            Button {
                appModel.nowPlayingPresented = false
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    // Settles a chevron's weight, which sits low in its box.
                    .offset(y: 1)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .modifier(MacBarGlass(shape: Circle()))
            .keyboardShortcut(.cancelAction)
            .help("Close Player")
            .accessibilityLabel("Close Player")

            MacFullScreenButton()
                .buttonStyle(.plain)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
                .modifier(MacBarGlass(shape: Circle()))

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
            }

            OutputPickerButton()
                .buttonStyle(.plain)
                .frame(width: 32, height: 32)
                .contentShape(Circle())
                .modifier(MacBarGlass(shape: Circle()))
        }
        .foregroundStyle(.white)
        .padding(.leading, macFullScreen ? 16 : 92)
        .padding(.trailing, 16)
        .frame(height: Self.bar)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in macFullScreen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in macFullScreen = false }
        .onAppear { macFullScreen = MacFullScreenButton.playerWindow?.styleMask.contains(.fullScreen) ?? false }
    }
    #endif
}

#if os(macOS)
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
