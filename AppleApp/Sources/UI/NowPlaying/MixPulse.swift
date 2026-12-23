import SwiftUI
import BitChordShared

/// One beat clock for everything that pulses with an Automix blend — the
/// seek bar's fill and the "Mixing" label — so the two can never drift out of
/// step with each other. Upstream `MixPulse` in `ThinSlider.kt`.
///
/// Only `blending`, `labelShown` and `clockRunning` are observed: they change
/// once per blend, so reading them in a body recomposes on those edges only.
/// Everything per-frame — phase, level, cover, depth — is read inside
/// `TimelineView` content, where a change costs a redraw of that small view
/// rather than a recomposition of the player.
@MainActor
@Observable
final class MixPulse {
    /// A blend is running right now.
    private(set) var blending = false
    /// The "Mixing" label is composed: from the blend's start until its cover
    /// has faded back out.
    private(set) var labelShown = false
    /// The frame clock ticks: while a blend runs, or a cover/depth fade is
    /// still playing out. Nothing ticks when idle.
    private(set) var clockRunning = false

    // Per-frame state, read only inside TimelineView content.
    @ObservationIgnored private(set) var phase = 0.0
    @ObservationIgnored private(set) var level = 0.0
    @ObservationIgnored private(set) var cover = 0.0
    @ObservationIgnored private(set) var depth = 0.0

    @ObservationIgnored private var locked = false
    @ObservationIgnored private var lastFrameAt: Date?
    @ObservationIgnored private var beat: MixBeat?

    // Cover and depth ride tweens evaluated per frame from their start stamps,
    // on absolute time — a paused clock never leaves them stale.
    @ObservationIgnored private var coverFrom = 0.0
    @ObservationIgnored private var coverTarget = 0.0
    @ObservationIgnored private var coverStartedAt = Date.distantPast
    @ObservationIgnored private var depthFrom = 0.0
    @ObservationIgnored private var depthTarget = 0.0
    @ObservationIgnored private var depthStartedAt = Date.distantPast

    /// How long the fill takes to glide out to full width, and back, around a blend.
    private static let coverSeconds = 0.7
    /// How long the beat pulse takes to swell in as a blend starts and settle as it ends.
    private static let depthSeconds = 0.9
    /// Opacity between beats, as a share of the fill's own: low enough to read, never gone.
    private static let pulseRest = 0.1
    /// Share of the remaining phase error corrected each frame; small enough to be invisible.
    private static let phasePull = 0.06
    /// Breathing period when neither track's tempo is known.
    private static let breathSeconds = 1.8
    /// A dropped frame or a backgrounded app must not fling the phase forward.
    private static let maxFrameStep = 0.1
    /// The engine is polled at most this often; between polls the reading is
    /// extrapolated from its own timestamp.
    private static let pollInterval = 0.125

    // MARK: Driving

    /// Takes over the clock on every change of the blend or transport state.
    /// Called from `MixPulseScope`'s task; a new call cancels the previous one,
    /// and every tween restarts from its current interpolated value, so a
    /// restart never jumps.
    func drive(controller: PlaybackController, blending nowBlending: Bool, playing: Bool, reduceMotion: Bool) async {
        let now = Date()
        if nowBlending != blending {
            blending = nowBlending
            if nowBlending {
                labelShown = true
                locked = false
            }
        }
        tweenCover(to: nowBlending ? 1 : 0, now: now)
        tweenDepth(to: nowBlending && playing && !reduceMotion ? 1 : 0, now: now)
        updateClock(now: now, blending: nowBlending, playing: playing, reduceMotion: reduceMotion)
        guard nowBlending || clockRunning else { return }

        var lastPlaying = playing
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .milliseconds(Int(Self.pollInterval * 1000)))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let now = Date()
            // The engine's reading, at most ~8 times a second. Nil means no
            // blend is running (or none has been published yet): the clock
            // breathes instead of locking.
            beat = controller.mixBeat()
            let playingNow = beat?.playing ?? controller.isPlaying
            if playingNow != lastPlaying {
                lastPlaying = playingNow
                tweenDepth(to: nowBlending && playingNow && !reduceMotion ? 1 : 0, now: now)
            }
            updateClock(now: now, blending: nowBlending, playing: playingNow, reduceMotion: reduceMotion)
            if !nowBlending && !clockRunning {
                // The fade-out has played out: let go of the last frame.
                labelShown = false
                return
            }
        }
    }

    // MARK: Per-frame reading

    /// Advances the clock to `now`. Called from `TimelineView` content — the
    /// first caller in a frame does the work; later callers see a zero step,
    /// so the bar and the label stay on the same beat.
    func advance(to now: Date, reduceMotion: Bool) {
        guard clockRunning else { return }
        cover = coverValue(at: now)
        depth = depthValue(at: now)
        // Reduce Motion keeps the cover — the bar still fills and the label
        // still shows — but holds them steady instead of pulsing.
        guard !reduceMotion else {
            lastFrameAt = now
            return
        }
        let dt = min(max(now.timeIntervalSince(lastFrameAt ?? now), 0), Self.maxFrameStep)
        lastFrameAt = now
        if let beat, let beatSeconds = beat.beatSeconds, beatSeconds > 0 {
            phase += dt / beatSeconds
            // Where the engine's anchor says the beat is now, extrapolated
            // from the reading's own timestamp.
            let anchor = (beat.sinceBeat + now.timeIntervalSince(beat.readAt)) / beatSeconds
            let target = anchor - anchor.rounded(.down)
            // Shortest way round the circle to where the beat should be. The
            // very first lock snaps — nothing is showing yet — and every one
            // after only leans.
            let error = ((target - phase) + 1.5).truncatingRemainder(dividingBy: 1) - 0.5
            phase += locked ? error * Self.phasePull : error
            locked = true
        } else {
            // No tempo known, or the blend just ended: a slow breath from
            // wherever the phase already is, which the depth fade then takes
            // away.
            phase += dt / Self.breathSeconds
            if beat != nil { locked = false }
        }
        phase -= phase.rounded(.down)
        level = Self.beatShape(phase)
    }

    /// `fullAlpha` as the pulse modulates it: `fullAlpha` on the beat,
    /// `restShare` of it at the half-beat, and `fullAlpha` throughout
    /// whenever the pulse is faded out or switched off. Read after
    /// `advance(to:)` in the same frame.
    func alpha(_ fullAlpha: Double, restShare: Double = MixPulse.pulseRest) -> Double {
        let rest = fullAlpha * restShare
        let pulsed = rest + (fullAlpha - rest) * level
        return fullAlpha + (pulsed - fullAlpha) * depth
    }

    /// The pulse's brightness through one beat, 0...1: a raised cosine
    /// squared, peaking on the beat and easing to nothing at the half-beat.
    /// Smooth in value and slope everywhere, so there is no edge in it for
    /// the eye to catch — a breath on each beat rather than a flash.
    private static func beatShape(_ phase: Double) -> Double {
        let c = 0.5 + 0.5 * cos(2 * .pi * phase)
        return c * c
    }

    // MARK: Tweens

    private func tweenCover(to target: Double, now: Date) {
        guard target != coverTarget else { return }
        coverFrom = coverValue(at: now)
        coverTarget = target
        coverStartedAt = now
    }

    private func tweenDepth(to target: Double, now: Date) {
        guard target != depthTarget else { return }
        depthFrom = depthValue(at: now)
        depthTarget = target
        depthStartedAt = now
    }

    private func coverValue(at now: Date) -> Double {
        tweenValue(from: coverFrom, to: coverTarget, startedAt: coverStartedAt, seconds: Self.coverSeconds, now: now)
    }

    private func depthValue(at now: Date) -> Double {
        tweenValue(from: depthFrom, to: depthTarget, startedAt: depthStartedAt, seconds: Self.depthSeconds, now: now)
    }

    /// Ease-in-out on the same curve upstream uses (FastOutSlowIn), evaluated
    /// on absolute time so any reader sees the same value.
    private func tweenValue(from: Double, to: Double, startedAt: Date, seconds: Double, now: Date) -> Double {
        guard to != from else { return to }
        let t = min(max(now.timeIntervalSince(startedAt) / seconds, 0), 1)
        // Exact ends, so a finished tween compares equal to its target.
        if t <= 0 { return from }
        if t >= 1 { return to }
        return from + (to - from) * Self.fastOutSlowIn(t)
    }

    /// Cubic bezier (0.4, 0, 0.2, 1) — Compose's FastOutSlowInEasing.
    private static func fastOutSlowIn(_ t: Double) -> Double {
        // Solve x(s) = t for s, then answer y(s).
        let x1 = 0.4, y1 = 0.0, x2 = 0.2, y2 = 1.0
        var s = t
        for _ in 0..<8 {
            let x = 3 * (1 - s) * (1 - s) * s * x1 + 3 * (1 - s) * s * s * x2 + s * s * s
            let slope = 3 * (1 - s) * (1 - s) * x1 + 6 * (1 - s) * s * (x2 - x1) + 3 * s * s * (1 - x2)
            guard abs(slope) > 1e-6 else { break }
            s -= (x - t) / slope
            s = min(max(s, 0), 1)
        }
        return 3 * (1 - s) * (1 - s) * s * y1 + 3 * (1 - s) * s * s * y2 + s * s * s
    }

    /// The clock ticks while a blend is playing (pulse or breath), or while a
    /// cover/depth fade is still in flight. When it stops, the tweens are
    /// snapped to their targets so a paused TimelineView never reads a stale
    /// mid-fade value.
    private func updateClock(now: Date, blending: Bool, playing: Bool, reduceMotion: Bool) {
        let coverInFlight = now.timeIntervalSince(coverStartedAt) < Self.coverSeconds && coverValue(at: now) != coverTarget
        let depthInFlight = now.timeIntervalSince(depthStartedAt) < Self.depthSeconds && depthValue(at: now) != depthTarget
        let running = coverInFlight || depthInFlight || (blending && playing && !reduceMotion)
        if running != clockRunning {
            clockRunning = running
            if !running {
                cover = coverTarget
                depth = depthTarget
                lastFrameAt = nil
            }
        }
    }
}

/// Owns one `MixPulse` for a subtree and drives it from the controller, so
/// the bar and the label inside the subtree share one clock. Upstream
/// `rememberMixPulse`.
struct MixPulseScope<Content: View>: View {
    @State private var pulse = MixPulse()
    @Environment(PlaybackController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let content: (MixPulse) -> Content

    var body: some View {
        content(pulse)
            .task(id: DriveKey(blending: controller.smartMixInProgress, playing: controller.isPlaying)) {
                await pulse.drive(
                    controller: controller,
                    blending: controller.smartMixInProgress,
                    playing: controller.isPlaying,
                    reduceMotion: reduceMotion || PlatformSettings.shared.getBoolean(key: "reduce_animation", default: false)
                )
            }
    }
}

private struct DriveKey: Hashable {
    var blending: Bool
    var playing: Bool
}
