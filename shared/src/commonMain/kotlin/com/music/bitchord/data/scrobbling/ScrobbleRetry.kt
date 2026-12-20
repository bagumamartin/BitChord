package com.music.bitchord.data.scrobbling

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import com.music.bitchord.data.DebugLog as Log
import com.music.bitchord.data.settings.AppSettings
import com.music.bitchord.data.settings.PlatformSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.time.Clock
import kotlin.time.ExperimentalTime

/**
 * The app half of durable scrobbling.
 *
 * [ScrobbleOutbox] decides what to keep and when to retry; this object gives it
 * somewhere to keep it, turns a queued row into the provider call it stands
 * for, and comes back later for whatever is left. Playback hands work to
 * [submitLastFm], [submitListenBrainz] and [submitResonance] and never awaits
 * a network response.
 *
 * ## Account-specific by construction
 *
 * Every queued row carries the account it belongs to — the public Last.fm
 * username, or a fingerprint of the credential — and a drain only ever sends
 * rows whose account matches what is configured *now*. A listen queued under
 * one account is never delivered under another, and rows left behind by a
 * replaced credential or a sign-out are dropped rather than sent.
 *
 * ## Retry scheduling
 *
 * Upstream asks WorkManager to wake the process; there is no equivalent seam
 * in common code, so [scheduleRetry] does two things: it offers the delay to
 * [backgroundRetryScheduler] when the host has installed one (a BGTaskScheduler
 * request on iOS, say), and otherwise retries in-process after the backoff.
 * The queue itself is durable either way — a process death loses the timer,
 * not the listens, and the next [flush] (app launch, next scrobble) picks them
 * up.
 */
@OptIn(ExperimentalTime::class)
object ScrobbleRetry {
    private const val TAG = "ScrobbleRetry"
    private const val STORE_KEY = "bitchord_scrobble_outbox_pending"
    private const val RETRY_BACKOFF_MS = 30_000L
    private const val MIN_LISTEN_TIMESTAMP = 1_033_430_400L
    private const val RETRY_AFTER_RATE_LIMIT_MS = 15 * 60 * 1000L

    /** Its own scope: delivery must outlive a screen being torn down. */
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    private val outbox = ScrobbleOutbox(PreferencesStore())

    /**
     * Host-installed hook for true background retry, called with the delay in
     * milliseconds when a flush leaves listens behind. Null ships by default:
     * the in-process timer below covers a living process, and the durable
     * queue covers everything else.
     */
    var backgroundRetryScheduler: ((delayMs: Long) -> Unit)? = null

    private var retryJob: Job? = null

    /** The account a queued Last.fm listen belongs to, or "" when signed out. */
    fun lastFmAccount(): String {
        val username = AppSettings.lastFmUsername.value.trim()
        if (username.isNotEmpty()) return "lastfm:$username"
        val sessionKey = AppSettings.lastFmSession.value
        return if (sessionKey.isBlank()) "" else "lastfm:${ScrobbleOutbox.fingerprint(sessionKey)}"
    }

    /** The account a queued ListenBrainz listen belongs to, or "" when signed out. */
    fun listenBrainzAccount(): String {
        val token = AppSettings.listenBrainzToken.value
        return if (token.isBlank()) "" else "listenbrainz:${ScrobbleOutbox.fingerprint(token)}"
    }

    /**
     * The account a queued Resonance listen belongs to, or "" when unconfigured.
     *
     * The server, username and API key all identify the destination: a listen
     * queued for one server must never be delivered to another, so all three
     * feed the fingerprint rather than just the key.
     */
    fun resonanceAccount(): String {
        val server = ResonanceManager.normalizeServer(AppSettings.resonanceServer.value)
        val username = AppSettings.resonanceUsername.value.trim()
        val apiKey = AppSettings.resonanceApiKey.value
        if (server.isEmpty() || username.isEmpty() || apiKey.isBlank()) return ""
        return "resonance:${ScrobbleOutbox.fingerprint("$server\u0000$username\u0000$apiKey")}"
    }

    /**
     * Queues one Last.fm scrobble, then starts delivery.
     *
     * Suspending on the enqueue is deliberate: the listen is on disk before the
     * caller moves on, so a process death a moment later cannot lose it.
     */
    suspend fun submitLastFm(
        artist: String,
        track: String,
        album: String?,
        durationSeconds: Int?,
        timestampSeconds: Long,
    ) {
        val account = lastFmAccount()
        if (account.isBlank()) return
        val listenedAt = clampListenedAt(timestampSeconds)
        val queued =
            outbox.enqueue(
                PendingScrobble(
                    provider = ScrobbleProvider.LASTFM,
                    account = account,
                    artist = artist,
                    track = track,
                    album = album,
                    durationSeconds = durationSeconds,
                    timestampSeconds = timestampSeconds,
                    listenedAtSeconds = listenedAt,
                    startMs = timestampSeconds * 1000L,
                    endMs = timestampSeconds * 1000L,
                ),
            )
        if (queued) flushAsync() else scheduleRetry()
    }

    /** Queues one finished ListenBrainz listen, then starts delivery. */
    suspend fun submitListenBrainz(
        artist: String,
        track: String,
        album: String?,
        durationSeconds: Int?,
        timestampSeconds: Long,
    ) {
        val account = listenBrainzAccount()
        if (account.isBlank()) return
        val listenedAt = clampListenedAt(timestampSeconds)
        val queued =
            outbox.enqueue(
                PendingScrobble(
                    provider = ScrobbleProvider.LISTENBRAINZ,
                    account = account,
                    artist = artist,
                    track = track,
                    album = album,
                    durationSeconds = durationSeconds,
                    timestampSeconds = timestampSeconds,
                    listenedAtSeconds = listenedAt,
                    startMs = timestampSeconds * 1000L,
                    endMs = timestampSeconds * 1000L,
                ),
            )
        if (queued) flushAsync() else scheduleRetry()
    }

    /** Queues one finished Resonance listen, then starts delivery. */
    suspend fun submitResonance(
        artist: String,
        track: String,
        album: String?,
        durationSeconds: Int?,
        timestampSeconds: Long,
    ) {
        val account = resonanceAccount()
        if (account.isBlank()) return
        val listenedAt = clampListenedAt(timestampSeconds)
        val queued =
            outbox.enqueue(
                PendingScrobble(
                    provider = ScrobbleProvider.RESONANCE,
                    account = account,
                    artist = artist,
                    track = track,
                    album = album,
                    durationSeconds = durationSeconds,
                    timestampSeconds = timestampSeconds,
                    listenedAtSeconds = listenedAt,
                    startMs = timestampSeconds * 1000L,
                    endMs = timestampSeconds * 1000L,
                ),
            )
        if (queued) flushAsync() else scheduleRetry()
    }

    /** Starts a delivery pass without blocking the caller. */
    fun flushAsync() {
        scope.launch { flush() }
    }

    /**
     * Delivers everything that is due, then schedules whatever is left.
     *
     * Reads the accounts at call time rather than caching them: the user may
     * have switched or signed out since the queue was written, and a listen
     * must never be submitted under an account it does not belong to.
     */
    suspend fun flush() = deliveryMutex.withLock { deliverDue() }

    private val deliveryMutex = Mutex()

    private suspend fun deliverDue() {
        val lastFm =
            if (AppSettings.lastFmEnabled.value && AppSettings.lastFmScrobble.value) {
                lastFmAccount()
            } else {
                ""
            }
        val listenBrainz =
            if (AppSettings.listenBrainzEnabled.value) listenBrainzAccount() else ""
        val resonance =
            if (AppSettings.resonanceEnabled.value) resonanceAccount() else ""
        val accounts =
            buildSet {
                if (lastFm.isNotBlank()) add(lastFm)
                if (listenBrainz.isNotBlank()) add(listenBrainz)
                if (resonance.isNotBlank()) add(resonance)
            }

        // Leftovers from a replaced credential or a sign-out that raced the
        // cleanup: not deliverable, and not something to keep on disk.
        outbox.retainAccounts(accounts)
        if (accounts.isEmpty()) return

        val result =
            outbox.drain(accounts) { event ->
                deliver(event)
            }
        if (result.sent > 0 || result.dropped > 0) {
            Log.d("$TAG: scrobble drain: sent=${result.sent} dropped=${result.dropped} retrying=${result.retrying}")
        }
        if (result.remaining > 0) scheduleRetry()
    }

    /** Number of listens still waiting, for diagnostics. */
    suspend fun pendingCount(): Int = outbox.pendingCount()

    /** Sign-out: the listens belong to the account that just left. */
    fun clearLastFm() {
        scope.launch { outbox.clearProvider(ScrobbleProvider.LASTFM) }
    }

    fun clearListenBrainz() {
        scope.launch { outbox.clearProvider(ScrobbleProvider.LISTENBRAINZ) }
    }

    fun clearResonance() {
        scope.launch { outbox.clearProvider(ScrobbleProvider.RESONANCE) }
    }

    fun clearAll() {
        scope.launch {
            outbox.clearProvider(ScrobbleProvider.LASTFM)
            outbox.clearProvider(ScrobbleProvider.LISTENBRAINZ)
            outbox.clearProvider(ScrobbleProvider.RESONANCE)
        }
    }

    private suspend fun deliver(event: PendingScrobble): ScrobbleDelivery =
        when (event.provider) {
            ScrobbleProvider.LASTFM ->
                classifyLastFm(
                    LastFM.scrobbleStatus(
                        artist = event.artist,
                        track = event.track,
                        album = event.album,
                        timestampSec = event.timestampSeconds,
                        durationSec = event.durationSeconds,
                    ),
                )

            ScrobbleProvider.LISTENBRAINZ -> {
                val token = AppSettings.listenBrainzToken.value
                if (token.isBlank()) {
                    // Signed out between the drain starting and this row.
                    ScrobbleDelivery.Permanent("signed out")
                } else {
                    classifyListenBrainz(
                        ListenBrainz.submitListenStatus(
                            token = token,
                            artist = event.artist,
                            track = event.track,
                            album = event.album,
                            durationMs = (event.durationSeconds ?: 0).coerceAtLeast(0) * 1000L,
                            startMs = event.startMs,
                            endMs = event.endMs,
                            listenedAtSeconds = event.listenedAtSeconds,
                        ),
                    )
                }
            }

            ScrobbleProvider.RESONANCE -> {
                val server = AppSettings.resonanceServer.value
                val username = AppSettings.resonanceUsername.value
                val apiKey = AppSettings.resonanceApiKey.value
                if (!ResonanceManager.isConfigured(server, username, apiKey)) {
                    // Disconnected or reconfigured between the drain starting
                    // and this row: there is nowhere to send this.
                    ScrobbleDelivery.Permanent("signed out")
                } else {
                    classifyResonance(
                        ResonanceManager.submitListen(
                            server = server,
                            username = username,
                            apiKey = apiKey,
                            artist = event.artist,
                            track = event.track,
                            album = event.album,
                            durationMs = (event.durationSeconds ?: 0).coerceAtLeast(0) * 1000L,
                            listenedAtSeconds = event.listenedAtSeconds,
                        ),
                    )
                }
            }
        }

    /**
     * Turns a Last.fm status into a retry decision.
     *
     * The code is either Last.fm's own error code (parsed out of the response
     * body) or an HTTP status, and [LastFM.HTTP_TRANSPORT_FAILURE] when no
     * answer arrived. The distinction that matters is whether waiting can ever
     * help: a bad session key or a suspended API key cannot be fixed by
     * retrying, while a service outage or a rate limit can.
     */
    internal fun classifyLastFm(code: Int): ScrobbleDelivery =
        when {
            code in 200..299 -> ScrobbleDelivery.Sent
            code == LastFM.HTTP_TRANSPORT_FAILURE -> ScrobbleDelivery.Transient("no response")
            code == 29 || code == 429 ->
                ScrobbleDelivery.Transient("rate limited", RETRY_AFTER_RATE_LIMIT_MS)
            code == 408 || code in 500..599 -> ScrobbleDelivery.Transient("HTTP $code")
            code == 8 || code == 11 || code == 16 ->
                ScrobbleDelivery.Transient("Last.fm error $code")
            code == 4 || code == 9 || code == 10 || code == 13 || code == 26 ->
                ScrobbleDelivery.Permanent("Last.fm error $code")
            code in 400..499 -> ScrobbleDelivery.Permanent("HTTP $code")
            else -> ScrobbleDelivery.Permanent("Last.fm error $code")
        }

    /**
     * Turns an HTTP status into a retry decision for ListenBrainz.
     *
     * A negative code is [ListenBrainz.HTTP_TRANSPORT_FAILURE]: the request
     * never got an answer, which is the definition of "try again".
     */
    internal fun classifyListenBrainz(code: Int): ScrobbleDelivery =
        when {
            code in 200..299 -> ScrobbleDelivery.Sent
            code == ListenBrainz.HTTP_TRANSPORT_FAILURE -> ScrobbleDelivery.Transient("no response")
            code == 429 -> ScrobbleDelivery.Transient("rate limited", RETRY_AFTER_RATE_LIMIT_MS)
            code == 401 || code == 403 -> ScrobbleDelivery.Permanent("token rejected")
            code == 408 || code in 500..599 -> ScrobbleDelivery.Transient("HTTP $code")
            code in 400..499 -> ScrobbleDelivery.Permanent("HTTP $code")
            else -> ScrobbleDelivery.Transient("HTTP $code")
        }

    /**
     * Turns a Resonance HTTP status into a retry decision.
     *
     * A 401/403/404 means the server, username or API key is wrong — retrying
     * the same request cannot help, and the listener has to fix the settings.
     * A 400 is a malformed listen; anything else 4xx is permanent for the same
     * reason. Timeouts, rate limits and server errors are worth retrying.
     */
    internal fun classifyResonance(code: Int): ScrobbleDelivery =
        when {
            code in 200..299 -> ScrobbleDelivery.Sent
            code == ResonanceManager.HTTP_TRANSPORT_FAILURE ->
                ScrobbleDelivery.Transient("no response")
            code == 429 -> ScrobbleDelivery.Transient("rate limited", RETRY_AFTER_RATE_LIMIT_MS)
            code == 401 || code == 403 || code == 404 ->
                ScrobbleDelivery.Permanent("credential rejected")
            code == 408 || code in 500..599 -> ScrobbleDelivery.Transient("HTTP $code")
            code in 400..499 -> ScrobbleDelivery.Permanent("HTTP $code")
            else -> ScrobbleDelivery.Transient("HTTP $code")
        }

    private fun scheduleRetry() {
        val scheduler = backgroundRetryScheduler
        if (scheduler != null) {
            runCatching { scheduler(RETRY_BACKOFF_MS) }
                .onFailure { Log.w("$TAG: could not schedule scrobble retry: ${it.message}") }
            return
        }
        // In-process fallback: good while the app lives, and harmless when it
        // does not — the queue is on disk either way.
        if (retryJob?.isActive == true) return
        retryJob =
            scope.launch {
                delay(RETRY_BACKOFF_MS)
                flush()
            }
    }

    /**
     * Nothing before 2005 is a real listen start, and a clock that says 1970 is
     * a clock that has not synced yet. Last.fm and ListenBrainz both reject
     * those, so they are replaced with "now" exactly once, when queuing.
     */
    private fun clampListenedAt(seconds: Long): Long {
        if (seconds >= MIN_LISTEN_TIMESTAMP) return seconds
        return Clock.System.now().epochSeconds
    }

    /**
     * The queue's home: one opaque blob in ordinary preferences, the same seam
     * every other setting uses. Upstream keeps it in a dedicated prefs file
     * with a synchronous commit; `NSUserDefaults` writes through before
     * returning, which is the same guarantee the enqueue relies on.
     */
    private class PreferencesStore : ScrobbleStore {
        override fun read(): String? =
            PlatformSettings.getString(STORE_KEY, "").ifEmpty { null }

        override fun write(text: String) {
            PlatformSettings.putString(STORE_KEY, text)
        }
    }
}
