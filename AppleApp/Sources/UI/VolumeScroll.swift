import SwiftUI

extension View {
    /// Two fingers or a wheel over a volume control turn it. `turn` is given
    /// how much louder, as a share of the whole slider.
    func scrollsVolume(when on: Bool = true, turn: @escaping (Double) -> Void) -> some View {
        #if os(macOS)
        background { VolumeScroll(on: on, turn: turn) }
        #else
        overlay { VolumeScroll(on: on, turn: turn) }
        #endif
    }
}

/// Points of trackpad travel from silence to full.
private let fullTravel = 260.0

#if os(macOS)
private struct VolumeScroll: NSViewRepresentable {
    let on: Bool
    let turn: (Double) -> Void

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ view: Catcher, context: Context) {
        view.on = on
        view.turn = turn
    }
    static func dismantleNSView(_ view: Catcher, coordinator: ()) { view.stop() }

    /// Watches the window's scrolling, as SwiftUI has no scroll of its own to
    /// give to a view that is not a scroll view.
    final class Catcher: NSView {
        var on = true
        var turn: (Double) -> Void = { _ in }
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                MainActor.assumeIsolated { self?.take(event) == true ? nil : event }
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func take(_ event: NSEvent) -> Bool {
            guard on, event.window === window, bounds.contains(convert(event.locationInWindow, from: nil)) else { return false }
            // What a flick leaves behind would run on past where the fingers let go.
            guard event.momentumPhase.isEmpty else { return true }
            // Away from the listener is louder, whichever way scrolling is set.
            let up = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
            guard up != 0 else { return true }
            turn(event.hasPreciseScrollingDeltas ? up / fullTravel : (up > 0 ? 0.04 : -0.04))
            return true
        }
    }
}
#else
private struct VolumeScroll: UIViewRepresentable {
    let on: Bool
    let turn: (Double) -> Void

    func makeUIView(context: Context) -> Catcher { Catcher() }
    func updateUIView(_ view: Catcher, context: Context) {
        view.on = on
        view.turn = turn
    }

    /// There only for a pointer's scrolling; fingers go through it to the slider.
    final class Catcher: UIView {
        var on = true
        var turn: (Double) -> Void = { _ in }

        init() {
            super.init(frame: .zero)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(scrolled))
            pan.allowedScrollTypesMask = .all
            pan.allowedTouchTypes = []
            addGestureRecognizer(pan)
        }

        required init?(coder: NSCoder) { fatalError("not from a nib") }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            on && event?.type == .scroll && bounds.contains(point) ? self : nil
        }

        @objc private func scrolled(_ pan: UIPanGestureRecognizer) {
            let up = -pan.translation(in: self).y
            pan.setTranslation(.zero, in: self)
            if up != 0 { turn(up / fullTravel) }
        }
    }
}
#endif
