import Foundation

// Drives the pure blend machine through the shapes a real blend takes. The
// machine is Foundation-only, so this binary compiles it directly.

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

let t0 = Date()
func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

// 1. A plain blend: cue 10s, fade 6s, unity rate. The playhead walks the
//    incoming timeline and the progress walks with it.
var machine = ArtworkBlendMachine()
machine.planArrived(fadeSeconds: 6, cueSeconds: 10, rate: 1)
check(machine.progress(position: 10, mixing: true).map { close($0, 0) } ?? false,
      "progress starts at zero on the cue")
check(machine.progress(position: 0, mixing: true).map { close($0, 0) } ?? false,
      "the session's reset playhead clamps to zero, not negative")
check(machine.progress(position: 13, mixing: true).map { close($0, 0.5) } ?? false,
      "halfway through the fade is half the progress")
check(machine.progress(position: 16, mixing: true).map { close($0, 1) } ?? false,
      "progress reaches one at the fade's end")
check(machine.progress(position: 20, mixing: true).map { close($0, 1) } ?? false,
      "progress clamps at one past the end")
check(machine.progress(position: 13, mixing: false) == nil,
      "no mix flag means no blend progress")

// 2. The tempo stretch: the fade lasts 6 real seconds but the incoming's
//    timeline advances 6 × rate across it.
var stretched = ArtworkBlendMachine()
stretched.planArrived(fadeSeconds: 6, cueSeconds: 10, rate: 1.03)
check(stretched.progress(position: 10 + 3 * 1.03, mixing: true).map { close($0, 0.5) } ?? false,
      "a stretched blend reads half at half its timeline advance")
check(stretched.progress(position: 10 + 6 * 1.03, mixing: true).map { close($0, 1) } ?? false,
      "a stretched blend finishes on its scaled advance")

// 3. Pause freezes the playhead, so the progress freezes with it.
let frozen = machine.progress(position: 13, mixing: true)
let stillFrozen = machine.progress(position: 13, mixing: true)
check(frozen == stillFrozen, "a frozen playhead freezes the progress")

// 4. The handoff's own playhead reset (outgoing position → 0 → cue) is not a
//    seek, and neither is the first engine sample landing on the cue.
var handoff = ArtworkBlendMachine()
handoff.planArrived(fadeSeconds: 6, cueSeconds: 12, rate: 1)
check(!handoff.sample(position: 0, at: at(0), mixing: true),
      "the reset playhead is not a seek")
check(!handoff.sample(position: 12.2, at: at(0.25), mixing: true),
      "the first engine sample landing on the cue is not a seek")
check(!handoff.sample(position: 12.45, at: at(0.5), mixing: true),
      "an ordinary tick is not a seek")
check(!handoff.sample(position: 12.7, at: at(0.75), mixing: true),
      "a second ordinary tick is not a seek")

// 5. A forward seek mid-blend is caught: the engine bails the blend on it.
var sought = ArtworkBlendMachine()
sought.planArrived(fadeSeconds: 6, cueSeconds: 12, rate: 1)
_ = sought.sample(position: 12.2, at: at(0), mixing: true)
_ = sought.sample(position: 12.45, at: at(0.25), mixing: true)
check(sought.sample(position: 15.0, at: at(0.5), mixing: true),
      "a forward seek mid-blend is detected")
sought.cancel()
check(sought.progress(position: 15, mixing: true) == nil,
      "a cancelled blend gives no progress")

// 6. A backward seek before the cue, once the blend is under way, is caught.
var backed = ArtworkBlendMachine()
backed.planArrived(fadeSeconds: 6, cueSeconds: 12, rate: 1)
_ = backed.sample(position: 12.2, at: at(0), mixing: true)
_ = backed.sample(position: 13.0, at: at(0.25), mixing: true)
check(backed.sample(position: 5.0, at: at(0.5), mixing: true),
      "a backward seek before the cue is detected")

// 7. A seek that jumps past the fade's end is caught by the velocity check.
var past = ArtworkBlendMachine()
past.planArrived(fadeSeconds: 6, cueSeconds: 12, rate: 1)
_ = past.sample(position: 12.2, at: at(0), mixing: true)
check(past.sample(position: 30.0, at: at(0.25), mixing: true),
      "a jump past the blend's end is detected")
//    Once the blend has run its course the playhead legitimately passes the
//    envelope; ordinary ticks past the end are not seeks.
var finished = ArtworkBlendMachine()
finished.planArrived(fadeSeconds: 6, cueSeconds: 12, rate: 1)
_ = finished.sample(position: 12.2, at: at(0), mixing: true)
_ = finished.sample(position: 18.2, at: at(6), mixing: true)
check(!finished.sample(position: 18.45, at: at(6.25), mixing: true),
      "ordinary playback past the blend's end is not a seek")

// 8. Samples outside a blend keep no history, so the next handoff's reset
//    cannot read as a seek.
var idle = ArtworkBlendMachine()
idle.planArrived(fadeSeconds: 6, cueSeconds: 12, rate: 1)
_ = idle.sample(position: 187.3, at: at(0), mixing: false)
check(!idle.sample(position: 0, at: at(0.25), mixing: true),
      "the handoff reset after idle playback is not a seek")

// 9. A late sample (a busy main thread) is not a seek: the playhead advanced
//    with the wall clock.
var late = ArtworkBlendMachine()
late.planArrived(fadeSeconds: 6, cueSeconds: 12, rate: 1)
_ = late.sample(position: 12.2, at: at(0), mixing: true)
check(!late.sample(position: 13.4, at: at(1.2), mixing: true),
      "a late tick that kept time is not a seek")

// 10. Reset drops the anchors; a fade of zero or less anchors nothing.
var reset = ArtworkBlendMachine()
reset.planArrived(fadeSeconds: 6, cueSeconds: 12, rate: 1)
reset.reset()
check(reset.progress(position: 13, mixing: true) == nil,
      "reset clears the blend")
var noFade = ArtworkBlendMachine()
noFade.planArrived(fadeSeconds: 0, cueSeconds: 12, rate: 1)
check(noFade.progress(position: 13, mixing: true) == nil,
      "a zero fade anchors no blend")

// 11. The reveal curve: endpoints exact, monotone, and a quarter linear
//     against the pure smoothstep.
check(close(ArtworkBlendMachine.eased(0), 0) && close(ArtworkBlendMachine.eased(1), 1),
      "the ease is exact at both ends")
var monotone = true
var previous = -1.0
for i in 0...100 {
    let e = ArtworkBlendMachine.eased(Double(i) / 100)
    if e < previous { monotone = false }
    previous = e
}
check(monotone, "the ease never steps back")
let smoothMid = 0.5 * 0.5 * (3 - 2 * 0.5)
check(close(ArtworkBlendMachine.eased(0.5), smoothMid + (0.5 - smoothMid) * 0.25),
      "the ease keeps a quarter of the linear ramp")

if failures > 0 {
    print("artwork blend: \(failures) check(s) failed")
    exit(1)
}
print("artwork blend machine checks passed")
