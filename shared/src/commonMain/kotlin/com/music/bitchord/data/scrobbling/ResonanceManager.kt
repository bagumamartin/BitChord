package com.music.bitchord.data.scrobbling

import com.music.bitchord.data.DebugLog as Log
import com.music.bitchord.data.http.Http
import kotlinx.coroutines.CancellationException
import kotlin.time.Clock
import kotlin.time.ExperimentalTime

/**
 * A Resonance server's scrobble endpoints.
 *
 * Resonance is self-hostable, so there is no fixed base URL: the listener
 * types their own server address, username and per-account API key into
 * settings, and everything here takes all three per call rather than caching
 * them. A credential rotation or a server move must never keep scrobbling to
 * the old place.
 *
 * The wire shape follows the native REST API (`/api/v1/openapi.json`):
 * `POST /api/v1/users/{name}/listens` stores one listen
 * (`{artist, track, album?, duration_ms?, listened_at?}`), and
 * `POST /api/v1/users/{name}/nowplaying` publishes the current track
 * (`{artist, track, album?, expires_in?}`). Both authenticate with the API
 * key as `Authorization: Bearer`. Like the ListenBrainz submit path, the
 * submission methods return the HTTP status so the durable queue
 * ([ScrobbleRetry]) can tell a rejected credential from a failure worth
 * retrying.
 *
 * Unlike upstream, the submission methods take plain track fields rather than
 * a `Song`: this port's playback layer hands the bridge strings, and the
 * primary-artist choice is already applied by the caller ([AppSettings]'s
 * single `scrobble_primary_artist` setting covers every service here).
 */
@OptIn(ExperimentalTime::class)
object ResonanceManager {
    private const val TAG = "ResonanceManager"

    /** No HTTP answer at all: connection refused, timeout, DNS failure. */
    const val HTTP_TRANSPORT_FAILURE = -1

    private const val MIN_LISTEN_TIMESTAMP = 1_033_430_400L
    private const val MAX_SERVER_LENGTH = 500

    /**
     * Normalises a user-typed server address to a bare `scheme://host[:port]`
     * base URL. Blank when there is nothing usable — callers treat that as
     * "not configured" rather than guessing a default, because silently
     * scrobbling to a server the listener never chose would leak their
     * listening history somewhere they never agreed to.
     */
    fun normalizeServer(raw: String?): String {
        val trimmed = raw?.trim().orEmpty()
        if (trimmed.isEmpty()) return ""
        var candidate = trimmed.trimEnd('/')
        if (!candidate.contains("://")) candidate = "https://$candidate"
        val schemeEnd = candidate.indexOf("://")
        val scheme = candidate.substring(0, schemeEnd).lowercase()
        if (scheme != "http" && scheme != "https") return ""
        val rest = candidate.substring(schemeEnd + 3)
        if (rest.isEmpty() || rest.contains(' ') || rest.contains('/')) return ""
        return "$scheme://$rest".take(MAX_SERVER_LENGTH)
    }

    fun isConfigured(server: String, username: String, apiKey: String): Boolean =
        normalizeServer(server).isNotEmpty() && username.trim().isNotEmpty() && apiKey.isNotEmpty()

    internal fun listensUrl(server: String, username: String): String =
        "${normalizeServer(server)}/api/v1/users/${UrlCodec.encode(username.trim())}/listens"

    internal fun nowPlayingUrl(server: String, username: String): String =
        "${normalizeServer(server)}/api/v1/users/${UrlCodec.encode(username.trim())}/nowplaying"

    internal fun profileUrl(server: String, username: String): String =
        "${normalizeServer(server)}/api/v1/users/${UrlCodec.encode(username.trim())}/profile"

    /**
     * The `listened_at` instant as RFC 3339, clamped away from implausible
     * values: nothing before 2005 is a real listen start, and a clock that
     * says 1970 is a clock that has not synced yet.
     */
    fun listenedAtIso(seconds: Long, nowSeconds: Long = Clock.System.now().epochSeconds): String {
        val clamped = if (seconds < MIN_LISTEN_TIMESTAMP) nowSeconds else seconds
        return iso8601Utc(clamped)
    }

    /**
     * How far into a track the scrobble fires: [percent] of [durationMs].
     *
     * Returns -1 when the duration is unknown — the caller keeps the
     * end-of-track scrobble as the backstop instead of guessing. Pure so the
     * arithmetic is unit-testable; the playback layer owns the timer.
     */
    fun thresholdMs(durationMs: Long, percent: Int): Long {
        if (durationMs <= 0) return -1
        return durationMs * percent.coerceIn(1, 100) / 100
    }

    /**
     * Publishes the current track as now-playing. Fire-and-forget by nature:
     * the state expires server-side, so a missed update costs nothing.
     */
    suspend fun submitPlayingNow(
        server: String,
        username: String,
        apiKey: String,
        artist: String,
        track: String,
        album: String?,
        positionMs: Long,
        durationMs: Long,
    ): Boolean {
        if (!isConfigured(server, username, apiKey)) return false
        // How long the now-playing state should live: the rest of the track,
        // falling back to a minute for tracks with no known duration.
        val remainingSeconds = ((durationMs - positionMs.coerceAtLeast(0L)) / 1000L).coerceIn(1L, 86400L)
        val expiresIn = if (durationMs > 0) remainingSeconds else 60L
        val bodyJson = buildString {
            append("{\"artist\":\"${escapeJson(artist)}\",")
            append("\"track\":\"${escapeJson(track)}\",")
            album?.takeIf { it.isNotBlank() }?.let { append("\"album\":\"${escapeJson(it)}\",") }
            append("\"expires_in\":$expiresIn}")
        }
        return post(apiKey, nowPlayingUrl(server, username), bodyJson, "nowplaying") in 200..299
    }

    /**
     * Submits one finished listen and reports the HTTP status.
     */
    suspend fun submitListen(
        server: String,
        username: String,
        apiKey: String,
        artist: String,
        track: String,
        album: String?,
        durationMs: Long?,
        listenedAtSeconds: Long,
    ): Int {
        if (!isConfigured(server, username, apiKey)) return 401
        val bodyJson = buildString {
            append("{\"artist\":\"${escapeJson(artist)}\",")
            append("\"track\":\"${escapeJson(track)}\",")
            album?.takeIf { it.isNotBlank() }?.let { append("\"album\":\"${escapeJson(it)}\",") }
            val ms = (durationMs ?: 0L).coerceAtLeast(0L)
            if (ms > 0) append("\"duration_ms\":$ms,")
            append("\"listened_at\":\"${listenedAtIso(listenedAtSeconds)}\"}")
        }
        return post(apiKey, listensUrl(server, username), bodyJson, "listen")
    }

    /**
     * Checks a server/username/API-key triple against the profile endpoint.
     * Used to verify credentials before saving them, so a typo surfaces in
     * the dialog rather than as silently absent scrobbles.
     */
    suspend fun checkCredentials(server: String, username: String, apiKey: String): Boolean {
        if (!isConfigured(server, username, apiKey)) return false
        return get(apiKey, profileUrl(server, username)) in 200..299
    }

    private suspend fun post(apiKey: String, url: String, bodyJson: String, label: String): Int {
        Log.d("$TAG: resonance $label: $url")
        return try {
            val response =
                Http.postBytes(
                    url,
                    bodyJson.encodeToByteArray(),
                    "application/json",
                    headers = mapOf("Authorization" to "Bearer $apiKey"),
                )
            if (response.status !in 200..299) {
                Log.w("$TAG: resonance $label failed: ${response.status}")
            }
            response.status
        } catch (cancellation: CancellationException) {
            throw cancellation
        } catch (failure: Exception) {
            Log.e("$TAG: resonance $label failed", failure)
            HTTP_TRANSPORT_FAILURE
        }
    }

    private suspend fun get(apiKey: String, url: String): Int {
        return try {
            val response =
                Http.getRaw(url, headers = mapOf("Authorization" to "Bearer $apiKey"))
            if (response.status !in 200..299) {
                Log.w("$TAG: resonance credential check failed: ${response.status}")
            }
            response.status
        } catch (cancellation: CancellationException) {
            throw cancellation
        } catch (failure: Exception) {
            Log.e("$TAG: resonance credential check failed", failure)
            HTTP_TRANSPORT_FAILURE
        }
    }

    internal fun escapeJson(s: String): String =
        buildString {
            for (c in s) {
                when (c) {
                    '\\' -> append("\\\\")
                    '"' -> append("\\\"")
                    '\n' -> append("\\n")
                    '\r' -> append("\\r")
                    '\t' -> append("\\t")
                    '\b' -> append("\\b")
                    '\u000C' -> append("\\f")
                    else -> if (c < ' ') {
                        append("\\u")
                        append(c.code.toString(16).padStart(4, '0'))
                    } else append(c)
                }
            }
        }

    /**
     * Epoch seconds to `yyyy-MM-dd'T'HH:mm:ss'Z'`, in pure Kotlin: there is no
     * `java.time.Instant` in common code and kotlinx-datetime is not a
     * dependency. The civil-from-days algorithm is Howard Hinnant's, and the
     * shape matches `Instant.toString()` for whole-second instants, which is
     * what the Resonance API expects.
     */
    internal fun iso8601Utc(epochSeconds: Long): String {
        val days = epochSeconds.floorDiv(86400L)
        val secs = epochSeconds - days * 86400L
        val z = days + 719468L
        val era = z.floorDiv(146097L)
        val doe = z - era * 146097L
        val yoe = (doe - doe / 1460L + doe / 36524L - doe / 146096L) / 365L
        val y = yoe + era * 400L
        val doy = doe - (365L * yoe + yoe / 4L - yoe / 100L)
        val mp = (5L * doy + 2L) / 153L
        val d = doy - (153L * mp + 2L) / 5L + 1L
        val m = mp + if (mp < 10L) 3L else -9L
        val year = y + if (m <= 2L) 1L else 0L
        val hh = secs / 3600L
        val mm = (secs % 3600L) / 60L
        val ss = secs % 60L
        return buildString {
            append(year.toString().padStart(4, '0'))
            append('-')
            append(m.toString().padStart(2, '0'))
            append('-')
            append(d.toString().padStart(2, '0'))
            append('T')
            append(hh.toString().padStart(2, '0'))
            append(':')
            append(mm.toString().padStart(2, '0'))
            append(':')
            append(ss.toString().padStart(2, '0'))
            append('Z')
        }
    }

    /** `Math.floorDiv` for common code: `/` truncates toward zero. */
    private fun Long.floorDiv(other: Long): Long {
        val q = this / other
        return if (this % other != 0L && (this < 0L) != (other < 0L)) q - 1 else q
    }
}
