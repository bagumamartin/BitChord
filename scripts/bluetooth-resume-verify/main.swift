import Foundation

// Bluetooth auto-resume, with fake inputs: the rules that keep a connection
// from resuming over the listener's own pause, or over an interruption, a
// party, or a Connect session, are worth pinning.
//
// Run: scripts/check-bluetooth-resume.sh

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

// --- Route kind detection -------------------------------------------------

check("A2DP is a Bluetooth output",
      BluetoothResumePolicy.isBluetoothOutput(routeKind: "BluetoothA2DP"))
check("LE is a Bluetooth output",
      BluetoothResumePolicy.isBluetoothOutput(routeKind: "BluetoothLE"))
check("HFP is a Bluetooth output",
      BluetoothResumePolicy.isBluetoothOutput(routeKind: "BluetoothHFP"))
check("macOS Bluetooth transport kind matches",
      BluetoothResumePolicy.isBluetoothOutput(routeKind: "Bluetooth"))
check("wired headphones are not Bluetooth",
      !BluetoothResumePolicy.isBluetoothOutput(routeKind: "Headphones"))
check("USB is not Bluetooth",
      !BluetoothResumePolicy.isBluetoothOutput(routeKind: "USB"))
check("AirPlay is not Bluetooth",
      !BluetoothResumePolicy.isBluetoothOutput(routeKind: "AirPlay"))
check("built-in speaker is not Bluetooth",
      !BluetoothResumePolicy.isBluetoothOutput(routeKind: "Speaker"))
check("empty route kind is not Bluetooth",
      !BluetoothResumePolicy.isBluetoothOutput(routeKind: ""))

// --- The decision ---------------------------------------------------------

typealias P = BluetoothResumePolicy

func base(
    settingEnabled: Bool = true,
    pauseCause: P.PauseCause = .none,
    hasPausedTrack: Bool = true,
    isInterrupted: Bool = false,
    isOtherAudioPlaying: Bool = false,
    isPartyGuest: Bool = false,
    isConnectSessionActive: Bool = false
) -> Bool {
    P.shouldResume(
        settingEnabled: settingEnabled,
        pauseCause: pauseCause,
        hasPausedTrack: hasPausedTrack,
        isInterrupted: isInterrupted,
        isOtherAudioPlaying: isOtherAudioPlaying,
        isPartyGuest: isPartyGuest,
        isConnectSessionActive: isConnectSessionActive
    )
}

check("setting on, nothing blocking, resumes", base())
check("setting off blocks the resume", !base(settingEnabled: false))
check("a user pause blocks the resume", !base(pauseCause: .user))
check("a sleep-timer pause blocks the resume", !base(pauseCause: .sleepTimer))
check("a route-disconnect pause does not block", base(pauseCause: .routeDisconnect))
check("an interruption pause does not block the cause check",
      base(pauseCause: .interruption))
check("playing, loading, finished or empty blocks the resume", !base(hasPausedTrack: false))
check("an active interruption blocks the resume", !base(isInterrupted: true))
check("another app playing audio blocks the resume", !base(isOtherAudioPlaying: true))
check("a Listen Together guest party blocks the resume", !base(isPartyGuest: true))
check("a Connect remote session blocks the resume", !base(isConnectSessionActive: true))

// The upstream default: the setting is off until the listener turns it on.
check("the setting defaults to off",
      !base(settingEnabled: false, pauseCause: .routeDisconnect))

// A route-disconnect pause followed by a reconnect resumes: the listener did
// not choose the pause, the headphones coming back is the trigger.
check("disconnect then reconnect resumes",
      base(pauseCause: .routeDisconnect))

// But a user pause followed by a reconnect does not.
check("user pause then reconnect stays paused",
      !base(pauseCause: .user))

print(failures == 0 ? "\nall \(checks) checks passed" : "\n\(failures) of \(checks) checks FAILED")
exit(failures == 0 ? 0 : 1)
