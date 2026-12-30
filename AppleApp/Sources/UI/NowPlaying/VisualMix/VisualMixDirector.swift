import Foundation

/// The audio technique a blend uses, mirrored here so the director stays pure
/// Foundation and the check script can compile it without the generated
/// NativeCore bindings. The integration maps `TransitionStyleRec` onto these.
enum VisualMixTechnique: String, Sendable {
    case equalPower
    case djFilter
    case djBlend
    case gapless
    case echoOut
    case loopRoll
    case reverbWash
    case dropCut
    case texture
    case brake
    case backspin
    case dubEcho
}

/// Chooses the visual mixing style for a blend and maps the audio's progress
/// onto the picture's, so eyes and ears agree.
///
/// Pure Foundation: the check script compiles this file directly and drives
/// the rules without the app. The director never sees the controller; the
/// stage feeds it the plan's technique, the pair's identities and the timing
/// samples, and reads back a style and a mapped progress.
struct VisualMixDirector {
    /// How the listener wants visuals to behave; stored in Settings.
    var mode: VisualMixMode = .matchMix

    /// The style chosen for the current pair, or nil when the pair gets no
    /// visual mix (gapless, or the same cover on both sides).
    private(set) var style: VisualMixStyle?
    /// The style used before this pair's, so the same one never runs twice
    /// in a row.
    private var previousStyle: VisualMixStyle?
    /// The pair this choice was made for; a new pair re-rolls.
    private var pairKey: String?

    /// Candidate styles per audio technique, in the order the task lists
    /// them. The director picks one seeded by the pair, avoiding the previous
    /// blend's style.
    private static let candidates: [VisualMixTechnique: [VisualMixStyle]] = [
        .equalPower: [.lumaDissolve, .lightWipe, .defocusRack],
        .djFilter: [.colourSweep, .defocusRack, .lightWipe],
        .djBlend: [.beatStrips, .beatTiles, .diagonalSplit, .push, .zoomThrough],
        .echoOut: [.echoTrails, .zoomThrough],
        .loopRoll: [.loopStutter, .glitchBlocks],
        .reverbWash: [.rippleBloom, .defocusRack],
        .dropCut: [.hardCut, .zoomThrough],
        .texture: [.grainHalftone, .glitchBlocks],
        .brake: [.tapeStop, .loopStutter],
        .backspin: [.glitchBlocks, .hardCut],
        .dubEcho: [.echoTrails, .rippleBloom],
    ]

    /// LoopMix plans carry the DjBlend style, so the loop fields identify the
    /// technique; these candidates replace djBlend's when they are present.
    private static let loopMixCandidates: [VisualMixStyle] = [
        .mirrorFold, .beatTiles, .beatStrips, .diagonalSplit,
    ]

    /// Blends shorter than this only use styles that read at any speed.
    static let shortBlendSeconds = 2.0
    private static let shortBlendStyles: [VisualMixStyle] = [
        .lumaDissolve, .lightWipe, .zoomThrough, .hardCut,
    ]

    /// Chooses the style for a pair. Returns nil when the pair should keep
    /// the ordinary dissolve.
    ///
    /// - Parameters:
    ///   - technique: the plan's audio style.
    ///   - isLoopMix: whether the plan carries a real loop (loopmixTotalBars
    ///     above zero with a measured loop span).
    ///   - fadeSeconds: the blend's length; short blends restrict the styles.
    ///   - outgoingID: the outgoing track's stable identity.
    ///   - incomingID: the incoming track's stable identity.
    ///   - sameCover: both sides share the same cover; no visual change.
    ///   - isGapless: the plan is a gapless handoff; no blend at all.
    ///   - reduceMotion: the listener asked for reduced motion; only the
    ///     plain luma dissolve, without movement.
    ///   - dimFlashingLights: the listener asked to dim flashing lights;
    ///     the flashing styles are excluded.
    mutating func choose(
        technique: VisualMixTechnique,
        isLoopMix: Bool,
        fadeSeconds: Double,
        outgoingID: String,
        incomingID: String,
        sameCover: Bool,
        isGapless: Bool,
        reduceMotion: Bool,
        dimFlashingLights: Bool
    ) -> VisualMixStyle? {
        let key = outgoingID + "→" + incomingID
        if key == pairKey { return style }
        pairKey = key

        guard !isGapless, !sameCover else {
            style = nil
            return nil
        }

        if reduceMotion {
            // The one style that is a pure cross-fade with no movement.
            style = .lumaDissolve
            previousStyle = style
            return style
        }

        var pool: [VisualMixStyle]
        switch mode {
        case .matchMix:
            if fadeSeconds < Self.shortBlendSeconds {
                pool = Self.shortBlendStyles
            } else if isLoopMix {
                pool = Self.loopMixCandidates
            } else {
                pool = Self.candidates[technique] ?? [.lumaDissolve]
            }
        case .shuffle:
            pool = VisualMixStyle.allCases
        case .crossfade:
            pool = [.lumaDissolve]
        }

        if dimFlashingLights {
            pool = pool.filter { !$0.isFlashing }
        }
        // Never the same style twice in a row, when the pool allows it.
        if pool.count > 1, let previous = previousStyle {
            pool = pool.filter { $0 != previous }
        }
        guard !pool.isEmpty else {
            style = .lumaDissolve
            previousStyle = style
            return style
        }

        // Seeded by the pair via FNV-1a: the same two tracks always get the
        // same style, deterministically across launches.
        let picked = pool[Int(Self.hash(key) % UInt32(pool.count))]
        style = picked
        previousStyle = picked
        return picked
    }

    /// FNV-1a: the same for the same text on every launch, unlike Hasher.
    static func hash(_ text: String) -> UInt32 {
        text.utf8.reduce(2166136261) { ($0 ^ UInt32($1)) &* 16777619 }
    }

    /// Clears the pair key so the next blend re-rolls even for the same pair.
    mutating func reset() {
        pairKey = nil
        style = nil
    }
}

/// Maps the audio blend's progress onto the picture's, so the picture is half
/// way when the listener hears the handover, and the stepped styles move on the
/// beat and rest between beats.
struct VisualMixTiming {
    /// Where the bass changes hands, 0...1; nil when the plan has no swap.
    var bassSwapFraction: Double?

    /// - Parameters:
    ///   - raw: the audio blend's progress, 0...1.
    ///   - fadeSeconds: the blend's length.
    ///   - beatSeconds: one beat, or nil without a usable tempo.
    ///   - sinceBeat: seconds since the last beat, at this moment.
    func map(
        _ raw: Double, style: VisualMixStyle,
        fadeSeconds: Double, beatSeconds: Double?, sinceBeat: Double
    ) -> Double {
        var value = min(1, max(0, raw))
        if style.isStepped, let beat = beatSeconds, beat > 0.1, fadeSeconds > beat * 2 {
            let beats = value * fadeSeconds / beat
            // Where the beats fall against the start of the blend. Both sides
            // of a wrap give the same picture, so a late reading cannot jump it.
            let phase = beats - sinceBeat / beat
            let offset = phase - phase.rounded(.down)
            let index = (beats - offset).rounded(.down)
            // The first and last beats are cut short by the blend's own ends.
            let total = fadeSeconds / beat
            let from = max(0, index + offset), to = min(total, index + offset + 1)
            // The move takes the first 60 % of the beat.
            let part = to > from ? min(1, max(0, (beats - from) / ((to - from) * 0.6))) : 1
            value = (from + (to - from) * part * part * (3 - 2 * part)) / total
        }
        // Half way lands on the bass swap.
        guard let swap = bassSwapFraction, swap > 0.01, swap < 0.99 else { return value }
        return value <= swap ? 0.5 * value / swap : 0.5 + 0.5 * (value - swap) / (1 - swap)
    }
}
