import AVFoundation
import BitChordShared

/// Background audio session (spec §3.2). iOS needs `.playback` + activation
/// for lock-screen / Control Center continuity; macOS has no AVAudioSession.
///
/// ## Why activation is awaited rather than fired and forgotten
///
/// It used to spawn a detached `setActive` and return. That raced the engine:
/// `PlaybackController.init` scheduled the activation, and
/// `startEngineIfNeeded` scheduled `engine.start()` as a *second* detached task,
/// with nothing ordering them. On iOS the engine's output is a RemoteIO audio
/// unit, and a unit that starts while the session is still inactive is never
/// pulled by the audio daemon. The ring then fills to capacity in about eight
/// seconds, `render_available` stops decoding, and the whole track downloads
/// in silence — until the deferred activation lands and the backlog bursts out.
/// That is the "shows as playing, no sound, then one stutter" report, and
/// because activation eventually won the race, the *next* track played fine.
///
/// The ordering is now explicit instead of probabilistic: no output stream is
/// built before the session is up.
///
/// ## Why the session's format is reported back
///
/// On iOS the session owns the hardware format. cpal's `default_output_config()`
/// reports the RemoteIO unit's opinion, and when the two disagree the unit can
/// fail to start without an error worth reading. Handing the engine the
/// session's own numbers makes the two agree by construction.
enum AudioSessionManager {
    private static let sessionQueue = DispatchQueue(label: "app.bitchord.BitChord.audio-session")
    private static let readiness = AudioSessionReadiness()

    /// Successful activation, invalidated on deactivation/interruption/reset.
    /// A valid hardware format alone does not mean the session is active.
    static var isActive: Bool {
        #if os(iOS)
        readiness.isActive
        #else
        true
        #endif
    }

    /// Whether another app is currently playing audio. iOS only; macOS has no
    /// equivalent session-level flag.
    static var isOtherAudioPlaying: Bool {
        #if os(iOS)
        AVAudioSession.sharedInstance().isOtherAudioPlaying
        #else
        false
        #endif
    }

    private static func record(_ event: String) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let message = "audio session \(event) category=\(session.category.rawValue) "
            + "mode=\(session.mode.rawValue) options=\(session.categoryOptions.rawValue) "
            + "policy=\(session.routeSharingPolicy.rawValue) "
            + "active=\(isActive) otherAudio=\(session.isOtherAudioPlaying) "
            + String(format: "outputDelay=%.3f ioBuffer=%.3f", session.outputLatency, session.ioBufferDuration)
        PlaybackDebugLog.shared.record(message)
        NSLog("[BitChord] %@", message)
        #endif
    }

    /// The format the session settled on, or `nil` on macOS (where cpal's device
    /// choice stands) and on iOS when the session reported an unusable format.
    struct Format: Equatable {
        let rate: Double
        let channels: UInt32
    }

    /// Activates the playback session and reports the format it settled on.
    ///
    /// Idempotent, and cheap when the session is already what it should be. The
    /// category is set every time because it is the documented pairing to do with
    /// activation, and `setCategory` is not the expensive one.
    ///
    /// `setActive(_:)` can synchronously talk to the audio daemon, and it is
    /// documented as unsafe on the main thread — the system logs exactly that
    /// when it happens. The async form is the one that warning asks for, and it
    /// is also the correct one here for a second reason: activation blocks on
    /// whatever else holds the session, and a queue that must wait for that
    /// before it can push its first buffer is a queue that stutters on the first
    /// track after a cold start. Every caller reaches here from a detached task,
    /// so the work is never on the main thread in the first place.
    /// Coexistence is determined only by the user's mixing preference. Native
    /// Now Playing prominence must never silently change the audio policy.
    @discardableResult
    static func activate(preferredSampleRate: Double? = nil, restartRouting: Bool = false) async throws -> Format? {
        #if os(macOS)
        _ = await HeadphoneRouting.shared.acquire(allowSwitching: !PlatformSettings.shared.getBoolean(key: "prefer_usb_dac", default: false), restart: restartRouting)
        #endif
        return try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async {
                do {
                    continuation.resume(returning: try activateSynchronously(
                        preferredSampleRate: preferredSampleRate
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

#if os(iOS)
    static let mixingKey = "mix_with_other_audio"
    /// Off until the listener asks for it: iOS gives the Lock Screen and
    /// Control Center controls to an app whose audio does not mix (#35).
    static var mixesWithOtherAudio: Bool {
        PlatformSettings.shared.getBoolean(key: mixingKey, default: false)
    }
#endif

    private static func activateSynchronously(preferredSampleRate: Double?) throws -> Format? {
#if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try readiness.activate {
                // Playback already supports AirPlay and Bluetooth A2DP without
                // the category options intended for play-and-record sessions.
                let mixing = mixesWithOtherAudio
                let options: AVAudioSession.CategoryOptions = mixing ? [.mixWithOthers] : []
                // Long-form routing rejects mixWithOthers with OSStatus -50.
                // Use the default routing policy when the user wants mixing;
                // playback still supports AirPlay and Bluetooth with that policy.
                let policy: AVAudioSession.RouteSharingPolicy = mixing ? .default : .longFormAudio
                if session.category != .playback || session.mode != .default || session.categoryOptions != options || session.routeSharingPolicy != policy {
                    try session.setCategory(.playback, mode: .default, policy: policy, options: options)
                }
                let outputKind = session.currentRoute.outputs.first?.portType.rawValue ?? ""
                let effectivePreferredRate = LosslessRoute.cappedLosslessSampleRate(
                    routeKind: outputKind,
                    requested: preferredSampleRate
                )
                if PlatformSettings.shared.getBoolean(
                    key: "match_source_sample_rate", default: true
                ), let effectivePreferredRate,
                   session.preferredSampleRate != effectivePreferredRate {
                    // A preference is a request, not a promise: read sampleRate
                    // after activation and give that actual value to the engine.
                    do {
                        try session.setPreferredSampleRate(effectivePreferredRate)
                    } catch {
                        record("preferred output rate \(effectivePreferredRate) Hz rejected (nonfatal): \(error)")
                    }
                }
                // Switching to another app must not underrun RemoteIO: ask
                // for a comfortable music-playback IO buffer (~1024 frames at
                // 44.1 kHz) when the session settled on a tiny foreground
                // default. Nonfatal — some routes reject the request.
                if session.preferredIOBufferDuration < 0.020 {
                    do {
                        try session.setPreferredIOBufferDuration(0.023)
                    } catch {
                        record("preferred IO buffer duration 0.023 s rejected (nonfatal): \(error)")
                    }
                }
                try session.setActive(true)
            }
            record("activation succeeded")
        } catch {
            record("activation failed: \(error)")
            throw error
        }
        // `currentRoute` rather than the session: the session has no channel
        // count of its own, the output it is currently routed through does, and
        // that is the number the audio unit has to agree with. A route with no
        // outputs means nothing is plugged in — reported as "no format" so the
        // engine asks the device instead of guessing.
        //
        // Note: on iOS built-in speakers and standard headphones,
        // `portDescription.channels` is nil (it is only non-nil for
        // multi-channel USB devices). Use `session.outputNumberOfChannels`
        // first, falling back to 2 channels.
        let hardwareChannels = session.outputNumberOfChannels
        let routeChannels = session.currentRoute.outputs.first?.channels?.count ?? 0
        let channels = hardwareChannels > 0
            ? hardwareChannels
            : (routeChannels > 0 ? routeChannels : (session.currentRoute.outputs.isEmpty ? 0 : 2))

        // One line that separates "the mix was silent" from "the mix never
        // reached the speaker". `outputVolume` is the *system* volume for this
        // session: a zero here silences a perfectly healthy engine.
        //
        // The options and other-audio flags help diagnose interruptions that
        // happen outside the engine. An interruption is a gap the engine's
        // counters cannot show: the output ring can be full and the callback
        // punctual while the system takes the audio away underneath both.
        let output = session.currentRoute.outputs.first
        NSLog("[BitChord] audio session %@",
              "category=\(session.category.rawValue) mode=\(session.mode.rawValue) "
              + "options=\(session.categoryOptions.rawValue) volume=\(session.outputVolume) "
              + "policy=\(session.routeSharingPolicy.rawValue) "
              + "route=\(output.map { "\($0.portType.rawValue)/\($0.portName)" } ?? "none") "
              + "rate=\(session.sampleRate) ch=\(channels) "
              + "otherAudio=\(session.isOtherAudioPlaying) "
              + "shouldSilenceSecondary=\(session.secondaryAudioShouldBeSilencedHint)")

        guard channels > 0, session.sampleRate > 0 else { return nil }
        return Format(rate: session.sampleRate, channels: UInt32(channels))
#else
        return nil
#endif
    }

    /// Deactivates the playback session and notifies other audio apps that
    /// they may resume or take back exclusive hardware access.
    static func deactivate(notifyOthers: Bool = true) async {
        #if os(macOS)
        await HeadphoneRouting.shared.release()
        #endif
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                deactivateSynchronously(notifyOthers: notifyOthers)
                continuation.resume()
            }
        }
    }

    private static func deactivateSynchronously(notifyOthers: Bool) {
#if os(iOS)
        readiness.invalidate()
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: notifyOthers ? [.notifyOthersOnDeactivation] : [])
            record(notifyOthers ? "deactivated (.notifyOthersOnDeactivation)" : "deactivated (without notification)")
        } catch {
            record("deactivation failed: \(error)")
        }
#endif
    }

    /// Watches the session for output-route changes and calls `handler` on each.
    ///
    /// Returns the observer tokens; the caller holds them for as long as it
    /// wants the callbacks, and the observers die with them.
    ///
    /// cpal already sees the *device* half of a route change and rebuilds the
    /// audio unit itself. What it cannot do is re-activate the session, because
    /// the session is the app's — and a unit built while the session is down is
    /// never pulled by the audio daemon, which is silent in exactly the way a
    /// working engine is not. So this is the half only the app can supply.
    ///
    /// `.oldDeviceUnavailable` is the one that matters most: it is what putting
    /// AirPods down looks like, and it leaves the previous unit pointing at a
    /// device that has gone.
    @discardableResult
    static func observeRouteChanges(
        _ handler: @escaping () -> Void,
        onOldDeviceUnavailable: (() -> Void)? = nil,
        onBluetoothDeviceAvailable: (() -> Void)? = nil
    ) -> [NSObjectProtocol] {
#if os(iOS)
        let center = NotificationCenter.default
        let token = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
            else { return }
            switch reason {
            case .oldDeviceUnavailable:
                NSLog("[BitChord] audio route device unavailable (e.g. headphones unplugged)")
                onOldDeviceUnavailable?()
                handler()
            case .newDeviceAvailable:
                NSLog("[BitChord] audio route changed (reason %d)", raw)
                // The same headphones coming back must count each time; the
                // controller debounces a connection reported twice.
                if let port = AVAudioSession.sharedInstance().currentRoute.outputs.first,
                   BluetoothResumePolicy.isBluetoothOutput(routeKind: port.portType.rawValue) {
                    onBluetoothDeviceAvailable?()
                }
                handler()
            case .routeConfigurationChange, .categoryChange, .override:
                NSLog("[BitChord] audio route changed (reason %d)", raw)
                handler()
            default:
                break
            }
        }
        return [token]
#else
        return [MacAudioRoutes(changed: handler, disconnected: onOldDeviceUnavailable, bluetoothConnected: onBluetoothDeviceAvailable)]
#endif
    }

    static func observeSpatialCapabilities(_ handler: @escaping (Bool?) -> Void) -> [NSObjectProtocol] {
        #if os(iOS)
        return [NotificationCenter.default.addObserver(forName: AVAudioSession.spatialPlaybackCapabilitiesChangedNotification,
            object: nil, queue: .main) { notification in
                handler((notification.userInfo?[AVAudioSessionSpatialAudioEnabledKey] as? NSNumber)?.boolValue)
            }]
        #else
        return []
        #endif
    }

    /// Observes audio session interruptions (phone calls, Siri, other apps).
    ///
    /// When an interruption begins, the audio hardware is reclaimed; the app
    /// pauses playback and deactivates its session. When the interruption ends,
    /// `shouldResume` dictates whether playback should automatically resume.
    @discardableResult
    static func observeInterruptions(
        began: @escaping () -> Void,
        ended: @escaping (_ shouldResume: Bool) -> Void
    ) -> [NSObjectProtocol] {
#if os(iOS)
        let center = NotificationCenter.default
        let token = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw)
            else { return }
            switch type {
            case .began:
                readiness.invalidate()
                record("interrupted")
                began()
            case .ended:
                let optionRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionRaw)
                    .contains(.shouldResume)
                ended(shouldResume)
            @unknown default:
                break
            }
        }
        return [token]
#else
        _ = began
        _ = ended
        return []
#endif
    }

    /// Watches the session for the events that take the audio away without the
    /// engine's own counters moving: interruptions, requests to silence
    /// secondary audio, and a media-services reset.
    ///
    /// This is the blind spot that makes "using a page stutters the music" hard
    /// to diagnose. Everything on our side can look healthy at the same moment —
    /// output ring full, callback punctual, no underruns, no rebuilds — because
    /// the sound was never ours to lose: the system ducked it, interrupted it, or
    /// asked us to stand down for something else. None of that reached the log,
    /// and cpal handles the interruption stop/resume pair internally without
    /// reporting it.
    ///
    /// A page-scoped stutter can come from keyboard or other system audio.
    /// iOS's advisory that another app wants the primary audio slot — Siri, a
    /// navigation prompt, an alert.
    ///
    /// The hint lets the caller lower volume under a primary audio prompt.
    ///
    /// Separate from [observeSessionEvents], which formats the same notification
    /// into a log line: this one carries the value a caller can act on.
    @discardableResult
    static func observeSecondaryAudioSilence(
        _ handler: @escaping (Bool) -> Void
    ) -> [NSObjectProtocol] {
#if os(iOS)
        let session = AVAudioSession.sharedInstance()
        return [NotificationCenter.default.addObserver(
            forName: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: nil,
            queue: .main
        ) { _ in
            // Read from the session rather than the notification's userInfo:
            // the hint's payload has changed shape across releases, and the
            // session property is the same answer in one documented place.
            handler(session.secondaryAudioShouldBeSilencedHint)
        }]
#else
        return []
#endif
    }

    @discardableResult
    static func observeSessionEvents(_ handler: @escaping (String) -> Void) -> [NSObjectProtocol] {
#if os(iOS)
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        var tokens: [NSObjectProtocol] = []

        tokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            let began = AVAudioSession.InterruptionType(rawValue: raw) == .began
            let optionRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionRaw)
                .contains(.shouldResume)
            handler("audio interruption \(began ? "began" : "ended") shouldResume=\(shouldResume)")
        })

        tokens.append(center.addObserver(
            forName: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: nil,
            queue: .main
        ) { _ in
            handler("secondary-audio hint: otherAudio=\(session.isOtherAudioPlaying) "
                    + "shouldSilence=\(session.secondaryAudioShouldBeSilencedHint)")
        })

        tokens.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { _ in
            readiness.invalidate()
            record("media services were reset")
            handler("audio media services were reset")
        })

        return tokens
#else
        _ = handler
        return []
#endif
    }
}
