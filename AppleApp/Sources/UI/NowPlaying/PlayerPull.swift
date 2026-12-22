#if os(iOS)
import SwiftUI
import UIKit

/// Pulling the player down by hand.
///
/// The system's own pull shrinks a stand-in of the whole player, cover and
/// all, back into the pill. This one lets the player slide away under the
/// finger while the cover leaves it for the mini player's thumbnail, so the
/// same picture is under the finger at the top and in the pill at the bottom.
/// Everything on screen is a function of one number, `progress`, whether a
/// finger or the spring after it is changing it.
///
/// Where the cover has nowhere to go (video, reduced motion, no pill), the
/// recognizer does not begin and the system's pull takes over as before.
@MainActor
final class PlayerPull: NSObject, UIGestureRecognizerDelegate {
    private weak var player: UIViewController?
    private let close: () -> Void

    /// 0 open, 1 in the mini player.
    private var progress: CGFloat = 0
    /// Per second.
    private var speed: CGFloat = 0
    private var target: CGFloat = 0
    private var caught: CGFloat = 0
    private var link: CADisplayLink?
    private var closing = false
    /// The picture of the player that finishes the way down in its place.
    private var standIn: UIView?
    private var active = false

    init(player: UIViewController, close: @escaping () -> Void) {
        self.player = player
        self.close = close
        super.init()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        player.view.addGestureRecognizer(pan)
    }

    // MARK: The finger

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard !closing, let player, let root = player.viewIfLoaded, let window = root.window,
              let pan = recognizer as? UIPanGestureRecognizer else { return false }
        let velocity = pan.velocity(in: window)
        guard velocity.y > 0, velocity.y > abs(velocity.x) * 1.2 else { return false }
        if active { return true }
        // Something is over the player, or the page under it is not on screen.
        guard player.presentedViewController == nil,
              player.presentingViewController?.viewIfLoaded?.window != nil else { return false }
        let start = pan.location(in: root)
        guard listsAreAtTop(under: root.hitTest(start, with: nil), below: root) else { return false }
        return ArtworkDock.shared.canPull(from: root)
    }

    /// A list keeps the drag until it is at its top, and while a row is being moved.
    private func listsAreAtTop(under view: UIView?, below root: UIView) -> Bool {
        var next = view
        while let view = next, view !== root {
            if let list = view as? UIScrollView, list.isScrollEnabled {
                if list.contentOffset.y > -list.adjustedContentInset.top + 1 { return false }
                if let rows = list as? UICollectionView, rows.hasActiveDrag || rows.isEditing { return false }
            }
            next = view.superview
        }
        return true
    }

    /// The system's pull, and a list's scrolling, wait to hear that this is
    /// not a pull. It is known on the first movement.
    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        guard let pan = other as? UIPanGestureRecognizer, !(pan is UIScreenEdgePanGestureRecognizer) else { return false }
        if pan.view is UIScrollView { return true }
        guard let root = player?.viewIfLoaded, let view = pan.view else { return false }
        return root === view || root.isDescendant(of: view)
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let root = player?.viewIfLoaded, let window = root.window, !closing else { return }
        let travel = max(window.bounds.height, 1)
        switch pan.state {
        case .began:
            stop()
            if !active {
                guard ArtworkDock.shared.beginPull(from: root) else { return }
                active = true
                root.clipsToBounds = true
                root.layer.cornerCurve = .continuous
            }
            pan.setTranslation(.zero, in: window)
            caught = progress
        case .changed:
            guard active else { return }
            progress = min(max(caught + pan.translation(in: window).y / travel, 0), 1)
            draw()
        case .ended, .cancelled, .failed:
            guard active else { return }
            let flick = pan.velocity(in: window).y
            let closes = pan.state == .ended && (abs(flick) > 450 ? flick > 0 : progress > 0.25)
            if closes { leave(root, in: window) }
            settle(to: closes ? 1 : 0, speed: flick / travel)
        default: break
        }
    }

    // MARK: After the finger

    /// The system keeps the pill hidden for as long as the player is up, so the
    /// cover would land on nothing. The player goes as soon as it is let go,
    /// and a picture of it slides the rest of the way.
    private func leave(_ root: UIView, in window: UIWindow) {
        if let picture = root.snapshotView(afterScreenUpdates: false) {
            picture.isUserInteractionEnabled = false
            picture.clipsToBounds = true
            picture.layer.cornerCurve = .continuous
            picture.frame = window.bounds
            ArtworkDock.shared.insertUnderCover(picture, in: window)
            standIn = picture
        }
        root.isHidden = true
        draw(on: standIn, in: window)
        close()
    }

    private func settle(to end: CGFloat, speed: CGFloat) {
        target = end
        closing = end == 1
        // A hard throw would cross what is left in a frame or two.
        let left = abs(end - progress)
        self.speed = min(max(speed, -left / 0.12), left / 0.12)
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }

    /// A critically damped spring, solved rather than summed, so a dropped
    /// frame does not change where it goes.
    @objc private func step(_ link: CADisplayLink) {
        let dt = CGFloat(min(link.targetTimestamp - link.timestamp, 1.0 / 30))
        let rate: CGFloat = 15
        let away = progress - target
        let push = speed + rate * away
        let decay = exp(-rate * dt)
        progress = min(max(target + (away + push * dt) * decay, 0), 1)
        speed = (speed - rate * push * dt) * decay
        if abs(progress - target) < 0.0008 {
            progress = target
            draw()
            finish()
        } else {
            draw()
        }
    }

    private func finish() {
        stop()
        active = false
        speed = 0
        if closing {
            standIn?.removeFromSuperview()
            standIn = nil
        } else {
            player?.viewIfLoaded?.transform = .identity
            player?.viewIfLoaded?.layer.cornerRadius = 0
        }
        ArtworkDock.shared.endPull()
    }

    // MARK: One frame

    private func draw() {
        let page = closing ? standIn : player?.viewIfLoaded
        draw(on: page, in: page?.window)
    }

    private func draw(on page: UIView?, in window: UIWindow?) {
        guard let page, let window else { return }
        let drop = progress * window.bounds.height
        page.transform = CGAffineTransform(translationX: 0, y: drop)
        page.layer.cornerRadius = 44 * min(progress / 0.06, 1)
        // Whole while it is still a page being pulled; gone before the pill.
        page.alpha = 1 - Self.ease((progress - 0.3) / 0.55)
        ArtworkDock.shared.pull(to: progress, drop: drop)
    }

    static func ease(_ value: CGFloat) -> CGFloat {
        let t = min(max(value, 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Leaves nothing in the air when the player goes some other way.
    func cancel() {
        guard active, !closing else { return }
        stop()
        active = false
        ArtworkDock.shared.endPull()
    }
}
#endif
