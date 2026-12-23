import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit

/// Carries the cover between the mini player and the full one.
///
/// The system's zoom morphs the pill into the player and cross-fades what is
/// inside, so the small cover and the large one are two pictures passing each
/// other. (Its alignment rectangle does not help: a source inside the tab
/// bar's glass accessory resolves to the whole capsule.) This leaves the morph
/// alone and moves one cover over it from the thumbnail to the large cover's
/// place and back, with both resting copies hidden while it travels.
@MainActor
@Observable
final class ArtworkDock {
    static let shared = ArtworkDock()

    typealias Place = ArtworkDockPlace

    /// The travelling cover is on screen, so the resting ones are not.
    private(set) var inFlight = false

    @ObservationIgnored private var markers: [Place: [WeakMarker]] = [:]
    @ObservationIgnored private var traveller: Traveller?
    @ObservationIgnored private var animators: [UIViewPropertyAnimator] = []

    private struct WeakMarker { weak var view: ArtworkDockMarker.MarkerView? }

    fileprivate func register(_ view: ArtworkDockMarker.MarkerView) {
        var known = (markers[view.place] ?? []).filter { $0.view != nil && $0.view !== view }
        known.append(WeakMarker(view: view))
        markers[view.place] = known
    }

    /// The most recent marker on screen. The tab bar can keep both its inline
    /// and its expanded pill alive, so there may be more than one.
    private func marker(_ place: Place) -> ArtworkDockMarker.MarkerView? {
        (markers[place] ?? []).reversed().lazy.compactMap(\.view).first { view in
            guard let window = view.window, view.bounds.width > 1 else { return false }
            return window.bounds.intersects(view.convert(view.bounds, to: window))
        }
    }

    private var allowed: Bool {
        !UIAccessibility.isReduceMotionEnabled
            && !PlatformSettings.shared.getBoolean(key: "reduce_animation", default: false)
            && !VideoPlayback.shared.presents
    }

    /// The player is on its way in: thumbnail to large cover.
    fileprivate func open(into root: UIView) {
        guard allowed, let pill = marker(.pill), let window = pill.window, let image = pill.picture else { return }
        let start = pill.convert(pill.bounds, to: window)
        let cover = place(image, at: start, radius: pill.radius, in: window)
        inFlight = true
        // The player has no layout until the presentation has added it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.traveller === cover else { return }
            root.layoutIfNeeded()
            guard let player = self.marker(.player), player.isDescendant(of: root) else { return self.land() }
            if let better = player.picture { cover.picture.image = better }
            self.fly(cover, to: player.convert(player.bounds, to: root), radius: player.radius, opening: true)
        }
    }

    /// The player is on its way out: large cover to thumbnail.
    fileprivate func close(from root: UIView) {
        guard allowed, let pill = marker(.pill), let player = marker(.player), player.isDescendant(of: root),
              let window = pill.window, let image = player.picture ?? pill.picture else { return }
        let start = player.convert(player.bounds, to: window)
        let end = pill.convert(pill.bounds, to: window)
        let cover = place(image, at: start, radius: player.radius, in: window)
        inFlight = true
        fly(cover, to: end, radius: pill.radius, opening: false)
    }

    // MARK: Following a pull

    private struct Trip { let start: CGRect, end: CGRect, startRadius: CGFloat, endRadius: CGFloat }
    @ObservationIgnored private var trip: Trip?

    func canPull(from root: UIView) -> Bool {
        guard allowed, traveller == nil, marker(.pill) != nil, let player = marker(.player) else { return false }
        return player.isDescendant(of: root) && player.picture != nil
    }

    /// Lifts the cover off the player, ready to be placed by [pull].
    func beginPull(from root: UIView) -> Bool {
        guard canPull(from: root), let pill = marker(.pill), let player = marker(.player),
              let window = root.window, let image = player.picture else { return false }
        let start = player.convert(player.bounds, to: window)
        let cover = place(image, at: start, radius: player.radius, in: window)
        // The full-bleed cover melts into the backdrop at its foot, and into
        // the blur behind the status bar at its head.
        if player.radius == 0 {
            cover.melt = 1
            cover.settle(at: start, radius: 0)
        }
        trip = Trip(start: start, end: pill.convert(pill.bounds, to: window),
                    startRadius: player.radius, endRadius: pill.radius)
        inFlight = true
        return true
    }

    /// Leaves with the player under the finger and arrives at the thumbnail:
    /// the player's `drop` counts for less, and the thumbnail for more, the
    /// further the pull has gone.
    func pull(to progress: CGFloat, drop: CGFloat) {
        guard let trip, let cover = traveller else { return }
        let near = PlayerPull.ease(progress)
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * near }
        let size = CGSize(width: mix(trip.start.width, trip.end.width), height: mix(trip.start.height, trip.end.height))
        let y = min(mix(trip.start.minY + drop, trip.end.minY), max(trip.start.minY, trip.end.minY))
        cover.frame.origin.x = mix(trip.start.midX, trip.end.midX)
        // A square-cornered cover rounds off as soon as it leaves the edges.
        let round = trip.startRadius == 0 ? 16 * min(progress / 0.12, 1) : trip.startRadius
        if cover.melt != nil { cover.melt = 1 - PlayerPull.ease(progress / 0.3) }
        cover.settle(at: CGRect(origin: CGPoint(x: 0, y: y), size: size), radius: mix(round, trip.endRadius))
    }

    func insertUnderCover(_ view: UIView, in window: UIWindow) {
        if let traveller, traveller.window === window {
            window.insertSubview(view, belowSubview: traveller)
        } else {
            window.addSubview(view)
        }
    }

    func endPull() {
        // A new flight may have taken over from this one.
        if trip != nil { land() }
    }

    /// The moving cover. Sideways travel belongs to the outer view and the rest
    /// to the picture in it, so the two can run on different curves.
    private final class Traveller: UIView {
        let picture = UIImageView()
        /// How far the head and foot have dissolved, for a cover that does.
        var melt: CGFloat?
        private lazy var ends: CAGradientLayer = {
            let layer = CAGradientLayer()
            layer.locations = [0, 0.1, 0.58, 1]
            return layer
        }()

        init(_ image: UIImage, at frame: CGRect, radius: CGFloat, in window: UIWindow) {
            super.init(frame: CGRect(x: frame.midX, y: 0, width: 0, height: window.bounds.height))
            isUserInteractionEnabled = false
            picture.image = image
            picture.contentMode = .scaleAspectFill
            picture.clipsToBounds = true
            picture.layer.cornerCurve = .continuous
            addSubview(picture)
            settle(at: frame, radius: radius)
            window.addSubview(self)
        }

        required init?(coder: NSCoder) { nil }

        /// Everything but the sideways position.
        func settle(at frame: CGRect, radius: CGFloat) {
            picture.frame = CGRect(x: -frame.width / 2, y: frame.minY, width: frame.width, height: frame.height)
            picture.layer.cornerRadius = radius
            guard let melt else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let solid = UIColor.black.cgColor, open = UIColor.black.withAlphaComponent(1 - melt).cgColor
            ends.colors = [open, solid, solid, open]
            ends.frame = picture.bounds
            picture.layer.mask = melt > 0 ? ends : nil
            CATransaction.commit()
        }
    }

    private func place(_ image: UIImage, at frame: CGRect, radius: CGFloat, in window: UIWindow) -> Traveller {
        land()
        let cover = Traveller(image, at: frame, radius: radius, in: window)
        traveller = cover
        return cover
    }

    private func fly(_ cover: Traveller, to frame: CGRect, radius: CGFloat, opening: Bool) {
        let main = UIViewPropertyAnimator(duration: 0.42, dampingRatio: 0.92) {
            cover.settle(at: frame, radius: radius)
        }
        // The morphing player stays centred while it is narrow. Moving sideways
        // only near the pill keeps the cover inside it.
        let near = CGPoint(x: 0.65, y: 0), far = CGPoint(x: 0.75, y: 1)
        let sideways = UIViewPropertyAnimator(
            duration: 0.34,
            controlPoint1: opening ? CGPoint(x: 0.1, y: 0.7) : near,
            controlPoint2: opening ? CGPoint(x: 0.3, y: 1) : far
        ) {
            cover.frame.origin.x = frame.midX
        }
        // Hand over to the resting cover: a cut if they match, but the large
        // one may be a moving canvas, and it dissolves into the backdrop at its
        // foot. Opening starts that before the spring's last few points settle.
        let handOver = { [weak self] in
            guard let self, self.traveller === cover else { return }
            self.traveller = nil
            self.inFlight = false
            UIView.animate(withDuration: 0.2, delay: 0, options: .curveEaseOut) { cover.alpha = 0 } completion: { _ in
                cover.removeFromSuperview()
            }
        }
        if opening {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: handOver)
        } else {
            main.addCompletion { _ in handOver() }
        }
        animators = [main, sideways]
        animators.forEach { $0.startAnimation() }
    }

    /// Ends whatever is in the air, leaving the resting covers visible.
    fileprivate func land() {
        animators.filter { $0.state == .active }.forEach { $0.stopAnimation(true) }
        animators = []
        trip = nil
        traveller?.removeFromSuperview()
        traveller = nil
        if inFlight { inFlight = false }
    }
}

/// Marks where a cover rests, for [ArtworkDock].
struct ArtworkDockMarker: UIViewRepresentable {
    let place: ArtworkDock.Place
    let entry: QueueEntry?
    /// The side the cover is drawn at, which is the size it is cached under.
    let side: CGFloat
    let radius: CGFloat

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.isUserInteractionEnabled = false
        view.place = place
        return view
    }

    func updateUIView(_ view: MarkerView, context: Context) {
        view.entry = entry
        view.side = side
        view.radius = radius
    }

    final class MarkerView: UIView {
        var place = ArtworkDock.Place.player
        var entry: QueueEntry?
        var side: CGFloat = 0
        var radius: CGFloat = 0

        /// The cover as it is on screen, if it is in memory.
        var picture: UIImage? {
            if let data = entry?.artworkData { return UIImage(data: data) }
            guard let url = entry?.thumbnailUrl else { return nil }
            return ArtworkCache.shared.get(DissolvingArtwork.sizedURL(url, side: side))
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { ArtworkDock.shared.register(self) }
        }
    }
}

/// Placed inside the presented player: starts the cover's flight when the
/// presentation begins and when it ends.
struct ArtworkDockObserver: UIViewControllerRepresentable {
    /// Takes the player away at once, with nothing left to animate.
    let close: () -> Void

    func makeUIViewController(context: Context) -> Observer {
        let observer = Observer()
        observer.close = close
        return observer
    }

    func updateUIViewController(_ controller: Observer, context: Context) { controller.close = close }

    final class Observer: UIViewController {
        var close: () -> Void = {}
        private var pull: PlayerPull?

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        private var presented: UIViewController {
            var top: UIViewController = self
            while let parent = top.parent { top = parent }
            return top
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            let top = presented
            // `animated` is false here even when the presentation is animated.
            guard top !== self, top.isBeingPresented, top.transitionCoordinator?.isAnimated == true, let root = top.viewIfLoaded else { return }
            ArtworkDock.shared.open(into: root)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            let top = presented
            guard pull == nil, top !== self, top.presentingViewController != nil else { return }
            pull = PlayerPull(player: top) { [weak self] in self?.close() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let top = presented
            if top.isBeingDismissed, animated { pull?.cancel() }
            guard animated, top.isBeingDismissed, let root = top.viewIfLoaded else { return }
            // In the system's own pull, the player on screen is a stand-in for
            // it, and the real one, with the cover in it, reports the place
            // it had before the pull. There is nowhere right to start from, so
            // the cover stays in the stand-in and goes home with it.
            guard top.transitionCoordinator?.initiallyInteractive != true else { return ArtworkDock.shared.land() }
            ArtworkDock.shared.close(from: root)
        }
    }
}
#endif

extension View {
    /// Marks a cover as the one the mini player's thumbnail grows into, and
    /// hides it while the travelling cover stands in for it.
    func artworkDockRest(
        _ place: ArtworkDockPlace = .player, entry: QueueEntry?, side: CGFloat, radius: CGFloat
    ) -> some View {
        modifier(ArtworkDockRest(place: place, entry: entry, side: side, radius: radius))
    }
}

enum ArtworkDockPlace { case pill, player }

private struct ArtworkDockRest: ViewModifier {
    let place: ArtworkDockPlace
    let entry: QueueEntry?
    let side: CGFloat
    let radius: CGFloat

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .opacity(ArtworkDock.shared.inFlight ? 0 : 1)
            .background(ArtworkDockMarker(place: place, entry: entry, side: side, radius: radius))
        #else
        if place == .pill {
            content
                .opacity(MacPlayerMorph.shared.carriesCover ? 0 : 1)
                .background { MacMorphMarker(place: .thumbnail) }
        } else {
            content
        }
        #endif
    }
}
