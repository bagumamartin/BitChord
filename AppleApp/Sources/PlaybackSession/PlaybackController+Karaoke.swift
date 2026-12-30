import Foundation
import BitChordShared

// Karaoke: real stem separation with four levels, or the vocals alone on a
// device too slow or too small for that, and its interplay with Automix.
extension PlaybackController {
    /// A persisted Karaoke level, clamped to 0…1 with its default when the
    /// stored value is missing or not finite.
    nonisolated static func storedKaraokeLevel(key: String, default defaultValue: Float) -> Float {
        let stored = PlatformSettings.shared.getFloat(key: key, default: defaultValue)
        return stored.isFinite ? min(max(stored, 0), 1) : defaultValue
    }

    /// Turns Karaoke on or off. On: its model is downloaded only now,
    /// on demand; Automix stops (its preference is kept). Off: the model is
    /// unloaded and Automix comes back if the listener wants it.
    func setKaraokeEnabled(_ on: Bool) {
        guard on != karaokeEnabled else { return }
        if on {
            KaraokeDevice.shared.startAgain()
            karaokeEnabled = true
            karaokeExplanation = nil
            prepareKaraokeModel()
            applyKaraokeToEngine()
            applySingToEngine()
            // Under Karaoke nothing is mixed, as upstream: stop any blend in
            // flight and re-arm the queue without an Automix plan. The
            // automixEnabled preference itself is untouched.
            try? engine.cancelAutomixProcessing()
            syncEngineQueueNext()
            startKaraokePolling()
        } else {
            karaokeEnabled = false
            karaokeExplanation = nil
            stopKaraokePolling()
            applyKaraokeToEngine()
            applySingToEngine()
            configureKaraokeModelPath("")
            if automixEnabled { syncEngineQueueNext() }
        }
    }

    /// Sets one of the four stem levels and persists it.
    func updateKaraokeLevel(stem: KaraokeStem, value: Float) {
        let clamped = value.isFinite ? min(max(value, 0), 1) : 1
        switch stem {
        case .vocals:
            karaokeVocals = clamped
            PlatformSettings.shared.putFloat(key: "karaoke_vocals", value: clamped)
        case .drums:
            karaokeDrums = clamped
            PlatformSettings.shared.putFloat(key: "karaoke_drums", value: clamped)
        case .bass:
            karaokeBass = clamped
            PlatformSettings.shared.putFloat(key: "karaoke_bass", value: clamped)
        case .other:
            karaokeOther = clamped
            PlatformSettings.shared.putFloat(key: "karaoke_other", value: clamped)
        }
        applyKaraokeToEngine()
    }

    /// The four levels back to their defaults: vocals 0.2, the rest 1.0.
    func resetKaraokeLevels() {
        updateKaraokeLevel(stem: .vocals, value: 0.2)
        updateKaraokeLevel(stem: .drums, value: 1.0)
        updateKaraokeLevel(stem: .bass, value: 1.0)
        updateKaraokeLevel(stem: .other, value: 1.0)
    }

    func karaokeLevel(stem: KaraokeStem) -> Float {
        switch stem {
        case .vocals: return karaokeVocals
        case .drums: return karaokeDrums
        case .bass: return karaokeBass
        case .other: return karaokeOther
        }
    }

    private func applyKaraokeToEngine() {
        // With the vocals alone all the music is one part, and has no slider.
        let stems = KaraokeDevice.shared.engine == .stems
        try? engine.setKaraoke(
            enabled: karaokeEnabled,
            vocals: karaokeVocals,
            drums: stems ? karaokeDrums : 1,
            bass: stems ? karaokeBass : 1,
            other: stems ? karaokeOther : 1
        )
    }

    /// Gives the engine the model this device runs Karaoke on, downloading it
    /// first if it has to: the engine waits, and the sheet shows progress.
    private func prepareKaraokeModel() {
        let store = AutomixModelStore.shared
        let model = KaraokeDevice.shared.engine.model
        if store.status(of: model).isInstalled {
            configureKaraokeModelPath(store.installedPath(model) ?? "")
        } else {
            configureKaraokeModelPath("")
            store.start(model, allowMetered: AutomixModelsPolicy.allowMetered)
        }
    }

    /// Configures the graph only when the path actually changed:
    /// reconfiguring reloads the model on the inference thread.
    private func configureKaraokeModelPath(_ path: String) {
        guard path != karaokeConfiguredPath else { return }
        karaokeConfiguredPath = path
        _ = configureKaraokeModel(modelPath: path)
    }

    /// Watches the engine's Karaoke status while it is on: publishes it,
    /// picks up a model that finished downloading, and settles the
    /// device verdict on the speed the engine measured over its first windows.
    private func startKaraokePolling() {
        stopKaraokePolling()
        karaokePollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let reading = self.engine.karaokeStatus()
                self.karaokeStatus = reading.status
                self.karaokeSpeed = reading.speed
                let store = AutomixModelStore.shared
                let device = KaraokeDevice.shared
                if store.status(of: device.engine.model).isInstalled {
                    self.configureKaraokeModelPath(store.installedPath(device.engine.model) ?? "")
                }
                if reading.speed > 0, device.engine == .stems, device.verdict == .unknown,
                   device.record(speed: reading.speed) == .tooSlow {
                    // On with the vocals alone.
                    self.prepareKaraokeModel()
                    self.applyKaraokeToEngine()
                    #if os(iOS)
                    store.remove(.stems)
                    self.karaokeExplanation = String(localized: "This device is too slow to split every instrument, so Karaoke now changes only the vocals.")
                    #else
                    self.karaokeExplanation = String(localized: "This Mac is too busy to split every instrument, so Karaoke now changes only the vocals.")
                    #endif
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func stopKaraokePolling() {
        karaokePollTask?.cancel()
        karaokePollTask = nil
        karaokeStatus = .off
        karaokeSpeed = 0
    }
}

/// The four parts Karaoke splits a song into, each with its own slider.
enum KaraokeStem: CaseIterable, Identifiable {
    case vocals
    case drums
    case bass
    case other

    var id: String { rawValue }

    var rawValue: String {
        switch self {
        case .vocals: return "vocals"
        case .drums: return "drums"
        case .bass: return "bass"
        case .other: return "other"
        }
    }

    var label: String {
        switch self {
        case .vocals: return String(localized: "Vocals")
        case .drums: return String(localized: "Drums")
        case .bass: return String(localized: "Bass")
        case .other: return String(localized: "Other")
        }
    }
}
