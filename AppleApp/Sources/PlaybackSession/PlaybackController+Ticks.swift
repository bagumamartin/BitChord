import Foundation
import BitChordShared
import os
#if os(iOS)
import UIKit
#if DEBUG
import AVFoundation
#endif
#else
import AppKit
#endif

// The periodic ticks: sleep, history, scrobbling, listening and widgets.
extension PlaybackController {
    func tickSleep() {
        if smartMixInProgress {
            // The engine is the authority on whether the blend is still
            // running. A pause mid-blend freezes it, and the wall-clock timer
            // must not end the animation under a paused blend — so once the
            // engine reports the blend, the timer is disarmed and only the
            // engine ends it. The timer stays as a fallback for when the
            // engine never reports one (not started, or a route without it).
            if engine.mixState() != nil {
                mixFadeUntil = nil
            } else if mixFadeUntil == nil {
                finishSmartMix()
                return
            }
        }
        if let mixFadeUntil, Date() >= mixFadeUntil {
            finishSmartMix()
        }
    }

    /// The blend is over.
    private func finishSmartMix() {
        smartMixInProgress = false
        mixFadeUntil = nil
        // An upgrade that arrived during the ramp was shelved so it would
        // not cut the blend. The new song is on its own now.
        if let entry = current, QualityUpgrade.shelvedFor(entry.id) != nil {
            lookForBetterCopy(entry, codec: "", kbps: nerd?.kbps ?? 0)
        }
    }

    func tickHistory() {
        guard let id = historyVideoID else { return }
        PlaybackTrackerBridge.shared.onProgress(
            videoId: id,
            positionSeconds: Int64(position)
        )
    }

    func tickScrobble() {
        guard let current, duration > 0 else { return }
        let minDur = Double(PlatformSettings.shared.getInt(key: "scrobble_min_duration", default: 30))
        let pct = Double(PlatformSettings.shared.getFloat(key: "scrobble_delay_percent", default: 0.5))
        let maxDelay = Double(PlatformSettings.shared.getInt(key: "scrobble_delay_seconds", default: 180))
        let threshold = min(max(duration * pct, minDur), maxDelay)
        if !scrobbleArmed, position >= minDur {
            scrobbleArmed = true
        }
        if scrobbleArmed, !scrobbleSent, position >= threshold {
            ScrobbleBridge.shared.scrobble(
                artist: scrobbleArtist(for: current), title: current.title, album: current.albumName,
                durationSec: Swift.Int32(duration)
            )
            scrobbleSent = true
        }
        // Resonance keeps its own threshold: the percent the listener chose in
        // its settings, independent of the Last.fm/ListenBrainz delay above.
        // Once that much of the track has sounded the play counts, even when
        // the track is skipped before its end; the natural-end backstop covers
        // a track that never reaches the percent while playing.
        if !resonanceScrobbleSent {
            let percent = PlatformSettings.shared.getInt(key: "resonance_threshold_percent", default: 45)
            let thresholdMs = ResonanceManager.shared.thresholdMs(
                durationMs: Int64(duration * 1000), percent: percent
            )
            if thresholdMs >= 0, Int64(position * 1000) >= thresholdMs {
                ScrobbleBridge.shared.scrobbleResonance(
                    artist: scrobbleArtist(for: current), title: current.title, album: current.albumName,
                    durationSec: Swift.Int32(duration)
                )
                resonanceScrobbleSent = true
            }
        }
    }

    func tickListening() {
        guard let current else { return }
        ListeningStore.shared.onSample(
            id: current.id, title: current.title, artist: current.artist,
            album: current.albumName, albumId: current.albumId, artistId: current.artistId,
            art: current.thumbnailUrl, duration: duration
        )
    }

    func pauseForBackground() {
        if isPlaying || isBuffering { pausePlayback() }
    }
}
