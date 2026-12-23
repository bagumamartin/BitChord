import Foundation

// Drives the fixed mix-view model through the shapes the scrubber and the
// mix view take. The model is Foundation-only, so this binary compiles it
// directly; the engine data behind it is checked by the Rust tests in
// scripts/check-mix-view.sh.

var failures = 0

func check(_ condition: Bool, _ name: String) {
    if condition {
        print("ok   \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

func close(_ a: Double, _ b: Double, _ tolerance: Double = 0.001) -> Bool {
    abs(a - b) <= tolerance
}

func deck(_ id: String, wave: MixDeck.Wave = .loading) -> MixDeck {
    MixDeck(
        entryId: id, title: "T\(id)", artist: "A", artworkUrl: nil,
        bpm: 120, camelotKey: "8A", durationSeconds: 200,
        waveStart: 90, waveEnd: 110, low: [], mid: [], high: [], wave: wave
    )
}

// 1. A blend view carries its geometry and its faders; fadeSeconds is the
//    overlap's own length, floored at zero.
var view = MixTransitionView(
    id: "a->b", outgoing: deck("a"), incoming: deck("b"),
    outStart: 94, outEnd: 100, inStart: 8, inEnd: 14.18,
    beats: 12, beatMarks: [-0.24, 0, 0.5, 1, 1.24],
    fadeOut: [Float](repeating: 1, count: 64), fadeIn: [Float](repeating: 0, count: 64),
    bassSwapAt: 0.7
)
check(close(view.fadeSeconds, 6), "fadeSeconds is the overlap length")
check(view.beatMarks.first == -0.24 && view.beatMarks.last == 1.24,
      "beat marks may run outside 0...1 over the context")
check(view.bassSwapAt == 0.7, "the bass swap fraction is carried")
check(view.fadeOut.count == 64 && view.fadeIn.count == 64, "64 fader points each")

view = MixTransitionView(
    id: "a->b", outgoing: deck("a"), incoming: deck("b"),
    outStart: 100, outEnd: 94, inStart: 0, inEnd: 0,
    beats: 0, beatMarks: [], fadeOut: [], fadeIn: [], bassSwapAt: nil
)
check(view.fadeSeconds == 0, "an inverted overlap floors fadeSeconds at zero")
check(view.bassSwapAt == nil, "no bass swap reads nil")

// 2. Decks start loading and settle ready or unavailable; equality is by
//    value, so a republished identical view does not recompose.
let loading = deck("a", wave: .loading)
let ready = deck("a", wave: .ready)
let unavailable = deck("a", wave: .unavailable)
check(loading != ready && ready != unavailable, "wave states are distinct")
check(loading == deck("a", wave: .loading), "decks compare by value")
check(ready.low.isEmpty && ready.wave == .ready, "a ready deck can carry empty bands")

// 3. The blend reading: progress, wall beat, and the moment it was read.
let beat = MixBeat(progress: 0.25, fadeSeconds: 8, beatSeconds: 0.4, sinceBeat: 0.1, playing: true, readAt: Date())
check(close(beat.progress, 0.25) && close(beat.beatSeconds ?? 0, 0.4), "the beat reading carries through")
check(beat.playing, "a running blend reads playing")
let paused = MixBeat(progress: 0.25, fadeSeconds: 8, beatSeconds: nil, sinceBeat: 0, playing: false, readAt: Date())
check(!paused.playing && paused.beatSeconds == nil, "a paused blend with no grid reads nil beat")

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("mix view model ok")
