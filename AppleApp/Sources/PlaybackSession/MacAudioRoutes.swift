#if os(macOS)
import Foundation
import CoreAudio

/// CoreAudio supplies macOS route changes; AVAudioSession notifications exist
/// only on iOS. Keep the observer alive alongside the other session observers.
final class MacAudioRoutes: NSObject, @unchecked Sendable {
    struct Snapshot: Equatable { let device: AudioDeviceID; let name: String; let kind: String }
    private let queue = DispatchQueue(label: "app.bitchord.BitChord.audio-route")
    private var previousDevice: AudioDeviceID
    /// When each present device appeared. CoreAudio announces a new device
    /// before it becomes the default, so a connection spans two callbacks.
    private var appearedAt: [AudioDeviceID: Date]
    private static let connectionWindow: TimeInterval = 15
    /// The output just moved away from. macOS can move to the speakers before
    /// it reports the headphones gone, so a disconnection can span two
    /// callbacks as well.
    private var left: (device: AudioDeviceID, at: Date)?
    private static let disconnectionWindow: TimeInterval = 3
    private var listener: AudioObjectPropertyListenerBlock?
    private let changed: () -> Void
    private let disconnected: (() -> Void)?
    private let bluetoothConnected: (() -> Void)?

    init(changed: @escaping () -> Void, disconnected: (() -> Void)?, bluetoothConnected: (() -> Void)? = nil) {
        self.changed = changed; self.disconnected = disconnected
        self.bluetoothConnected = bluetoothConnected
        previousDevice = Self.current().device
        appearedAt = Dictionary(uniqueKeysWithValues: Set(Self.devices()).map { ($0, .distantPast) })
        super.init()
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.routeChanged() }
        self.listener = listener
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var address = Self.address(selector)
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
            if status != noErr { PlaybackDebugLog.shared.record("CoreAudio route observer unavailable: \(status)") }
        }
    }
    deinit {
        guard let listener else { return }
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
    }
    private func routeChanged() {
        noteDevices()
        let current = Self.current()
        guard current.device != previousDevice else {
            if let left, !Self.isAlive(left.device) {
                self.left = nil
                if Date().timeIntervalSince(left.at) < Self.disconnectionWindow { disconnected?() }
            }
            return
        }
        let old = previousDevice
        previousDevice = current.device
        // Choosing another still-connected output is an ordinary route change.
        // Only a device that disappeared invalidates the listener's play intent.
        left = nil
        if old != 0 {
            if Self.isAlive(old) { left = (old, Date()) } else { disconnected?() }
        }
        // Only a device that has just appeared is a connection. Choosing an
        // already connected speaker from the menu must not start playback.
        if current.kind == "Bluetooth", let appeared = appearedAt[current.device],
           Date().timeIntervalSince(appeared) < Self.connectionWindow { bluetoothConnected?() }
        changed()
    }
    private static func isAlive(_ device: AudioDeviceID) -> Bool {
        integer(device, kAudioDevicePropertyDeviceIsAlive) == 1
    }
    private func noteDevices() {
        let present = Set(Self.devices())
        appearedAt = appearedAt.filter { present.contains($0.key) }
        for device in present where appearedAt[device] == nil { appearedAt[device] = Date() }
    }
    private static func devices() -> [AudioDeviceID] {
        var address = address(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard !devices.isEmpty,
              AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return [] }
        return Array(devices.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size))
    }
    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    private static func integer(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector); var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: UnsafeMutableRawPointer?
        var size = UInt32(MemoryLayout<UnsafeMutableRawPointer?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        // CoreAudio returns an owned CFObject for kAudioObjectPropertyName.
        // Receive its pointer without writing through a Swift object reference.
        return Unmanaged<CFString>.fromOpaque(value).takeRetainedValue() as String
    }
    static func current() -> Snapshot {
        snapshot(integer(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) ?? 0)
    }

    /// Every output the Mac could play through now. An AirPlay speaker is here
    /// once it has been chosen in the system's Sound settings.
    static func outputs() -> [Snapshot] {
        devices().filter { device in
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceCanBeDefaultDevice,
                                                     mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var able: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &able) == noErr && able != 0
        }.map(snapshot)
    }

    /// Make `device` the Mac's output. The engine follows the default device.
    @discardableResult
    static func select(_ device: AudioDeviceID) -> Bool {
        var address = address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = device
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &device) == noErr
    }

    private static func snapshot(_ device: AudioDeviceID) -> Snapshot {
        let transport = integer(device, kAudioDevicePropertyTransportType)
        let kind: String
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: kind = "Bluetooth"
        case kAudioDeviceTransportTypeUSB: kind = "USB"
        case kAudioDeviceTransportTypeBuiltIn: kind = "Built-in"
        case kAudioDeviceTransportTypeAirPlay: kind = "AirPlay"
        default: kind = "System"
        }
        return Snapshot(device: device, name: string(device, kAudioObjectPropertyName) ?? String(localized: "System output"), kind: kind)
    }
}
#endif
