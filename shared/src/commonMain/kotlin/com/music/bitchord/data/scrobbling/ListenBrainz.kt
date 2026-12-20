package com.music.bitchord.data.scrobbling

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.settings.AppSettings
import kotlinx.coroutines.CancellationException
import kotlin.time.Clock
import kotlin.time.ExperimentalTime

@OptIn(ExperimentalTime::class)
object ListenBrainz {
    private const val API = "https://api.listenbrainz.org/1/submit-listens"

    /** No HTTP answer at all: connection refused, timeout, DNS failure. */
    const val HTTP_TRANSPORT_FAILURE = -1

    private const val MIN_LISTEN_TIMESTAMP = 1_033_430_400L

    suspend fun playingNow(artist: String, title: String, album: String?, durationMs: Long, positionMs: Long) {
        submit("playing_now", artist, title, album, durationMs, positionMs, listenedAt = null)
    }

    suspend fun scrobble(artist: String, title: String, album: String?, durationMs: Long, listenedAtSec: Long) {
        submit("single", artist, title, album, durationMs, positionMs = 0, listenedAt = listenedAtSec)
    }

    /**
     * Submits one finished listen and reports the HTTP status.
     *
     * The durable queue ([ScrobbleRetry]) needs the status to tell a permanent
     * rejection (401/403: replace the token) from one worth retrying (5xx, a
     * rate limit, or no answer at all). The body carries `start_ms`/`end_ms`
     * like upstream's submit path, so a listen queued offline keeps the play's
     * real span rather than the moment it was finally delivered.
     */
    suspend fun submitListenStatus(
        token: String,
        artist: String,
        track: String,
        album: String?,
        durationMs: Long,
        startMs: Long,
        endMs: Long,
        listenedAtSeconds: Long,
    ): Int {
        if (token.isBlank()) return 401
        val listenedAt =
            if (listenedAtSeconds < MIN_LISTEN_TIMESTAMP) {
                Clock.System.now().epochSeconds
            } else {
                listenedAtSeconds
            }
        val durationPart = if (durationMs > 0) "\"duration_ms\":$durationMs," else ""
        val releasePart = if (album.isNullOrBlank()) "" else "\"release_name\":\"${esc(album)}\","
        val track =
            """{"listened_at":$listenedAt,"track_metadata":{"artist_name":"${esc(artist)}","track_name":"${esc(track)}",$releasePart"additional_info":{$durationPart"start_ms":$startMs,"end_ms":$endMs,"submission_client":"BitChord"}}}"""
        val body = """{"listen_type":"single","payload":[$track]}"""
        return try {
            val response =
                Http.postBytes(
                    API,
                    body.encodeToByteArray(),
                    "application/json",
                    headers = mapOf("Authorization" to "Token $token"),
                )
            response.status
        } catch (cancellation: CancellationException) {
            throw cancellation
        } catch (failure: Exception) {
            HTTP_TRANSPORT_FAILURE
        }
    }

    private suspend fun submit(
        type: String,
        artist: String,
        title: String,
        album: String?,
        durationMs: Long,
        positionMs: Long,
        listenedAt: Long?,
    ) {
        val token = AppSettings.listenBrainzToken.value
        if (token.isBlank()) return
        val durationPart = if (durationMs > 0) "\"duration_ms\":$durationMs," else ""
        val releasePart = if (album.isNullOrBlank()) "" else "\"release_name\":\"${esc(album)}\","
        val listened = if (listenedAt != null) "\"listened_at\":$listenedAt," else ""
        val track = """{$listened"track_metadata":{"artist_name":"${esc(artist)}","track_name":"${esc(title)}",$releasePart"additional_info":{${durationPart}"position_ms":$positionMs,"submission_client":"BitChord"}}}"""
        val body = """{"listen_type":"$type","payload":[$track]}"""
        runCatching {
            Http.postJson(
                API,
                body,
                headers = mapOf(
                    "Authorization" to "Token $token",
                    "Content-Type" to "application/json",
                ),
            )
        }
    }

    private fun esc(s: String): String = s.replace("\\", "\\\\").replace("\"", "\\\"")
}
