import Foundation
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// DAC hardware volume while exclusive bit-perfect output owns the device.
// The slider-facing properties are cross-platform so the shared UI compiles
// on both; on iOS they simply reflect the app's own volume, because iOS has
// no exclusive mode and nothing changes there.

extension PlaybackController {

    // ---- Unified volume surface (both platforms) ---------------------------

    /// The volume the slider shows and moves: the DAC's while bit-perfect owns
    /// the output on macOS, the app's own otherwise. Casting still wins:
    /// while another device plays the slider belongs to the receiver.
    var sliderVolume: Double {
        get {
            if remoteSpeaker != nil { return volume }
            #if os(macOS)
            if dacVolumeActive { return Double(dacVolumeLevel) }
            #endif
            return volume
        }
        set {
            if remoteSpeaker != nil { volume = newValue; return }
            #if os(macOS)
            if dacVolumeActive {
                dacVolumeController?.setLevel(Float(newValue))
                return
            }
            #endif
            volume = newValue
        }
    }

    /// Whether the volume slider is disabled: on macOS, the DAC is active but
    /// has no settable volume control. Always false on iOS.
    var volumeSliderDisabled: Bool {
        if remoteSpeaker != nil { return false }
        #if os(macOS)
        return dacVolumeActive && !dacVolumeHasControl
        #else
        return false
        #endif
    }

    /// Why the volume slider is disabled, for help and accessibility hints.
    var volumeSliderDisabledReason: String? {
        guard volumeSliderDisabled else { return nil }
        return String(localized: "This output has no hardware volume control.")
    }

    /// Volume step from the menu commands or Connect, routing to the DAC while
    /// bit-perfect is active on macOS. Returns false when already at that end.
    @discardableResult
    func stepSliderVolume(direction: Int) -> Bool {
        if remoteSpeaker != nil {
            let next = min(max(volume + Double(direction) * 0.05, 0), 1)
            guard next != volume else { return false }
            volume = next
            return true
        }
        #if os(macOS)
        if dacVolumeActive {
            return dacVolumeController?.step(direction: direction) ?? false
        }
        #endif
        let next = min(max(volume + Double(direction) * 0.05, 0), 1)
        guard next != volume else { return false }
        volume = next
        return true
    }

    /// A little at a time, from a scroll over the slider.
    func nudgeSliderVolume(by change: Double) {
        guard !volumeSliderDisabled else { return }
        let next = min(max(sliderVolume + change, 0), 1)
        if next != sliderVolume { sliderVolume = next }
    }

    /// Mute restores the volume the slider sat at before it was muted, so
    /// unmuting never blasts full scale. While bit-perfect output owns the
    /// device the DAC's own mute (or its minimum level) is used instead.
    func toggleMute() {
        #if os(macOS)
        if dacVolumeActive, remoteSpeaker == nil {
            toggleDacMute()
            return
        }
        #endif
        if volume > 0 {
            lastAudibleVolume = volume
            volume = 0
        } else {
            volume = lastAudibleVolume > 0 ? lastAudibleVolume : 0.9
        }
    }

    /// Remote volume from Connect. Routes to the DAC while bit-perfect is
    /// active on macOS, to the receiver while casting, and to the app's own
    /// gain otherwise.
    func setRemoteVolume(_ level: Double) {
        let clamped = min(max(level, 0), 1)
        if remoteSpeaker != nil { volume = clamped; return }
        #if os(macOS)
        if dacVolumeActive {
            dacVolumeController?.setLevel(Float(clamped))
            return
        }
        #endif
        volume = clamped
    }
}

#if os(macOS)
extension PlaybackController {

    // ---- DAC controller state ----------------------------------------------
    // The stored properties (dacVolumeController, dacVolumeActive, etc.) live
    // in the main PlaybackController class — Swift extensions cannot hold
    // stored properties. This extension adds only the behaviour.

    /// Mute toggle for the DAC while bit-perfect is active. Uses the DAC's
    /// own mute control when it has one, else drops to the minimum level.
    func toggleDacMute() {
        dacVolumeController?.toggleMute()
    }

    // ---- Activation lifecycle -----------------------------------------------

    /// Called from the position timer: enters or leaves DAC-volume mode as
    /// the engine's exclusive bit-perfect output starts and stops, and moves
    /// to a new device when the engine's output device changes underneath.
    func updateDacVolumeActivity() {
        let device = outputDevice
        let shouldBeActive = device.bitPerfectActive && device.started
            && remoteSpeaker == nil && dolbyRenderer == nil

        if shouldBeActive && !dacVolumeActive {
            enterDacVolume(deviceName: device.name)
        } else if !shouldBeActive && dacVolumeActive {
            leaveDacVolume()
        } else if shouldBeActive && dacVolumeActive && device.name != dacVolumeDeviceName {
            // The engine moved to a different device mid-bit-perfect (a route
            // change). Re-bind, adopting the new DAC's level.
            leaveDacVolume()
            enterDacVolume(deviceName: device.name)
        }
    }

    /// Enters DAC-volume mode. Adopts the DAC's current level; writes nothing
    /// to the hardware, so entering never causes a loud jump.
    private func enterDacVolume(deviceName: String) {
        let deviceId = DacVolumeDeviceFinder.deviceId(named: deviceName)
        if deviceId == nil { debugLog.record("DAC volume: no CoreAudio device matches '\(deviceName)'") }
        let hardware: DacVolumeHardware = deviceId.map(CoreAudioDacVolumeHardware.init)
            ?? NoDacVolumeHardware()
        let controller = DacVolumeController(hardware: hardware)
        controller.onChange = { [weak self] in
            Task { @MainActor in self?.syncDacVolumeState() }
        }
        dacVolumeController = controller
        dacVolumeDeviceName = deviceName
        controller.activate()
        syncDacVolumeState()
        debugLog.record("DAC volume active on '\(deviceName)'")
    }

    /// Leaves DAC-volume mode. `volume` was never written while the DAC had the
    /// slider, so the app's own level simply applies again. It must not be set
    /// here: leaving because a cast began would send it to the receiver.
    private func leaveDacVolume() {
        dacVolumeController?.deactivate()
        dacVolumeController = nil
        dacVolumeDeviceName = ""
        syncDacVolumeState()
        debugLog.record("DAC volume inactive")
    }

    /// Copies the DAC controller's state into the observable mirror properties.
    private func syncDacVolumeState() {
        guard let controller = dacVolumeController else {
            dacVolumeActive = false
            dacVolumeLevel = 0
            dacVolumeDb = 0
            dacVolumeHasControl = false
            dacVolumeMuted = false
            return
        }
        dacVolumeActive = controller.active
        dacVolumeLevel = controller.level
        dacVolumeDb = controller.currentDb
        dacVolumeHasControl = controller.hasVolumeControl
        dacVolumeMuted = controller.muted
    }

    // ---- Sleep-timer fade ---------------------------------------------------

    /// Fades the DAC for the sleep timer while bit-perfect is active. The
    /// engine's own sleep gain is bypassed in bit-perfect mode, so without
    /// this the fade would be silent.
    func applyDacSleepFade(_ gain: Float) {
        guard dacVolumeActive else { return }
        dacVolumeController?.applyFade(gain)
    }

    /// Restores the DAC level after a sleep-timer fade is cancelled or the
    /// timer expires.
    func restoreDacAfterSleepFade() {
        guard dacVolumeActive else { return }
        dacVolumeController?.restoreAfterFade()
    }
}
#endif
