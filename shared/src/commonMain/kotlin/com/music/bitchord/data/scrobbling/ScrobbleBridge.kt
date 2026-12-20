package com.music.bitchord.data.scrobbling

import com.music.bitchord.data.settings.AppSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlin.time.Clock
import kotlin.time.ExperimentalTime

@OptIn(ExperimentalTime::class)
object ScrobbleBridge {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    fun interface AuthCallback {
        fun onResult(ok: Boolean, message: String?)
    }

    fun lastFmAuthUrl(callback: AuthCallback) {
        scope.launch {
            val token = LastFM.getToken()
            if (token == null) {
                callback.onResult(false, "Need a Last.fm API key and secret in Settings.")
            } else {
                callback.onResult(true, LastFM.authUrl(token) + "\n$token")
            }
        }
    }

    fun lastFmComplete(token: String, callback: AuthCallback) {
        scope.launch {
            val session = LastFM.getSession(token)
            if (session == null) {
                callback.onResult(false, "Last.fm didn't return a session. Authorise the token first.")
            } else {
                AppSettings.setLastFmUsername(session.first)
                AppSettings.setLastFmSession(session.second)
                callback.onResult(true, session.first)
            }
        }
    }

    fun nowPlaying(artist: String, title: String, album: String?, durationSec: Int, positionMs: Long) {
        scope.launch {
            if (AppSettings.lastFmEnabled.value && AppSettings.lastFmNowPlaying.value) {
                runCatching { LastFM.updateNowPlaying(artist, title, album, durationSec) }
            }
            if (AppSettings.listenBrainzEnabled.value) {
                runCatching { ListenBrainz.playingNow(artist, title, album, durationSec * 1000L, positionMs) }
            }
            if (AppSettings.resonanceEnabled.value) {
                runCatching {
                    ResonanceManager.submitPlayingNow(
                        server = AppSettings.resonanceServer.value,
                        username = AppSettings.resonanceUsername.value,
                        apiKey = AppSettings.resonanceApiKey.value,
                        artist = artist,
                        track = title,
                        album = album,
                        positionMs = positionMs,
                        durationMs = durationSec * 1000L,
                    )
                }
            }
        }
    }

    /**
     * Queues one finished listen with Last.fm and ListenBrainz.
     *
     * The listen goes to the durable outbox ([ScrobbleRetry]) before anything
     * is sent: a failed request used to mean a lost scrobble, so a commute
     * with no signal lost the whole commute. Delivery, retry and backoff are
     * the outbox's problem now, and playback never waits on them. The
     * signature is unchanged from the fire-and-forget version so existing
     * call sites keep working.
     *
     * Resonance is deliberately not fanned out here: it fires at its own
     * percentage of the track ([AppSettings.resonanceThresholdPercent])
     * rather than the shared delay, so the playback layer submits it
     * separately through [scrobbleResonance].
     */
    fun scrobble(artist: String, title: String, album: String?, durationSec: Int) {
        scope.launch {
            val ts = Clock.System.now().epochSeconds
            if (AppSettings.lastFmEnabled.value && AppSettings.lastFmScrobble.value) {
                runCatching { ScrobbleRetry.submitLastFm(artist, title, album, durationSec, ts) }
            }
            if (AppSettings.listenBrainzEnabled.value) {
                runCatching { ScrobbleRetry.submitListenBrainz(artist, title, album, durationSec, ts) }
            }
        }
    }

    /**
     * Queues one finished Resonance listen, then starts delivery.
     *
     * Separate from [scrobble] because Resonance keeps its own scrobble
     * threshold; the settings are read at call time, so this is a no-op
     * whenever Resonance is switched off or not fully configured.
     */
    fun scrobbleResonance(artist: String, title: String, album: String?, durationSec: Int) {
        scope.launch {
            if (AppSettings.resonanceEnabled.value) {
                val ts = Clock.System.now().epochSeconds
                runCatching { ScrobbleRetry.submitResonance(artist, title, album, durationSec, ts) }
            }
        }
    }
}
