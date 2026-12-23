import Foundation

/// The artwork blend's progress logic, kept pure (Foundation only) so a check
/// script can drive it without the app.
///
/// The engine fires its handoff callback when the fade *starts* — the
/// incoming track's first note — and the fade then runs for the plan's fade
/// length. The session's playhead follows the incoming track from that moment
/// (native-core `publish_audible_position` switches to the incoming voice at
/// the handoff), so the blend's progress reads off the incoming timeline:
///
///     progress = (position − cue) / (fade × rate)
///
/// `cue` is where the incoming was cued (the plan's mix-in point) and `rate`
/// the tempo the blend holds (the plan's stretch × the listener's speed); the
/// fade itself lasts `fade` real seconds, so the incoming's timeline advances
/// `fade × rate` across it. A pause freezes the playhead and with it the
/// progress. A seek makes the engine bail the blend outright (native-core
/// `Command::Seek` calls `bail()` while a transition is in flight), which
/// ``sample(position:at:mixing:)`` detects as a playhead discontinuity so the
/// artwork can settle on the cover that is actually playing.
struct ArtworkBlendMachine {
    /// Captured from the armed plan, before the handoff consumes it.
    private(set) var fadeSeconds: Double?
    private(set) var startPosition: Double?
    private(set) var rate: Double = 1
    private(set) var cancelled = false

    private var sawOnEnvelopeSample = false
    private var lastPosition: Double?
    private var lastSampledAt: Date?

    /// How far a playhead sample may sit outside the expected envelope before
    /// it counts as a seek rather than clock noise.
    static let envelopeTolerance = 0.5
    /// A sample may advance at most `rate × this` per real second, plus the
    /// tolerance, before it counts as a jump.
    static let maxAdvanceFactor = 1.3

    /// Anchors the blend. Called while the plan is armed, which is before the
    /// handoff that starts the fade; a fade length of zero or less means the
    /// pair gets no blend and the artwork keeps its ordinary dissolve.
    mutating func planArrived(fadeSeconds: Double, cueSeconds: Double, rate: Double) {
        guard fadeSeconds.isFinite, fadeSeconds > 0 else { return }
        self.fadeSeconds = fadeSeconds
        self.startPosition = cueSeconds.isFinite ? max(0, cueSeconds) : 0
        self.rate = rate.isFinite && rate > 0 ? rate : 1
        cancelled = false
        sawOnEnvelopeSample = false
        lastPosition = nil
        lastSampledAt = nil
    }

    /// Drops every anchor: a manual selection, which stops the outgoing voice
    /// and clears the mix flag with it.
    mutating func reset() {
        fadeSeconds = nil
        startPosition = nil
        rate = 1
        cancelled = false
        sawOnEnvelopeSample = false
        lastPosition = nil
        lastSampledAt = nil
    }

    mutating func cancel() {
        cancelled = true
    }

    /// Whether a plan is anchored. Lets callers short-circuit before touching
    /// the playhead, so an idle player costs nothing per tick.
    var hasAnchors: Bool { fadeSeconds != nil }

    /// Whether a sample history is being kept. Once a blend is over the
    /// history is dropped, and callers can stop feeding samples entirely.
    var hasHistory: Bool { lastPosition != nil }

    /// The blend's progress, or nil when nothing should drive the artwork.
    /// Non-mutating: the caller reads it during a view render, so it must not
    /// carry state of its own.
    func progress(position: Double, mixing: Bool) -> Double? {
        guard mixing, !cancelled,
              let fade = fadeSeconds, fade > 0,
              let start = startPosition,
              position.isFinite
        else { return nil }
        return min(1, max(0, (position - start) / (fade * rate)))
    }

    /// Feeds a playhead sample. Returns true when the sample looks like a
    /// seek — the engine bails the blend on a seek, so the artwork should
    /// settle on the playing cover rather than keep mixing.
    ///
    /// The first engine sample after the handoff jumps from the session's
    /// reset playhead (zero) to the incoming's cue; that jump is expected and
    /// is not a seek. Samples before the blend is under way sit below the
    /// envelope and only clamp the progress to zero.
    mutating func sample(position: Double, at now: Date, mixing: Bool) -> Bool {
        guard mixing, !cancelled,
              let start = startPosition,
              let fade = fadeSeconds
        else {
            // Outside a blend no history is kept, so the handoff's own
            // playhead reset cannot read as a seek.
            lastPosition = nil
            lastSampledAt = nil
            sawOnEnvelopeSample = false
            return false
        }
        guard position.isFinite else { return false }
        let tolerance = Self.envelopeTolerance

        if let last = lastPosition, let previous = lastSampledAt {
            let elapsed = now.timeIntervalSince(previous)
            let advanced = position - last
            // The reset-to-cue jump lands below the envelope on a sample that
            // is itself below it; once a sample has been inside the envelope
            // the blend is under way and every discontinuity counts.
            if sawOnEnvelopeSample || last >= start - tolerance {
                if advanced < -tolerance { return true }
                if elapsed >= 0,
                   advanced > elapsed * rate * Self.maxAdvanceFactor + tolerance { return true }
                if sawOnEnvelopeSample, position < start - tolerance { return true }
            }
        }
        if position >= start - tolerance, position <= start + fade * rate + tolerance {
            sawOnEnvelopeSample = true
        }
        lastPosition = position
        lastSampledAt = now
        return false
    }

    /// Upstream's reveal curve (`AutoMixArtworkTuning.revealProgress`): a
    /// smoothstep kept a quarter linear, so a short window does not hide most
    /// of its reveal in the tails.
    static func eased(_ progress: Double) -> Double {
        let p = min(1, max(0, progress))
        let smooth = p * p * (3 - 2 * p)
        return smooth + (p - smooth) * 0.25
    }
}
