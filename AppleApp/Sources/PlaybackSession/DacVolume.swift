#if os(macOS)
import Foundation
import CoreAudio

// MARK: - Pure mapping (matches upstream DacVolumeTest.kt)

/// The DAC's hardware volume as one 0..1 level, for everything that is not a
/// settings slider in dB: the player's volume bar, the volume keys, Connect's
/// remote volume.
///
/// While exclusive bit-perfect output is open this *is* the app's volume: the
/// engine no longer scales a sample, and nothing upstream may attenuate the
/// stream. The travel starts at `floorDb` rather than the DAC's own minimum
/// because many DACs reach -127 dB, which would leave the bottom half of the
/// slider inaudible. dB is already logarithmic, so the rest stays linear in dB.
enum DacVolumeMapping {
    /// Key presses from silent to full, as on iOS.
    static let steps = 16
    /// The quietest level the slider's travel starts at. Only the very bottom
    /// of the slider is the DAC's own minimum.
    static let floorDb = -80.0

    /// Where the slider sits for a DAC currently at `currentDb`.
    static func fraction(minDb: Double, maxDb: Double, currentDb: Double) -> Float {
        let floor = max(minDb, floorDb)
        if maxDb <= floor || currentDb <= floor { return 0 }
        let raw = (currentDb - floor) / (maxDb - floor)
        return Float(min(max(raw, 0), 1))
    }

    /// The DAC level a slider position stands for.
    static func decibels(minDb: Double, maxDb: Double, fraction: Float) -> Double {
        if fraction <= 0 { return minDb }
        let floor = max(minDb, floorDb)
        return floor + Double(fraction) * (maxDb - floor)
    }

    /// One key press up (+1) or down (-1) in sixteenths. Returns nil when the
    /// level was already at that end.
    static func stepped(_ current: Float, direction: Int) -> Float? {
        let rounded = Int((current * Float(steps)).rounded())
        let next = min(max(rounded + direction, 0), steps)
        let value = Float(next) / Float(steps)
        return value == current ? nil : value
    }
}

// MARK: - Hardware abstraction

/// What the DAC reports about its own volume right now.
struct DacVolumeSnapshot: Equatable {
    let available: Bool
    let minDb: Double
    let maxDb: Double
    let currentDb: Double
    let hasMuteControl: Bool
    let muted: Bool

    static let unavailable = DacVolumeSnapshot(
        available: false, minDb: 0, maxDb: 0, currentDb: 0,
        hasMuteControl: false, muted: false
    )
}

/// The DAC's hardware volume, behind a protocol so a fake device can stand in
/// for CoreAudio in tests. The controller never calls CoreAudio directly.
protocol DacVolumeHardware: AnyObject {
    /// The current volume state, or nil when the device has no volume at all.
    func snapshot() -> DacVolumeSnapshot?
    /// Sets the hardware volume. Returns whether the device accepted it.
    func setVolume(decibels: Double) -> Bool
    /// Sets the hardware mute. Returns whether the device accepted it.
    func setMute(_ muted: Bool) -> Bool
    /// Starts listening for changes made elsewhere (the DAC's own knob, the
    /// system volume keys). Returns a token for `stopListening`.
    func startListening(_ onChange: @escaping () -> Void) -> AnyObject?
    func stopListening(_ token: AnyObject?)
}

// MARK: - CoreAudio hardware

/// Tracks one CoreAudio property-listener registration so every address the
/// block was added to is removed again, however many there were.
private final class CoreAudioListenerRegistration {
    let deviceId: AudioDeviceID
    let queue: DispatchQueue
    let block: AudioObjectPropertyListenerBlock
    private var addresses: [AudioObjectPropertyAddress] = []

    init(deviceId: AudioDeviceID, queue: DispatchQueue,
         block: @escaping AudioObjectPropertyListenerBlock) {
        self.deviceId = deviceId
        self.queue = queue
        self.block = block
    }

    func add(selector: AudioObjectPropertySelector,
             scope: AudioObjectPropertyScope,
             element: AudioObjectPropertyElement) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: element
        )
        guard AudioObjectHasProperty(deviceId, &address) else { return }
        let status = AudioObjectAddPropertyListenerBlock(deviceId, &address, queue, block)
        if status == noErr { addresses.append(address) }
    }

    func remove() {
        for var address in addresses {
            AudioObjectRemovePropertyListenerBlock(deviceId, &address, queue, block)
        }
        addresses.removeAll()
    }

    deinit { remove() }
}

/// The hardware volume of one CoreAudio output device, through
/// `kAudioDevicePropertyVolumeDecibels` / `VolumeScalar` / `VolumeRangeDecibels`
/// on the output scope. Uses the main element when the device has one control
/// for all channels, and every channel element when it does not.
final class CoreAudioDacVolumeHardware: DacVolumeHardware {
    let deviceId: AudioDeviceID
    private let queue = DispatchQueue(label: "app.bitchord.BitChord.dac-volume")
    private var registration: CoreAudioListenerRegistration?

    /// Found once: a device's controls do not change while it is open, and the
    /// slider writes on every point of a drag.
    private lazy var elements = volumeElements()

    init(deviceId: AudioDeviceID) {
        self.deviceId = deviceId
    }

    // ---- Element discovery -------------------------------------------------

    /// The elements that carry a settable volume control: the main element
    /// when it has one, otherwise every channel element that does. Channel
    /// elements are probed directly — CoreAudio has no property that lists
    /// them, and a device never exposes more than a handful.
    private func volumeElements() -> [AudioObjectPropertyElement] {
        if isSettable(selector: kAudioDevicePropertyVolumeDecibels,
                      element: kAudioObjectPropertyElementMain)
            || isSettable(selector: kAudioDevicePropertyVolumeScalar,
                          element: kAudioObjectPropertyElementMain) {
            return [kAudioObjectPropertyElementMain]
        }
        var result: [AudioObjectPropertyElement] = []
        for channel in UInt32(1)...UInt32(32) {
            if isSettable(selector: kAudioDevicePropertyVolumeDecibels, element: channel)
                || isSettable(selector: kAudioDevicePropertyVolumeScalar, element: channel) {
                result.append(channel)
            }
        }
        return result
    }

    private func isSettable(selector: AudioObjectPropertySelector,
                            element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceId, &address) else { return false }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(deviceId, &address, &settable)
        return status == noErr && settable.boolValue
    }

    // ---- Property helpers --------------------------------------------------
    // kAudioDevicePropertyVolumeDecibels and VolumeScalar are Float32;
    // VolumeRangeDecibels is an AudioValueRange of Float64; Mute is UInt32.

    private func getFloat(_ selector: AudioObjectPropertySelector,
                          element: AudioObjectPropertyElement) -> Float? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element
        )
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceId, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value
    }

    private func getUInt32(_ selector: AudioObjectPropertySelector,
                           element: AudioObjectPropertyElement) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceId, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value
    }

    private func setFloat(_ selector: AudioObjectPropertySelector,
                          element: AudioObjectPropertyElement,
                          value: Float) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element
        )
        var value = value
        return AudioObjectSetPropertyData(
            deviceId, &address, 0, nil,
            UInt32(MemoryLayout<Float32>.size), &value
        ) == noErr
    }

    private func setUInt32(_ selector: AudioObjectPropertySelector,
                           element: AudioObjectPropertyElement,
                           value: UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element
        )
        var value = value
        return AudioObjectSetPropertyData(
            deviceId, &address, 0, nil,
            UInt32(MemoryLayout<UInt32>.size), &value
        ) == noErr
    }

    // ---- Range helpers -----------------------------------------------------

    private func volumeRangeDecibels(element: AudioObjectPropertyElement)
        -> ClosedRange<Double>? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeRangeDecibels,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: element
        )
        var range = AudioValueRange(mMinimum: 0, mMaximum: 0)
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(deviceId, &address, 0, nil, &size, &range) == noErr
        else { return nil }
        guard range.mMaximum > range.mMinimum else { return nil }
        return range.mMinimum...range.mMaximum
    }

    /// The decibel range across all controlled elements. Channels of one device
    /// share a range in practice; where they differ, CoreAudio clamps each.
    private func combinedRangeDb(elements: [AudioObjectPropertyElement])
        -> ClosedRange<Double>? {
        var minDb: Double?
        var maxDb: Double?
        for element in elements {
            guard let range = volumeRangeDecibels(element: element) else { continue }
            minDb = min(minDb ?? range.lowerBound, range.lowerBound)
            maxDb = max(maxDb ?? range.upperBound, range.upperBound)
        }
        guard let minDb, let maxDb, maxDb > minDb else { return nil }
        return minDb...maxDb
    }

    // ---- DacVolumeHardware -------------------------------------------------

    func snapshot() -> DacVolumeSnapshot? {
        let mute = muteState()
        guard !elements.isEmpty, let range = combinedRangeDb(elements: elements) else {
            // No settable volume: report mute state alone when there is one.
            guard mute.hasControl else { return nil }
            return DacVolumeSnapshot(
                available: false, minDb: 0, maxDb: 0, currentDb: 0,
                hasMuteControl: true, muted: mute.muted
            )
        }

        // Current level: the loudest channel wins, matching upstream.
        var currentDb: Double?
        for element in elements {
            if let db = getFloat(kAudioDevicePropertyVolumeDecibels, element: element) {
                currentDb = max(currentDb ?? Double(db), Double(db))
            } else if let scalar = getFloat(kAudioDevicePropertyVolumeScalar, element: element),
                      let db = convert(kAudioDevicePropertyVolumeScalarToDecibels,
                                       element: element, value: scalar).map(Double.init) {
                currentDb = max(currentDb ?? db, db)
            }
        }
        guard let currentDb else {
            guard mute.hasControl else { return nil }
            return DacVolumeSnapshot(
                available: false, minDb: 0, maxDb: 0, currentDb: 0,
                hasMuteControl: true, muted: mute.muted
            )
        }

        return DacVolumeSnapshot(
            available: true,
            minDb: range.lowerBound,
            maxDb: range.upperBound,
            currentDb: currentDb,
            hasMuteControl: mute.hasControl,
            muted: mute.muted
        )
    }

    func setVolume(decibels: Double) -> Bool {
        guard !elements.isEmpty else { return false }
        var ok = true
        for element in elements {
            if isSettable(selector: kAudioDevicePropertyVolumeDecibels, element: element) {
                ok = setFloat(kAudioDevicePropertyVolumeDecibels,
                               element: element, value: Float(decibels)) && ok
            } else if let scalar = convert(kAudioDevicePropertyVolumeDecibelsToScalar,
                                           element: element, value: Float(decibels)) {
                ok = setFloat(kAudioDevicePropertyVolumeScalar,
                              element: element, value: scalar) && ok
            } else {
                ok = false
            }
        }
        return ok
    }

    func setMute(_ muted: Bool) -> Bool {
        let m = muteState()
        guard m.hasControl else { return false }
        return setUInt32(kAudioDevicePropertyMute,
                         element: kAudioObjectPropertyElementMain,
                         value: muted ? 1 : 0)
    }

    func startListening(_ onChange: @escaping () -> Void) -> AnyObject? {
        registration?.remove()
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            // Hop to the main queue so the controller's state stays on one actor.
            DispatchQueue.main.async { onChange() }
        }
        let reg = CoreAudioListenerRegistration(deviceId: deviceId, queue: queue, block: block)
        for selector in [kAudioDevicePropertyVolumeDecibels, kAudioDevicePropertyVolumeScalar] {
            for element in elements {
                reg.add(selector: selector, scope: kAudioObjectPropertyScopeOutput,
                        element: element)
            }
        }
        // Mute sits on the main element even when the channels carry the volume.
        reg.add(selector: kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput,
                element: kAudioObjectPropertyElementMain)
        registration = reg
        return reg
    }

    func stopListening(_ token: AnyObject?) {
        guard let reg = token as? CoreAudioListenerRegistration else { return }
        reg.remove()
        if registration === reg { registration = nil }
    }

    // ---- Mute --------------------------------------------------------------

    private func muteState() -> (hasControl: Bool, muted: Bool) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceId, &address) else { return (false, false) }
        let muted = getUInt32(kAudioDevicePropertyMute,
                              element: kAudioObjectPropertyElementMain) == 1
        var settable: DarwinBoolean = false
        let canSet = AudioObjectIsPropertySettable(deviceId, &address, &settable) == noErr
            && settable.boolValue
        return (canSet, muted)
    }

    // ---- Scalar <-> dB -----------------------------------------------------

    /// The device's own taper: its scalar is not a linear amplitude.
    private func convert(_ selector: AudioObjectPropertySelector,
                         element: AudioObjectPropertyElement, value: Float) -> Float? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element
        )
        var value = value
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(deviceId, &address, 0, nil, &size, &value) == noErr
            ? value : nil
    }
}

/// Stands in when the open output cannot be found in CoreAudio: the slider has
/// nothing to move, and says so, instead of pretending to.
final class NoDacVolumeHardware: DacVolumeHardware {
    func snapshot() -> DacVolumeSnapshot? { nil }
    func setVolume(decibels: Double) -> Bool { false }
    func setMute(_ muted: Bool) -> Bool { false }
    func startListening(_ onChange: @escaping () -> Void) -> AnyObject? { nil }
    func stopListening(_ token: AnyObject?) {}
}

// MARK: - Device discovery

/// Finds the CoreAudio device the engine is playing through, by matching the
/// name the engine reports against the system's output devices.
enum DacVolumeDeviceFinder {
    /// The AudioDeviceID whose name matches `engineDeviceName`, using the same
    /// exact-then-fuzzy matching the engine's own exclusive-mode acquisition
    /// uses. Returns nil when no output device matches unambiguously.
    static func deviceId(named engineDeviceName: String) -> AudioDeviceID? {
        guard !engineDeviceName.isEmpty else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr
        else { return nil }
        var ids = [AudioDeviceID](repeating: 0,
                                  count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard !ids.isEmpty,
              AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr
        else { return nil }

        var exact: [AudioDeviceID] = []
        var fuzzy: [AudioDeviceID] = []
        for id in ids {
            guard hasOutputStreams(id), let name = deviceName(id) else { continue }
            if name == engineDeviceName {
                exact.append(id)
            } else if name.lowercased().contains(engineDeviceName.lowercased())
                        || engineDeviceName.lowercased().contains(name.lowercased()) {
                fuzzy.append(id)
            }
        }
        let matches = exact.isEmpty ? fuzzy : exact
        return matches.count == 1 ? matches[0] : nil
    }

    private static func hasOutputStreams(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            // A headset or interface often shows up twice under one name, once
            // for its microphone; only the half with output streams counts.
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size > 0
        else { return false }
        return true
    }

    private static func deviceName(_ device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UnsafeMutableRawPointer?
        var size = UInt32(MemoryLayout<UnsafeMutableRawPointer?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
              let value
        else { return nil }
        return Unmanaged<CFString>.fromOpaque(value).takeRetainedValue() as String
    }
}

// MARK: - Controller

/// Owns the DAC's volume while exclusive bit-perfect output is running.
///
/// Entering bit-perfect mode adopts the DAC's current level: the slider moves
/// to where the DAC already sits and nothing is written, so there is never a
/// loud jump. Leaving writes nothing either, unless a sleep fade is under way.
/// The app's own volume is a separate value that this never touches.
///
/// A plain class rather than `@Observable`; `PlaybackController` mirrors the
/// state into its own observable properties through `onChange`.
final class DacVolumeController {
    /// Called on the main queue whenever any published value changes.
    var onChange: (() -> Void)?

    /// Where the slider sits. Zero while muted; unmoved by a sleep fade.
    private(set) var level: Float = 0
    /// What the DAC itself is at.
    private(set) var currentDb: Double = 0
    private(set) var hasVolumeControl = false
    private(set) var hasMuteControl = false
    private(set) var muted = false
    private(set) var active = false

    /// Where Unmute goes when this session never heard an audible level.
    static let cautiousLevel: Float = 0.25

    private let hardware: DacVolumeHardware
    private var listenerToken: AnyObject?
    private var snapshot: DacVolumeSnapshot?
    /// The last level that made a sound: where Unmute returns to.
    private var lastAudibleLevel: Float?
    /// The level a sleep fade started from, and how far it has got.
    private var fadeBase: Float?
    private var fadeGain: Float = 1
    /// Muted by dropping to the minimum, for a DAC without a mute control.
    private var mutedByLevel = false
    /// What we last asked for and what the DAC settled on, so our own write
    /// coming back through the listener is not taken for someone's hand on
    /// the knob. CoreAudio reports one write more than once.
    private var ownDb: [Double] = []

    init(hardware: DacVolumeHardware) {
        self.hardware = hardware
    }

    deinit {
        hardware.stopListening(listenerToken)
    }

    // ---- Activation --------------------------------------------------------

    /// Adopts the DAC's current level. Writes nothing to the hardware.
    func activate() {
        guard !active else { return }
        active = true
        adopt()
        listenerToken = hardware.startListening { [weak self] in
            guard let self, self.active else { return }
            self.adopt()
            self.onChange?()
        }
        onChange?()
    }

    /// Hands the DAC back at the level the listener chose: untouched, or, in
    /// the middle of a sleep fade, put back to where the fade started.
    func deactivate() {
        guard active else { return }
        restoreAfterFade()
        active = false
        hardware.stopListening(listenerToken)
        listenerToken = nil
        onChange?()
    }

    // ---- Volume ------------------------------------------------------------

    /// Sets the DAC to `fraction` of its travel, unmuting it if need be.
    func setLevel(_ fraction: Float) {
        guard active, hasVolumeControl else { return }
        let target = min(max(fraction, 0), 1)
        level = target
        if target > 0 { lastAudibleLevel = target }
        if fadeBase != nil { fadeBase = target }
        let accepted = write(target * fadeGain)
        mutedByLevel = false
        if muted, target > 0 {
            if snapshot?.muted == true { _ = hardware.setMute(false) }
            muted = false
        }
        if !accepted { ownDb = []; adopt() }
        onChange?()
    }

    /// One key press up (+1) or down (-1). Returns false at either end.
    @discardableResult
    func step(direction: Int) -> Bool {
        guard active, hasVolumeControl else { return false }
        let from = muted ? (lastAudibleLevel ?? 0) : level
        guard let next = DacVolumeMapping.stepped(from, direction: direction) else { return false }
        setLevel(next)
        return true
    }

    private func write(_ fraction: Float) -> Bool {
        guard let snapshot else { return false }
        let db = DacVolumeMapping.decibels(
            minDb: snapshot.minDb, maxDb: snapshot.maxDb, fraction: fraction
        )
        guard hardware.setVolume(decibels: db) else { return false }
        currentDb = db
        ownDb = [db]
        // DACs round to their own steps, and some of those are wide.
        if let settled = hardware.snapshot(), settled.available { ownDb.append(settled.currentDb) }
        return true
    }

    // ---- Mute --------------------------------------------------------------

    func toggleMute() {
        if muted || (hasVolumeControl && level == 0) { unmute() } else { mute() }
    }

    func mute() {
        guard active, !muted else { return }
        if level > 0 { lastAudibleLevel = level }
        if hasMuteControl, hardware.setMute(true) {
            muted = true
        } else if hasVolumeControl, write(0) {
            muted = true
            mutedByLevel = true
        } else {
            return
        }
        level = 0
        onChange?()
    }

    /// Back to the last audible level, never to full scale.
    func unmute() {
        guard active else { return }
        if hasMuteControl, !mutedByLevel { _ = hardware.setMute(false) }
        muted = false
        mutedByLevel = false
        if hasVolumeControl { setLevel(lastAudibleLevel ?? Self.cautiousLevel) }
        onChange?()
    }

    // ---- Sleep-timer fade --------------------------------------------------

    /// Scales the DAC below the listener's level for the end of a sleep timer.
    /// `gain` is always relative to where the fade began. At 1 there is no
    /// fade yet, and nothing is written.
    func applyFade(_ gain: Float) {
        guard active, hasVolumeControl, !muted else { return }
        guard gain < 1 else { return restoreAfterFade() }
        let base = fadeBase ?? level
        fadeBase = base
        fadeGain = max(gain, 0)
        _ = write(base * fadeGain)
        onChange?()
    }

    /// Restores the level the DAC had before the sleep-timer fade.
    func restoreAfterFade() {
        guard active, let base = fadeBase else { return }
        fadeBase = nil
        fadeGain = 1
        setLevel(base)
    }

    // ---- Reading the DAC ---------------------------------------------------

    /// Takes over what the DAC reports: on entry, and when its own knob or the
    /// system changed it. Never writes back.
    private func adopt() {
        let next = hardware.snapshot()
        snapshot = next
        hasVolumeControl = next?.available ?? false
        hasMuteControl = next?.hasMuteControl ?? false
        guard let next, next.available else {
            muted = next?.muted ?? false
            level = 0
            currentDb = 0
            return
        }
        currentDb = next.currentDb
        let isOwnWrite = ownDb.contains { abs($0 - next.currentDb) < 0.05 }
        if !isOwnWrite {
            ownDb = []
            mutedByLevel = false
            let adopted = DacVolumeMapping.fraction(
                minDb: next.minDb, maxDb: next.maxDb, currentDb: next.currentDb
            )
            if adopted > 0 { lastAudibleLevel = adopted }
            if fadeBase != nil { fadeBase = adopted }
            level = adopted
        }
        let wasMuted = muted
        muted = next.muted || mutedByLevel
        if muted {
            level = 0
        } else if wasMuted, isOwnWrite {
            level = lastAudibleLevel ?? level
        }
    }
}
#endif
