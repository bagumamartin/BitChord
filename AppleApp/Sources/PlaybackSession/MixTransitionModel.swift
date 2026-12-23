import Foundation

/// One side of a planned or running Automix blend, as the mix view draws it.
struct MixDeck: Equatable, Sendable {
    enum Wave: Equatable, Sendable {
        /// The track is still being analysed, or its audio is being read.
        case loading
        case ready
        /// The audio could not be read: draw a flat line.
        case unavailable
    }

    var entryId: String
    var title: String
    var artist: String
    var artworkUrl: String?
    /// 0 when unknown.
    var bpm: Double
    /// Camelot code such as "8A"; nil when unknown.
    var camelotKey: String?
    var durationSeconds: Double
    /// The part of the track the three bands cover, in its own seconds.
    var waveStart: Double
    var waveEnd: Double
    var low: [Float]
    var mid: [Float]
    var high: [Float]
    var wave: Wave
}

/// The geometry of one blend: where it lies in each track, its beat lines and
/// the two fader curves the mixer really applies.
struct MixTransitionView: Equatable, Sendable {
    /// Same pair and same plan, same id.
    var id: String
    var outgoing: MixDeck
    var incoming: MixDeck
    /// The blend in the outgoing track's own seconds.
    var outStart: Double
    var outEnd: Double
    /// The blend in the incoming track's own seconds.
    var inStart: Double
    var inEnd: Double
    /// Beats in the blend, 0 when there is no usable tempo.
    var beats: Int
    /// Beat lines in blend fractions; may run outside 0...1 over the context.
    var beatMarks: [Double]
    /// 64 points each, 0...1, over the blend.
    var fadeOut: [Float]
    var fadeIn: [Float]
    /// Blend fraction where the bass changes hands; nil when it does not.
    var bassSwapAt: Double?

    var fadeSeconds: Double { max(0, outEnd - outStart) }
}

/// A reading of the running blend, taken from the engine.
struct MixBeat: Equatable, Sendable {
    /// 0...1 through the blend.
    var progress: Double
    /// The blend's length in wall-clock seconds.
    var fadeSeconds: Double
    /// One beat in wall-clock seconds; nil without a usable tempo.
    var beatSeconds: Double?
    /// Wall-clock seconds since the last beat, at `readAt`.
    var sinceBeat: Double
    var playing: Bool
    var readAt: Date
}
