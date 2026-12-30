import SwiftUI

// What the player's own buttons say when they are pressed. Most are a glyph
// with no words that changes something the listener only hears later, or never
// if a setting stands in the way. The controller itself stays quiet: Connect
// and restoring a session use the same calls with nobody pressing anything.
extension PlaybackController {
    private var toast: ToastCenter { .shared }

    func toggleShuffleSayingSo() {
        toggleShuffle()
        toast.queueNotice(shuffleEnabled ? String(localized: "Shuffle on") : String(localized: "Shuffle off"))
    }

    func cycleRepeatSayingSo() {
        cycleRepeat()
        switch repeatMode {
        case .off: toast.queueNotice(String(localized: "Repeat off"))
        case .one: toast.queueNotice(String(localized: "Repeat one"))
        case .all where autoplayEnabled: toast.show(String(localized: "Repeat all. AutoPlay waits while it is on."), kind: .info)
        case .all: toast.queueNotice(String(localized: "Repeat all"))
        }
    }

    func toggleAutoplaySayingSo() {
        toggleAutoplay()
        if autoplayEnabled, repeatMode == .all {
            toast.show(String(localized: "Repeat all. AutoPlay waits while it is on."), kind: .info)
        } else {
            toast.queueNotice(autoplayEnabled ? String(localized: "AutoPlay on") : String(localized: "AutoPlay off"))
        }
    }

    func toggleAutomixSayingSo() {
        toggleAutomix()
        if !automixEnabled {
            toast.queueNotice(String(localized: "AutoMix off"))
        } else if let reason = settingsAudioReadout.processingBypass {
            toast.show(String(localized: "AutoMix is on, but not for this song. \(reason)"), kind: .info)
        } else {
            toast.queueNotice(String(localized: "AutoMix on, blends tracks together"))
        }
    }

    #if os(iOS)
    func toggleMixWithOtherAudioSayingSo() {
        setMixWithOtherAudio(!mixWithOtherAudio)
        toast.show(
            mixWithOtherAudio
                ? String(localized: "Playing alongside other apps. iOS may hide the Lock Screen controls.")
                : String(localized: "Other apps pause when BitChord plays."),
            kind: .info
        )
    }
    #endif

    func startSleepSayingSo(minutes: Int) {
        startSleep(minutes: minutes)
        toast.show(String(localized: "Sleep timer set for \(minutes) minutes"), kind: .info)
    }

    func startSleepAfterTrackSayingSo() {
        startSleepAfterTrack()
        toast.show(String(localized: "Music stops after this song"), kind: .info)
    }

    func cancelSleepSayingSo() {
        cancelSleep()
        toast.queueNotice(String(localized: "Sleep timer off"))
    }

    func upgradeQualitySayingSo() {
        // Asking again reloads the song, so not when nothing can be asked.
        if OfflinePlaybackPolicy.isEnabled {
            toast.show(OfflinePlaybackPolicy.unavailableMessage, kind: .failure)
        } else if !NetworkQuality.shared.connected {
            toast.show(String(localized: "Waiting for a connection."), kind: .failure)
        } else {
            upgradeQuality()
            toast.show(String(localized: "Finding better quality"), kind: .info)
        }
    }

    func revertToOriginalSayingSo() {
        revertToOriginal()
        toast.show(String(localized: "Playing the original version"), kind: .info)
    }
}
