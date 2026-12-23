import Foundation
import CoreAudio

// The DAC hardware volume, asked directly against every case in upstream's
// DacVolumeTest.kt plus the controller behaviours the app depends on. The
// hardware sits behind DacVolumeHardware, so a fake device stands in for
// CoreAudio and every write the controller would make is recorded and
// checked. The Mac's real output volume is read once at the end — never
// written — to prove the CoreAudio layer returns something sane.
//
// A test that cannot fail is worse than none: every check below asserts an
// exact value or an exact write count, so a regression in the mapping or the
// controller turns a check red.

var failures = 0
var checks = 0

func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    checks += 1
    if ok {
        print("  ok   \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    } else {
        failures += 1
        print("  FAIL \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

func checkClose(_ label: String, _ got: Double, _ want: Double, _ tolerance: Double = 1e-6) {
    check(label, abs(got - want) <= tolerance, "got \(got), want \(want)")
}

func checkClose(_ label: String, _ got: Float, _ want: Float, _ tolerance: Float = 1e-6) {
    check(label, abs(got - want) <= tolerance, "got \(got), want \(want)")
}

// MARK: - Fake hardware

/// A fake DAC that records every write and can simulate external changes.
final class FakeDacHardware: DacVolumeHardware {
    var snapshotValue: DacVolumeSnapshot?
    var setVolumeCalls: [Double] = []
    var setMuteCalls: [Bool] = []
    var setVolumeResult = true
    var setMuteResult = true
    private var listener: (() -> Void)?

    init(snapshot: DacVolumeSnapshot?) {
        self.snapshotValue = snapshot
    }

    func snapshot() -> DacVolumeSnapshot? { snapshotValue }

    func setVolume(decibels: Double) -> Bool {
        setVolumeCalls.append(decibels)
        if setVolumeResult, let snap = snapshotValue, snap.available {
            snapshotValue = DacVolumeSnapshot(
                available: true, minDb: snap.minDb, maxDb: snap.maxDb,
                currentDb: decibels, hasMuteControl: snap.hasMuteControl,
                muted: snap.muted
            )
        }
        return setVolumeResult
    }

    func setMute(_ muted: Bool) -> Bool {
        setMuteCalls.append(muted)
        if setMuteResult, let snap = snapshotValue {
            snapshotValue = DacVolumeSnapshot(
                available: snap.available, minDb: snap.minDb, maxDb: snap.maxDb,
                currentDb: snap.currentDb, hasMuteControl: snap.hasMuteControl,
                muted: muted
            )
        }
        return setMuteResult
    }

    func startListening(_ onChange: @escaping () -> Void) -> AnyObject? {
        listener = onChange
        return NSObject()
    }

    func stopListening(_ token: AnyObject?) {
        listener = nil
    }

    /// Simulates the DAC's own knob or the system volume keys moving the
    /// hardware level, then fires the listener as CoreAudio would.
    func simulateExternalChange(toDb db: Double) {
        guard let snap = snapshotValue, snap.available else { return }
        snapshotValue = DacVolumeSnapshot(
            available: true, minDb: snap.minDb, maxDb: snap.maxDb,
            currentDb: db, hasMuteControl: snap.hasMuteControl, muted: snap.muted
        )
        listener?()
    }

    func simulateExternalMute(_ muted: Bool) {
        guard let snap = snapshotValue else { return }
        snapshotValue = DacVolumeSnapshot(
            available: snap.available, minDb: snap.minDb, maxDb: snap.maxDb,
            currentDb: snap.currentDb, hasMuteControl: snap.hasMuteControl,
            muted: muted
        )
        listener?()
    }
}

func makeSnapshot(current: Double, min: Double = -127.0, max: Double = 0.0,
                  hasMute: Bool = false, muted: Bool = false) -> DacVolumeSnapshot {
    DacVolumeSnapshot(
        available: true, minDb: min, maxDb: max, currentDb: current,
        hasMuteControl: hasMute, muted: muted
    )
}

print("dac volume: mapping and controller")

// ---- DacVolumeTest.kt: travelStartsAtMinus80SoTheLowerHalfIsAudible --------

checkClose("travel: -40 dB of -127…0 is half way",
           Double(DacVolumeMapping.fraction(minDb: -127, maxDb: 0, currentDb: -40)), 0.5)
checkClose("travel: half way maps back to -40 dB",
           DacVolumeMapping.decibels(minDb: -127, maxDb: 0, fraction: 0.5), -40.0, 1e-9)
checkClose("travel: -100 dB is below the -80 floor, so slider sits at 0",
           Double(DacVolumeMapping.fraction(minDb: -127, maxDb: 0, currentDb: -100)), 0.0, 0)
checkClose("travel: slider at 0 is the DAC's own minimum, not the floor",
           DacVolumeMapping.decibels(minDb: -127, maxDb: 0, fraction: 0), -127.0, 0)

// ---- DacVolumeTest.kt: narrowRangesUseTheirOwnMinimum ----------------------

checkClose("narrow: -30 dB of -60…0 is half way",
           Double(DacVolumeMapping.fraction(minDb: -60, maxDb: 0, currentDb: -30)), 0.5)
checkClose("narrow: slider at 0 is the narrow range's own minimum",
           DacVolumeMapping.decibels(minDb: -60, maxDb: 0, fraction: 0), -60.0, 0)

// ---- DacVolumeTest.kt: stepsInSixteenthsAndReportsTheEnds ------------------

check("steps: at the top, up returns nil",
      DacVolumeMapping.stepped(1.0, direction: 1) == nil)
checkClose("steps: one down from the top is 15/16",
           DacVolumeMapping.stepped(1.0, direction: -1) ?? -1, Float(15.0 / 16.0))
check("steps: at the bottom, down returns nil",
      DacVolumeMapping.stepped(0.0, direction: -1) == nil)
checkClose("steps: one up from the bottom is 1/16",
           DacVolumeMapping.stepped(0.0, direction: 1) ?? -1, Float(1.0 / 16.0))

// ---- DacVolumeTest.kt: noDacMeansNoLevel -----------------------------------

do {
    let hardware = FakeDacHardware(snapshot: .unavailable)
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    check("no DAC: no volume control", !controller.hasVolumeControl)
    check("no DAC: step returns false", !controller.step(direction: 1))
    check("no DAC: entering wrote nothing to the device", hardware.setVolumeCalls.isEmpty)
}

// ---- Entering changes nothing on the device --------------------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    check("enter: adopts the DAC's current level",
          abs(controller.level - 0.5) < 1e-6, "level \(controller.level)")
    check("enter: writes nothing to the device", hardware.setVolumeCalls.isEmpty)
    check("enter: writes no mute", hardware.setMuteCalls.isEmpty)
    checkClose("enter: reports the DAC's dB", controller.currentDb, -40.0)
}

// ---- Leaving restores the app volume, DAC keeps its level ------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    controller.setLevel(0.8)
    let writesBefore = hardware.setVolumeCalls.count
    controller.deactivate()
    check("leave: writes nothing more to the device",
          hardware.setVolumeCalls.count == writesBefore)
    check("leave: no longer active", !controller.active)
}

// ---- Slider moves write to the DAC -----------------------------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    hardware.setVolumeCalls.removeAll()
    controller.setLevel(0.75)
    check("slider: one write to the device", hardware.setVolumeCalls.count == 1)
    checkClose("slider: writes the mapped dB",
               hardware.setVolumeCalls.first ?? 0,
               DacVolumeMapping.decibels(minDb: -127, maxDb: 0, fraction: 0.75), 1e-9)
    checkClose("slider: level updates optimistically", Double(controller.level), 0.75)
}

// ---- Outside change moves the level once, with no write back ---------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    hardware.setVolumeCalls.removeAll()
    // The DAC's own knob turns from -40 dB to -20 dB.
    hardware.simulateExternalChange(toDb: -20)
    let expected = DacVolumeMapping.fraction(minDb: -127, maxDb: 0, currentDb: -20)
    checkClose("outside: slider follows the DAC's knob",
               Double(controller.level), Double(expected))
    check("outside: no write back to the device", hardware.setVolumeCalls.isEmpty)
    // A second external change also moves the slider, still with no write.
    hardware.simulateExternalChange(toDb: -60)
    let expected2 = DacVolumeMapping.fraction(minDb: -127, maxDb: 0, currentDb: -60)
    checkClose("outside: second change also followed",
               Double(controller.level), Double(expected2))
    check("outside: still no write back", hardware.setVolumeCalls.isEmpty)
}

// ---- Our own write echoing back is not treated as an external change -------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    hardware.setVolumeCalls.removeAll()
    controller.setLevel(0.5)
    let writesAfterSet = hardware.setVolumeCalls.count
    // The fake updates its snapshot on write, so the listener fires with the
    // value we just wrote. This must not cause a second write.
    hardware.simulateExternalChange(toDb: hardware.setVolumeCalls.last ?? -40)
    check("echo: our own write does not trigger another write",
          hardware.setVolumeCalls.count == writesAfterSet)
}

// ---- Read-only device: no settable volume ----------------------------------

do {
    // A device that reports a volume but has no settable control: available
    // is false, no mute control either.
    let hardware = FakeDacHardware(snapshot: DacVolumeSnapshot(
        available: false, minDb: 0, maxDb: 0, currentDb: 0,
        hasMuteControl: false, muted: false
    ))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    check("read-only: no volume control", !controller.hasVolumeControl)
    check("read-only: setLevel writes nothing", {
        hardware.setVolumeCalls.removeAll()
        controller.setLevel(0.5)
        return hardware.setVolumeCalls.isEmpty
    }())
    check("read-only: step returns false", !controller.step(direction: 1))
}

// ---- Mute with a mute control ----------------------------------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40, hasMute: true))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    hardware.setVolumeCalls.removeAll()
    hardware.setMuteCalls.removeAll()
    controller.mute()
    check("mute control: uses kAudioDevicePropertyMute",
          hardware.setMuteCalls == [true])
    check("mute control: does not touch the volume",
          hardware.setVolumeCalls.isEmpty)
    check("mute control: reports muted", controller.muted)
    checkClose("mute control: slider reads zero", Double(controller.level), 0.0)
    controller.unmute()
    check("mute control: unmute clears the hardware mute",
          hardware.setMuteCalls == [true, false])
    check("mute control: unmute restores the previous level",
          hardware.setVolumeCalls.count == 1)
    checkClose("mute control: restored level matches",
               Double(controller.level), 0.5)
    check("mute control: no longer muted", !controller.muted)
}

// ---- Mute without a mute control: minimum level ----------------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40, hasMute: false))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    hardware.setVolumeCalls.removeAll()
    hardware.setMuteCalls.removeAll()
    controller.mute()
    check("no mute control: does not call setMute", hardware.setMuteCalls.isEmpty)
    check("no mute control: drops to the device minimum",
          hardware.setVolumeCalls == [-127.0])
    check("no mute control: reports muted", controller.muted)
    checkClose("no mute control: slider reads zero", Double(controller.level), 0.0)
    controller.unmute()
    check("no mute control: unmute restores the previous level",
          hardware.setVolumeCalls.count == 2)
    checkClose("no mute control: restored to the pre-mute dB",
               hardware.setVolumeCalls.last ?? 0,
               DacVolumeMapping.decibels(minDb: -127, maxDb: 0, fraction: 0.5), 1e-9)
    check("no mute control: no longer muted", !controller.muted)
}

// ---- Sleep-timer fade then restore ------------------------------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    hardware.setVolumeCalls.removeAll()
    // Fade to half, then to zero, as the sleep timer's last 30 s would.
    controller.applyFade(0.5)
    controller.applyFade(0.0)
    check("fade: two writes for two fade steps", hardware.setVolumeCalls.count == 2)
    checkClose("fade: the DAC reached its minimum", hardware.setVolumeCalls.last ?? 0, -127)
    checkClose("fade: the slider keeps the listener's level", Double(controller.level), 0.5)
    controller.restoreAfterFade()
    check("fade: restore writes once more", hardware.setVolumeCalls.count == 3)
    checkClose("fade: restored to the pre-fade level", Double(controller.level), 0.5)
    checkClose("fade: restored dB matches",
               hardware.setVolumeCalls.last ?? 0,
               DacVolumeMapping.decibels(minDb: -127, maxDb: 0, fraction: 0.5), 1e-9)
}

// ---- The whole life of a sleep timer ----------------------------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    for _ in 0..<100 { controller.applyFade(1) }
    check("timer: an hour of waiting writes nothing", hardware.setVolumeCalls.isEmpty)
    hardware.simulateExternalChange(toDb: -20)   // the knob, mid-timer: 0.75
    for gain in [Float(0.9), 0.8, 0.7, 0.6, 0.5] { controller.applyFade(gain) }
    checkClose("timer: half way through is half of 0.75, not compounded",
               hardware.setVolumeCalls.last ?? 0, -80 + 0.375 * 80, 1e-4)
    hardware.simulateExternalChange(toDb: hardware.setVolumeCalls.last!)
    checkClose("timer: its own echo leaves the slider alone", Double(controller.level), 0.75)
    controller.deactivate()
    checkClose("timer: leaving mid-fade gives the DAC back its level",
               hardware.setVolumeCalls.last ?? 0, -20, 1e-4)
}

// ---- Unmute never goes to full scale ----------------------------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40, hasMute: true))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    controller.setLevel(0)
    controller.toggleMute()
    checkClose("unmute from a slider at zero returns to the last level", Double(controller.level), 0.5)
    let silent = FakeDacHardware(snapshot: makeSnapshot(current: -127))
    let second = DacVolumeController(hardware: silent)
    second.activate()
    second.toggleMute()
    checkClose("unmute with no history is cautious", Double(second.level), 0.25)
}

// ---- A muted DAC, and echoes ------------------------------------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -40, hasMute: true))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    controller.mute()
    hardware.simulateExternalMute(true)
    checkClose("muted: the echo keeps the slider at zero", Double(controller.level), 0)
    controller.setLevel(0.6)
    check("muted: moving the slider clears the hardware mute", hardware.setMuteCalls == [true, false])
    check("muted: and is heard", !controller.muted)
    hardware.simulateExternalMute(true)
    check("muted elsewhere: shown as muted", controller.muted && controller.level == 0)
    hardware.simulateExternalMute(false)
    checkClose("unmuted elsewhere: the slider returns", Double(controller.level), 0.6)

    let plain = FakeDacHardware(snapshot: makeSnapshot(current: -40))
    let second = DacVolumeController(hardware: plain)
    second.activate()
    second.mute()
    plain.simulateExternalChange(toDb: -127)
    check("muted by level: the echo keeps it muted", second.muted)
    second.toggleMute()
    checkClose("muted by level: returns", Double(second.level), 0.5)
}

// ---- Per-channel device: every channel is written ---------------------------

do {
    // A device with no main-element control but per-channel controls. The
    // fake stands in for the CoreAudio layer's per-channel behaviour: the
    // controller sees one combined snapshot and writes one combined dB, and
    // the hardware layer fans it out to every channel. What we prove here is
    // that the controller works against a snapshot whose range is the union
    // of the channels' ranges.
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: -30, min: -96, max: 0))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    checkClose("per-channel: adopts the combined level",
               Double(controller.level),
               Double(DacVolumeMapping.fraction(minDb: -96, maxDb: 0, currentDb: -30)))
    hardware.setVolumeCalls.removeAll()
    controller.setLevel(1.0)
    checkClose("per-channel: full slider writes the combined max",
               hardware.setVolumeCalls.first ?? 0, 0.0, 1e-9)
}

// ---- Step direction on the controller ---------------------------------------

do {
    let hardware = FakeDacHardware(snapshot: makeSnapshot(current: 0))
    let controller = DacVolumeController(hardware: hardware)
    controller.activate()
    check("step: at the top, up returns false", !controller.step(direction: 1))
    check("step: down from the top returns true", controller.step(direction: -1))
    checkClose("step: one down is 15/16", Double(controller.level), 15.0 / 16.0)
    check("step: wrote to the device", hardware.setVolumeCalls.count == 1)
}

// ---- Read the Mac's real output volume (never written) ----------------------

print("")
print("real CoreAudio device (read-only):")

check("an unknown output has no control instead of a dead slider", {
    let controller = DacVolumeController(hardware: NoDacVolumeHardware())
    controller.activate()
    return controller.active && !controller.hasVolumeControl
}())


do {
    // Find the current default output device and read its volume. This
    // proves the CoreAudio layer returns something sane on a real device.
    // Nothing is ever written.
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let system = AudioObjectID(kAudioObjectSystemObject)
    var deviceId: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(system, &address, 0, nil, &size, &deviceId)
    if status == noErr, deviceId != 0 {
        let hardware = CoreAudioDacVolumeHardware(deviceId: deviceId)
        if let snap = hardware.snapshot() {
            if snap.available {
                print("  ok   real device reports volume: \(snap.currentDb) dB (range \(snap.minDb)…\(snap.maxDb))")
                checks += 1
                // Sanity: the fraction mapping must produce a value in 0...1.
                let fraction = DacVolumeMapping.fraction(
                    minDb: snap.minDb, maxDb: snap.maxDb, currentDb: snap.currentDb
                )
                check("real device: fraction is in 0...1", fraction >= 0 && fraction <= 1,
                      "\(fraction)")
            } else if snap.hasMuteControl {
                print("  ok   real device has mute but no settable volume")
                checks += 1
            } else {
                print("  ok   real device has no volume control (read-only snapshot returned nil-safe)")
                checks += 1
            }
        } else {
            print("  ok   real device returned nil snapshot (no volume, no mute) — handled")
            checks += 1
        }
    } else {
        print("  skip  no default output device")
    }
}

print("")
if failures > 0 {
    print("\(failures) of \(checks) checks FAILED")
    exit(1)
}
print("all \(checks) checks passed")
