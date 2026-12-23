import Foundation

/// The decision of whether a newly-connected Bluetooth output should resume
/// playback, kept pure so the rules have a check
/// (scripts/check-bluetooth-resume.sh).
///
/// Upstream (`PlaybackService.resumeAfterBluetoothAudioConnects`) resumes when
/// the setting is on, the listener did not pause manually, a track is loaded,
/// and playback is not already running. This port adds the platform guards:
/// no audio interruption, no other app playing audio, no Listen Together party
/// the listener is a guest in, and no BitChord Connect remote session.
///
/// iOS limit: a suspended or terminated app gets no route notification, so
/// this only fires while BitChord is open or in the background.
enum BluetoothResumePolicy {
    /// Why playback is paused, if it is. The listener's own pause is the one
    /// that blocks a Bluetooth resume; a pause the system caused (the device
    /// disconnecting, an interruption) is not the listener's choice and must
    /// not block it.
    enum PauseCause: Equatable {
        /// The listener pressed pause — UI, remote command, widget, Siri,
        /// or a Connect remote control.
        case user
        /// The sleep timer fired.
        case sleepTimer
        /// The output device disconnected (e.g. headphones unplugged).
        case routeDisconnect
        /// An audio interruption (phone call, Siri) paused playback.
        case interruption
        /// Playback was never started, or stopped for another reason.
        case none
    }

    /// Whether a route kind string describes a Bluetooth audio output.
    ///
    /// iOS port types: `BluetoothA2DP`, `BluetoothLE`, `BluetoothHFP`.
    /// macOS transport kinds: `Bluetooth` (covers both Bluetooth and
    /// BluetoothLE; see `MacAudioRoutes.current()`).
    static func isBluetoothOutput(routeKind: String) -> Bool {
        routeKind.lowercased().contains("bluetooth")
    }

    /// Whether playback should resume. Every input is a snapshot taken at the
    /// moment the route change was delivered.
    static func shouldResume(
        settingEnabled: Bool,
        pauseCause: PauseCause,
        hasPausedTrack: Bool,
        isInterrupted: Bool,
        isOtherAudioPlaying: Bool,
        isPartyGuest: Bool,
        isConnectSessionActive: Bool
    ) -> Bool {
        guard settingEnabled else { return false }
        // A pause the listener asked for — from the UI, a remote command, the
        // widget, Siri, or the sleep timer — is respected. A pause caused by
        // the device disconnecting or by an interruption is not the listener's
        // choice and must not block the resume.
        if pauseCause == .user || pauseCause == .sleepTimer { return false }
        guard hasPausedTrack else { return false }
        guard !isInterrupted else { return false }
        guard !isOtherAudioPlaying else { return false }
        guard !isPartyGuest else { return false }
        guard !isConnectSessionActive else { return false }
        return true
    }
}
