#if os(macOS)
import AVFoundation
import AppKit
import SwiftUI

/// The Mac's Picture in Picture window.
///
/// The system's own shows nothing, or a corner of the picture, when it is given
/// frames instead of a video file, and frames are what a mix or a cover is. So
/// this is a window of the app's, which keeps to the system one's habits: above
/// everything, on every desktop and over full-screen apps, resting in a corner,
/// with its controls under the pointer. It never takes the keyboard.
@MainActor
final class MacPictureWindow: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// Holds the picture and follows the pointer whether or not the app is in front.
    private final class PictureView: NSView {
        let picture: CALayer
        var hovers: ((Bool) -> Void)?

        init(picture: CALayer) {
            self.picture = picture
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = .black
            layer?.cornerRadius = 12
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = true
            layer?.addSublayer(picture)
        }

        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            picture.frame = bounds
            CATransaction.commit()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { hovers?(true) }
        override func mouseExited(with event: NSEvent) { hovers?(false) }
    }

    private final class ControlsHost: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    @Observable
    final class State { var hovering = false }

    private static let widthKey = "pip.mac.width", cornerKey = "pip.mac.corner"
    private static let margin: CGFloat = 20

    private let state = State()
    private let panel: Panel
    private let resized: (CGFloat) -> Void
    private var settling = false
    private var settle: Task<Void, Never>?

    init(picture: CALayer, aspect: CGFloat, close: @escaping () -> Void, goBack: @escaping () -> Void, resized: @escaping (CGFloat) -> Void) {
        self.resized = resized
        panel = Panel(contentRect: CGRect(x: 0, y: 0, width: 480, height: 480 / aspect),
                      styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.title = String(localized: "Picture in Picture")
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentAspectRatio = CGSize(width: aspect, height: 1)
        panel.contentMinSize = CGSize(width: 260, height: 260 / aspect)
        panel.delegate = self

        let view = PictureView(picture: picture)
        view.hovers = { [state] in state.hovering = $0 }
        let controls = ControlsHost(rootView: AnyView(
            MacPictureControls(state: state, close: close, goBack: goBack)
                .environment(AppServices.shared.controller)
        ))
        controls.sizingOptions = []
        controls.autoresizingMask = [.width, .height]
        panel.contentView = view
        controls.frame = view.bounds
        view.addSubview(controls)
    }

    // MARK: - Opening and closing

    /// Grows out of `source`, in screen coordinates, into its corner.
    func open(from source: CGRect?, on screen: NSScreen?) {
        let area = (screen ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let saved = UserDefaults.standard.double(forKey: Self.widthKey)
        let aspect = panel.contentAspectRatio.width / panel.contentAspectRatio.height
        let width = min(max(saved > 0 ? saved : 480, 260), area.width * 0.6)
        let size = CGSize(width: width, height: width / aspect)
        let corner = UserDefaults.standard.object(forKey: Self.cornerKey) as? Int ?? 1
        let target = Self.rest(size: size, corner: corner, in: area)
        if let source, !calm {
            panel.setFrame(source, display: true)
            panel.orderFrontRegardless()
            move(to: target)
        } else {
            panel.setFrame(target, display: true)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            panel.animator().alphaValue = 1
        }
        resized(size.height)
    }

    /// Shrinks back into `target`, or fades where it is when there is none.
    func close(into target: CGRect?, then done: @escaping () -> Void) {
        settle?.cancel()
        settling = true
        state.hovering = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = target == nil || calm ? 0.2 : 0.35
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            if let target, !calm { panel.animator().setFrame(target, display: true) } else { panel.animator().alphaValue = 0 }
        } completionHandler: { [panel] in
            MainActor.assumeIsolated {
                panel.orderOut(nil)
                done()
            }
        }
    }

    func remove() {
        settle?.cancel()
        panel.delegate = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }

    private var calm: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func move(to frame: CGRect) {
        settling = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = calm ? 0 : 0.35
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            panel.animator().setFrame(frame, display: true)
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.settling = false }
        }
    }

    // MARK: - Resting in a corner

    /// Bit 0 is the right side, bit 1 the top.
    private static func rest(size: CGSize, corner: Int, in area: CGRect) -> CGRect {
        CGRect(
            x: corner & 1 == 1 ? area.maxX - size.width - margin : area.minX + margin,
            y: corner & 2 == 2 ? area.maxY - size.height - margin : area.minY + margin,
            width: size.width, height: size.height
        )
    }

    func windowDidMove(_ notification: Notification) {
        guard !settling, !panel.inLiveResize else { return }
        settleSoon()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        UserDefaults.standard.set(Double(panel.frame.width), forKey: Self.widthKey)
        resized(panel.frame.height)
        settleSoon()
    }

    /// Once the hand is off it, the nearest corner has it.
    private func settleSoon() {
        settle?.cancel()
        settle = Task { [weak self] in
            repeat { try? await Task.sleep(for: .milliseconds(80)) } while !Task.isCancelled && NSEvent.pressedMouseButtons != 0
            guard let self, !Task.isCancelled, let area = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
            let frame = panel.frame
            let corner = (frame.midX > area.midX ? 1 : 0) | (frame.midY > area.midY ? 2 : 0)
            UserDefaults.standard.set(corner, forKey: Self.cornerKey)
            let target = Self.rest(size: frame.size, corner: corner, in: area)
            if target != frame { move(to: target) }
        }
    }
}

/// What appears over the picture while the pointer is on it.
private struct MacPictureControls: View {
    let state: MacPictureWindow.State
    let close: () -> Void
    let goBack: () -> Void
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        ZStack {
            // Dragged anywhere; two clicks bring it back, as the button does.
            Color.black.opacity(state.hovering ? 0.35 : 0.001)
                .contentShape(.rect)
                .gesture(WindowDragGesture())
                .simultaneousGesture(TapGesture(count: 2).onEnded { goBack() })
                .accessibilityHidden(true)
            controls
                .opacity(state.hovering ? 1 : 0)
                .allowsHitTesting(state.hovering)
        }
        .allowsWindowActivationEvents(true)
        .animation(.easeInOut(duration: 0.18), value: state.hovering)
        .environment(\.colorScheme, .dark)
    }

    private var controls: some View {
        VStack(spacing: 0) {
            HStack {
                small("xmark", String(localized: "Close"), action: close)
                Spacer()
                small("pip.exit", String(localized: "Open BitChord"), action: goBack)
            }
            Spacer(minLength: 0)
            HStack(spacing: 26) {
                large("backward.fill", String(localized: "Previous"), size: 18) { controller.previous() }
                large(controller.isPlaying ? "pause.fill" : "play.fill",
                      controller.isPlaying ? String(localized: "Pause") : String(localized: "Play"), size: 30) {
                    controller.togglePlayPause()
                }
                large("forward.fill", String(localized: "Next"), size: 18) { controller.next() }
            }
            .leftToRightAlways()
            Spacer(minLength: 0)
            TimelineView(.animation(minimumInterval: 0.5, paused: !controller.isPlaying || !state.hovering)) { timeline in
                let duration = controller.duration
                let share = duration > 0 ? min(1, max(0, controller.livePosition(at: timeline.date) / duration)) : 0
                Capsule().fill(.white.opacity(0.3))
                    .overlay(alignment: .leading) {
                        GeometryReader { Capsule().fill(.white).frame(width: $0.size.width * share) }
                    }
                    .frame(height: 4)
                    .leftToRightAlways()
            }
            .accessibilityHidden(true)
        }
        .foregroundStyle(.white)
        .padding(12)
    }

    private func small(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(.black.opacity(0.4), in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func large(_ symbol: String, _ label: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}
#endif
