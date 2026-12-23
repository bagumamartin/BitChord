import Foundation

/// The visual mixing styles, each its own shader function in VisualMix.metal.
/// The raw value is the style number used by the director, the checks and the
/// shader's switch.
enum VisualMixStyle: Int, CaseIterable, Sendable {
    case lumaDissolve = 1
    case lightWipe = 2
    case defocusRack = 3
    case beatStrips = 4
    case beatTiles = 5
    case diagonalSplit = 6
    case push = 7
    case zoomThrough = 8
    case echoTrails = 9
    case loopStutter = 10
    case mirrorFold = 11
    case rippleBloom = 12
    case hardCut = 13
    case grainHalftone = 14
    case tapeStop = 15
    case glitchBlocks = 16
    case colourSweep = 17

    /// Whether this style moves the picture in steps quantised to beats.
    var isStepped: Bool {
        switch self {
        case .beatStrips, .beatTiles, .diagonalSplit, .push, .loopStutter, .hardCut:
            return true
        default:
            return false
        }
    }

    /// Styles that flash or stutter hard enough to be unsafe when the listener
    /// has asked for dimmed flashing lights.
    var isFlashing: Bool {
        switch self {
        case .loopStutter, .hardCut, .glitchBlocks:
            return true
        default:
            return false
        }
    }
}

/// How the listener wants the visuals to behave during an Automix blend.
enum VisualMixMode: String, CaseIterable, Sendable {
    /// The director picks the style from the audio technique.
    case matchMix = "MATCH_MIX"
    /// A seeded random style per pair, independent of the technique.
    case shuffle = "SHUFFLE"
    /// The plain cross-dissolve, however the audio blends.
    case crossfade = "CROSSFADE"
}

/// Uniforms passed to every style's fragment function. The field layout
/// matches `VisualMixUniforms` in VisualMix.metal exactly: 32-bit fields in
/// the same order, with the stage size as two consecutive floats so no
/// padding surprises sit between the Swift and Metal structs.
struct VisualMixUniforms {
    var style: UInt32 = 1
    var progress: Float = 0
    var outgoingInset: Float = 0
    var incomingInset: Float = 0
    var seed: UInt32 = 0
    var bassSwap: Float = 0.5
    var outgoingAspect: Float = 1
    var incomingAspect: Float = 1
    var outgoingRadius: Float = 0
    var stageWidth: Float = 1
    var stageHeight: Float = 1
    var incomingRadius: Float = 0
    var time: Float = 0
    var disableExactEnds: UInt32 = 0
}
