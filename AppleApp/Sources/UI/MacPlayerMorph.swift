#if os(macOS)
import AppKit
import SwiftUI
import BitChordShared

/// Carries the full player out of the pill and back into it.
///
/// Everything on the way is a function of one number, `progress`: the player's
/// backdrop is cut down to the pill's own outline, its controls fade, and the
/// cover or the video itself, not a picture of it, travels to the thumbnail.
/// The same number is under a drag, a trackpad swipe and the spring after them.
@MainActor
@Observable
final class MacPlayerMorph {
    static let shared = MacPlayerMorph()
    private init() {}

    enum Place { case pill, thumbnail, art }

    /// Where everything rests, in the window, from its top left corner.
    struct Trip {
        var window = CGRect.zero
        var pill = CGRect.zero
        var thumbnail: CGRect?
        var art: CGRect?
        /// The window's own corners; none in full screen.
        var corner: CGFloat = 0
    }

    /// The player exists.
    private(set) var mounted = false
    /// It is at rest over the whole window, with nothing to draw beneath it.
    private(set) var open = false
    /// It is leaving, or has left, so the window's toolbar is wanted again.
    private(set) var leaving = false
    /// Laid out and measured: until then nothing of it shows.
    private(set) var ready = false
    /// It has reached the pill and hands the cover back.
    private(set) var landed = false
    private(set) var trip = Trip()
    /// 0 fills the window, 1 is the pill.
    private(set) var progress: CGFloat = 1

    /// The thumbnail in the pill is the travelling cover for now.
    var carriesCover: Bool { mounted && !landed && ready && trip.art != nil && trip.thumbnail != nil }

    @ObservationIgnored private var markers: [Place: [Weak]] = [:]
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var preparing: Task<Void, Never>?
    @ObservationIgnored private var pulling = false
    /// How fast it was let go, in progress per second.
    @ObservationIgnored private var thrown: CGFloat = 0

    private struct Weak { weak var view: MacMorphMarker.MarkerView? }

    fileprivate func register(_ view: MacMorphMarker.MarkerView) {
        markers[view.place] = (markers[view.place] ?? []).filter { $0.view != nil && $0.view !== view } + [Weak(view: view)]
    }

    /// The most recent one on screen: every page of the browse stack has a pill.
    private func rect(_ place: Place) -> CGRect? {
        for case let view? in (markers[place] ?? []).reversed().map(\.view) {
            guard let content = view.window?.contentView, view.bounds.width > 1, !view.isHiddenOrHasHiddenAncestor else { continue }
            let base = view.convert(view.bounds, to: nil)
            let rect = CGRect(x: base.minX, y: content.bounds.height - base.maxY, width: base.width, height: base.height)
            if content.bounds.intersects(rect) { return rect }
        }
        return nil
    }

    /// The cover, or the video in its place, from the window's top left.
    var artRect: CGRect? { rect(.art) }

    private func measure() {
        guard let window = (markers[.art] ?? []).compactMap(\.view?.window).last
            ?? (markers[.pill] ?? []).compactMap(\.view?.window).last,
              let content = window.contentView else { return }
        var next = Trip()
        next.window = CGRect(origin: .zero, size: content.bounds.size)
        next.pill = rect(.pill) ?? CGRect(x: next.window.midX - 300, y: next.window.maxY - 72, width: 600, height: 60)
        next.thumbnail = rect(.thumbnail)
        next.art = rect(.art)
        next.corner = window.styleMask.contains(.fullScreen) ? 0 : 16
        trip = next
    }

    var plain: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || PlatformSettings.shared.getBoolean(key: "reduce_animation", default: false)
    }

    // MARK: Opening and closing

    func present() {
        run += 1
        let turn = run
        leaving = false
        if mounted, ready {
            landed = false
            go(to: 0, turn: turn)
            return
        }
        mounted = true
        landed = false
        open = false
        ready = false
        progress = 1
        VideoPlayback.shared.sharesPicture = true
        preparing?.cancel()
        preparing = Task {
            // Laid out first, and with the picture on its layer, so the first
            // frame that moves is already the right one.
            let deadline = ContinuousClock.now + .milliseconds(260)
            var turns = 0
            while !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(16))
                turns += 1
                if turns >= 2, rect(.art) != nil, !VideoPlayback.shared.showsVideo || VideoPlayback.shared.cardShowsPicture { break }
            }
            guard !Task.isCancelled, turn == run else { return }
            measure()
            ready = true
            // One turn at the pill, or the change would have nowhere to start.
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, turn == run else { return }
            go(to: 0, turn: turn)
        }
    }

    func dismiss() {
        guard mounted, !leaving else { return }
        run += 1
        preparing?.cancel()
        if !pulling { measure() }
        pulling = false
        leaving = true
        open = false
        ready = true
        VideoPlayback.shared.sharesPicture = true
        go(to: 1, turn: run)
    }

    private func go(to end: CGFloat, turn: Int) {
        let left = end - progress
        let push = abs(left) > 0.01 ? min(max(thrown / left, 0), 12) : 0
        thrown = 0
        let motion: Animation = plain ? .easeInOut(duration: 0.22)
            : .interpolatingSpring(duration: end == 0 ? 0.46 : 0.42, bounce: 0.04, initialVelocity: push)
        withAnimation(motion, completionCriteria: .logicallyComplete) {
            progress = end
        } completion: { [weak self] in
            guard let self, self.run == turn else { return }
            if end == 0 { self.settleOpen() } else { self.settleAway(turn) }
        }
    }

    private func settleOpen() {
        open = true
        VideoPlayback.shared.sharesPicture = false
    }

    private func settleAway(_ turn: Int) {
        withAnimation(.easeOut(duration: 0.14)) { landed = true }
        Task {
            try? await Task.sleep(for: .milliseconds(170))
            guard turn == run else { return }
            mounted = false
            ready = false
            VideoPlayback.shared.sharesPicture = false
        }
    }

    // MARK: By hand

    /// Takes hold of the player. False when it is not at rest.
    func beginPull() -> Bool {
        guard open, !pulling, !plain else { return false }
        measure()
        pulling = true
        open = false
        VideoPlayback.shared.sharesPicture = true
        return true
    }

    /// `down` is how far the pointer or the fingers have gone, in points.
    func pull(_ down: CGFloat) {
        guard pulling else { return }
        progress = min(max(down / max(trip.pill.minY, 1), 0), 1)
    }

    /// Lets go, at `speed` points a second. True when it should close.
    func endPull(speed: CGFloat) -> Bool {
        guard pulling else { return false }
        thrown = speed / max(trip.pill.minY, 1)
        if abs(speed) > 500 ? speed > 0 : progress > 0.28 { return true }
        pulling = false
        run += 1
        go(to: 0, turn: run)
        return false
    }

    // MARK: Where things are

    static func ease(_ value: CGFloat) -> CGFloat {
        let t = min(max(value, 0), 1)
        return t * t * (3 - 2 * t)
    }

    static func mix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

    /// The player's outline on its way: its top stays under the hand, and its
    /// sides come in as it nears the pill.
    func outline(at progress: CGFloat) -> CGRect {
        let near = Self.ease(progress), whole = trip.window, pill = trip.pill
        let left = Self.mix(0, pill.minX, near), right = Self.mix(whole.maxX, pill.maxX, near)
        let top = Self.mix(0, pill.minY, progress), bottom = Self.mix(whole.maxY, pill.maxY, near)
        return CGRect(x: left, y: top, width: max(right - left, 1), height: max(bottom - top, 1))
    }

    /// The cover's place on its way from where it rests to the thumbnail.
    func cover(at progress: CGFloat) -> (centre: CGPoint, near: CGFloat)? {
        guard let art = trip.art, let thumbnail = trip.thumbnail else { return nil }
        let near = Self.ease(progress)
        let drop = progress * trip.pill.minY
        return (CGPoint(x: Self.mix(art.midX, thumbnail.midX, Self.ease((progress - 0.15) / 0.85)),
                        y: min(Self.mix(art.midY + drop, thumbnail.midY, near), max(art.midY, thumbnail.midY))), near)
    }
}

// MARK: - The video, larger

/// Carries the video out of the player's picture to the whole window, and back.
///
/// `progress` is 1 in the picture's place and 0 over the window. With Reduce
/// Motion, or with no picture to leave from, it fades instead.
@MainActor
@Observable
final class MacTheaterFlight {
    static let shared = MacTheaterFlight()
    private init() {}

    private(set) var mounted = false
    /// Over the whole window and at rest: its controls may show.
    private(set) var settled = false
    /// The picture is up here and not in the player beneath.
    private(set) var carries = false
    private(set) var progress: CGFloat = 1
    private(set) var opacity: CGFloat = 0
    fileprivate private(set) var card = CGRect.zero
    fileprivate private(set) var window = CGSize.zero
    /// The theater has a picture, or a cover, to move.
    @ObservationIgnored var hasPicture = false

    @ObservationIgnored private var run = 0

    /// Where to leave from or land; nil when it should fade.
    private func measure() -> Bool {
        guard !MacPlayerMorph.shared.plain, !VideoPlayback.shared.pictureInPictureActive,
              let rect = MacPlayerMorph.shared.artRect,
              let size = MacFullScreenButton.playerWindow?.contentView?.bounds.size else { return false }
        card = rect
        window = size
        return true
    }

    func present() {
        run += 1
        let turn = run
        if mounted { rise(turn); return }
        hasPicture = false
        progress = 1
        opacity = 0
        mounted = true
        Task {
            // The larger picture first has a frame of its own.
            let deadline = ContinuousClock.now + .milliseconds(300)
            repeat { try? await Task.sleep(for: .milliseconds(16)) }
            while !hasPicture && ContinuousClock.now < deadline && turn == run
            guard turn == run else { return }
            if measure() {
                carries = true
                opacity = 1
            } else {
                progress = 0
            }
            // One turn there, or the change would have nowhere to start.
            try? await Task.sleep(for: .milliseconds(16))
            guard turn == run else { return }
            rise(turn)
        }
    }

    private func rise(_ turn: Int) {
        withAnimation(carries ? .spring(duration: 0.45, bounce: 0.02) : .easeInOut(duration: 0.22),
                      completionCriteria: .logicallyComplete) {
            progress = 0
            opacity = 1
        } completion: { [weak self] in
            guard let self, self.run == turn else { return }
            self.settled = true
        }
    }

    func dismiss() {
        guard mounted else { return }
        run += 1
        let turn = run
        settled = false
        let lands = opacity > 0 && measure()
        carries = lands
        withAnimation(lands ? .spring(duration: 0.4, bounce: 0.02) : .easeInOut(duration: 0.22),
                      completionCriteria: .logicallyComplete) {
            if lands { progress = 1 } else { opacity = 0 }
        } completion: { [weak self] in
            guard let self, self.run == turn else { return }
            self.reset()
        }
    }

    /// The player itself is gone.
    func reset() {
        run += 1
        mounted = false
        settled = false
        carries = false
        progress = 1
        opacity = 0
    }
}

struct MacTheaterShell: ViewModifier {
    func body(content: Content) -> some View {
        let flight = MacTheaterFlight.shared, video = VideoPlayback.shared
        content
            .modifier(Move(
                progress: flight.progress, card: flight.card, window: flight.window,
                aspect: video.presents ? CGFloat(video.aspectRatio) : 1,
                share: video.presents ? CGFloat(video.shownShare) : 1
            ))
            .opacity(flight.opacity)
    }

    private struct Move: ViewModifier, Animatable {
        var progress: CGFloat
        let card: CGRect
        let window: CGSize
        let aspect: CGFloat
        let share: CGFloat
        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        func body(content: Content) -> some View {
            let moves = abs(progress) > 0.0001 && card.width > 1 && window.width > 1
            // How large the picture is over the window, the bars in its frame aside.
            let wide = max(min(window.width, window.height * max(aspect, 0.1)), 1)
            let tall = max(wide / max(aspect, 0.1) * share, 1)
            let small = max(card.width / wide, card.height / tall)
            let x = MacPlayerMorph.mix(window.width / 2, card.midX, progress)
            let y = MacPlayerMorph.mix(window.height / 2, card.midY, progress)
            let width = max(MacPlayerMorph.mix(window.width, card.width, progress), 1)
            let height = max(MacPlayerMorph.mix(window.height, card.height, progress), 1)
            content
                .scaleEffect(moves ? max(MacPlayerMorph.mix(1, small, progress), 0.01) : 1)
                .offset(x: moves ? x - window.width / 2 : 0, y: moves ? y - window.height / 2 : 0)
                .clipShape(Outline(
                    rect: moves ? CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height) : nil,
                    radius: 12 * min(max(progress, 0), 1)
                ))
        }
    }

    private struct Outline: Shape {
        let rect: CGRect?
        let radius: CGFloat
        func path(in whole: CGRect) -> Path {
            guard let rect else { return Path(whole) }
            return Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
        }
    }
}

/// The empty part of the player's title row does what a titlebar does.
struct MacTitleRow: ViewModifier {
    /// The room at either end of controls in the middle of the row, which are
    /// not a place to drag the window by.
    var taken: (leading: CGFloat, trailing: CGFloat)?

    private struct Free: Shape {
        let taken: (leading: CGFloat, trailing: CGFloat)?
        func path(in rect: CGRect) -> Path {
            guard let taken else { return Path(rect) }
            var path = Path(CGRect(x: rect.minX, y: rect.minY, width: taken.leading, height: rect.height))
            path.addRect(CGRect(x: rect.maxX - taken.trailing, y: rect.minY, width: taken.trailing, height: rect.height))
            return path
        }
    }

    func body(content: Content) -> some View {
        content.background {
            Color.clear
                .contentShape(Free(taken: taken))
                .gesture(WindowDragGesture())
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    let window = MacFullScreenButton.playerWindow
                    switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                    case "None": break
                    case "Minimize": window?.performMiniaturize(nil)
                    default: window?.performZoom(nil)
                    }
                })
        }
    }
}

// MARK: - The pieces of the player

/// The player's backdrop, cut to the outline on its way to the pill.
struct MacPlayerShell: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(Cut(progress: MacPlayerMorph.shared.progress))
    }

    private struct Cut: ViewModifier, Animatable {
        var progress: CGFloat
        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        func body(content: Content) -> some View {
            let morph = MacPlayerMorph.shared
            let resting = progress <= 0
            content
                .clipShape(Outline(
                    rect: resting ? nil : morph.outline(at: progress),
                    radius: MacPlayerMorph.mix(morph.trip.corner, morph.trip.pill.height / 2, MacPlayerMorph.ease(progress))
                ))
                .opacity(morph.ready ? 1 - MacPlayerMorph.ease((progress - 0.6) / 0.38) : 0)
                .background {
                    // The library under it comes up out of the dark.
                    Color.black.opacity(morph.ready ? 0.4 * (1 - min(max(progress, 0), 1)) : 0)
                }
        }
    }

    private struct Outline: Shape {
        let rect: CGRect?
        let radius: CGFloat
        func path(in whole: CGRect) -> Path {
            guard let rect else { return Path(whole) }
            return Path(roundedRect: rect, cornerRadius: min(radius, rect.height / 2), style: .continuous)
        }
    }
}

/// Everything on the player but the backdrop and the cover: it goes down with
/// the player and is gone well before the pill.
struct MacPlayerChrome: ViewModifier {
    func body(content: Content) -> some View {
        content.modifier(Fade(progress: MacPlayerMorph.shared.progress))
    }

    private struct Fade: ViewModifier, Animatable {
        var progress: CGFloat
        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        func body(content: Content) -> some View {
            content
                .opacity(1 - MacPlayerMorph.ease(progress / 0.42))
                .offset(y: max(progress, 0) * MacPlayerMorph.shared.trip.pill.minY)
        }
    }
}

/// The cover, or the video in its place, on its way to the thumbnail.
struct MacArtFlight: ViewModifier {
    /// The picture's size, centred in the view.
    let size: CGSize
    /// How large it is drawn at rest: a paused cover is drawn smaller.
    let drawn: CGFloat

    func body(content: Content) -> some View {
        content
            .modifier(Flight(progress: MacPlayerMorph.shared.progress, size: size, drawn: drawn))
            .background {
                MacMorphMarker(place: .art).frame(width: size.width, height: size.height)
            }
    }

    private struct Flight: ViewModifier, Animatable {
        var progress: CGFloat
        let size: CGSize
        let drawn: CGFloat
        var animatableData: CGFloat {
            get { progress }
            set { progress = newValue }
        }

        func body(content: Content) -> some View {
            let morph = MacPlayerMorph.shared
            let place = progress > 0 ? morph.cover(at: progress) : nil
            let near = place?.near ?? 0
            let side = morph.trip.thumbnail?.width ?? 40
            let scale = MacPlayerMorph.mix(1, side / max(min(size.width, size.height) * drawn, 1), near)
            let width = MacPlayerMorph.mix(size.width * drawn, side, near)
            let height = MacPlayerMorph.mix(size.height * drawn, side, near)
            let art = morph.trip.art ?? .zero
            // At rest the cut is far outside, so shadows and controls are whole.
            let slack: CGFloat = place == nil ? 4000 : 0
            content
                .mask {
                    RoundedRectangle(cornerRadius: place == nil ? 0 : MacPlayerMorph.mix(12 * drawn, 8, near) / scale, style: .continuous)
                        .frame(width: width / scale + slack, height: height / scale + slack)
                }
                .scaleEffect(scale)
                .offset(x: place.map { $0.centre.x - art.midX } ?? 0, y: place.map { $0.centre.y - art.midY } ?? 0)
                .shadow(color: .black.opacity(place == nil ? 0 : 0.35 * (1 - near)), radius: 20, y: 10)
                .opacity(opacity(morph))
        }

        private func opacity(_ morph: MacPlayerMorph) -> Double {
            guard morph.ready, !morph.landed else { return 0 }
            // No thumbnail to land on: it leaves with the controls.
            return morph.trip.thumbnail == nil ? 1 - MacPlayerMorph.ease(progress / 0.42) : 1
        }
    }
}

/// Marks where something rests, for [MacPlayerMorph].
struct MacMorphMarker: NSViewRepresentable {
    let place: MacPlayerMorph.Place

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.place = place
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) {}

    final class MarkerView: NSView {
        var place = MacPlayerMorph.Place.pill
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { MacPlayerMorph.shared.register(self) }
        }
    }
}

/// The player over the whole window. Outside the split view, so neither the
/// sidebar nor the window's toolbar is part of it.
struct MacPlayerHost: View {
    @Environment(AppModel.self) private var appModel
    private var morph: MacPlayerMorph { .shared }

    var body: some View {
        ZStack {
            if morph.mounted {
                NowPlayingView()
                    .allowsHitTesting(!morph.leaving)
                    .accessibilityHidden(morph.leaving)
            }
        }
        .onChange(of: appModel.nowPlayingPresented, initial: true) { _, presented in
            if presented { morph.present() } else { morph.dismiss() }
        }
    }
}

/// A two-finger swipe down on the player, which a drag does not see.
struct MacPlayerSwipe: NSViewRepresentable {
    /// Whether a swipe that starts here, from the window's top left, is the
    /// player's and not a list's.
    let takes: (CGPoint, CGSize) -> Bool
    let close: () -> Void

    func makeNSView(context: Context) -> SwipeView { SwipeView() }
    func updateNSView(_ view: SwipeView, context: Context) {
        view.takes = takes
        view.close = close
    }
    static func dismantleNSView(_ view: SwipeView, coordinator: ()) { view.stop() }

    final class SwipeView: NSView {
        var takes: (CGPoint, CGSize) -> Bool = { _, _ in false }
        var close: () -> Void = {}
        private var monitor: Any?
        private enum Phase { case idle, deciding, pulling, ignoring }
        private var phase = Phase.idle
        private var down: CGFloat = 0, across: CGFloat = 0
        private var speed: CGFloat = 0
        private var last: TimeInterval = 0

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) == true ? nil : event }
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard event.window === window, let content = window?.contentView, event.hasPreciseScrollingDeltas else { return false }
            if event.phase == .began || event.phase == .mayBegin {
                let point = event.locationInWindow, size = content.bounds.size
                phase = takes(CGPoint(x: point.x, y: size.height - point.y), size) ? .deciding : .ignoring
                down = 0
                across = 0
                speed = 0
                last = event.timestamp
            }
            guard phase == .deciding || phase == .pulling else { return false }
            // The fingers' own direction, whichever way scrolling is set.
            let step = event.isDirectionInvertedFromDevice ? event.scrollingDeltaY : -event.scrollingDeltaY
            down += step
            across += abs(event.scrollingDeltaX)
            let dt = max(event.timestamp - last, 0.004)
            if event.phase == .changed { speed = speed * 0.6 + step / dt * 0.4 }
            last = event.timestamp
            if phase == .deciding, abs(down) + across > 6 {
                phase = down > across && MacPlayerMorph.shared.beginPull() ? .pulling : .ignoring
            }
            // While it may still be a pull, the page under it is not to move.
            guard phase == .pulling else { return phase == .deciding && down > 0 }
            MacPlayerMorph.shared.pull(down * 1.4)
            if event.phase == .ended || event.phase == .cancelled {
                phase = .idle
                if MacPlayerMorph.shared.endPull(speed: event.phase == .ended ? speed : 0) { close() }
            }
            return true
        }
    }
}
#endif

import SwiftUI

extension View {
    /// Part of the player that leaves with it, on the Mac.
    func playerChrome() -> some View {
        #if os(macOS)
        modifier(MacPlayerChrome())
        #else
        self
        #endif
    }

    /// The cover's place, from which it leaves for the pill on the Mac.
    func artFlight(size: CGSize, drawn: CGFloat) -> some View {
        #if os(macOS)
        modifier(MacArtFlight(size: size, drawn: drawn))
        #else
        self
        #endif
    }
}
