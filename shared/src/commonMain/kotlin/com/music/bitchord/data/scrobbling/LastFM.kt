package com.music.bitchord.data.scrobbling

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.settings.AppSettings
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

object LastFM {
    const val ENDPOINT = "https://ws.audioscrobbler.com/2.0/"

    /** No HTTP answer at all: connection refused, timeout, DNS failure. */
    const val HTTP_TRANSPORT_FAILURE = -1

    private val json = Json { ignoreUnknownKeys = true; isLenient = true }

    suspend fun getToken(): String? {
        val body = call("auth.getToken") ?: return null
        return json.parseToJsonElement(body).jsonObject["token"]?.jsonPrimitive?.contentOrNull
    }

    fun authUrl(token: String): String {
        val key = AppSettings.lastFmApiKey.value
        return "https://www.last.fm/api/auth/?api_key=$key&token=$token"
    }

    suspend fun getSession(token: String): Pair<String, String>? {
        val body = call("auth.getSession", mapOf("token" to token)) ?: return null
        val session = json.parseToJsonElement(body).jsonObject["session"] as? JsonObject ?: return null
        val key = session["key"]?.jsonPrimitive?.contentOrNull ?: return null
        val name = session["name"]?.jsonPrimitive?.contentOrNull ?: return null
        return name to key
    }

    suspend fun updateNowPlaying(artist: String, track: String, album: String?, durationSec: Int?) {
        val extra = mutableMapOf("artist" to artist, "track" to track)
        if (!album.isNullOrBlank()) extra["album"] = album
        if (durationSec != null && durationSec > 0) extra["duration"] = durationSec.toString()
        call("track.updateNowPlaying", extra, signedSession = true)
    }

    suspend fun scrobble(artist: String, track: String, album: String?, timestampSec: Long, durationSec: Int?) {
        val extra = mutableMapOf(
            "artist" to artist,
            "track" to track,
            "timestamp" to timestampSec.toString(),
        )
        if (!album.isNullOrBlank()) extra["album"] = album
        if (durationSec != null && durationSec > 0) extra["duration"] = durationSec.toString()
        call("track.scrobble", extra, signedSession = true)
    }

    /**
     * Submits one scrobble and reports a status the durable queue
     * ([ScrobbleRetry]) can classify: 2xx when Last.fm accepted it, Last.fm's
     * own error code when the answer names one, the HTTP status otherwise, and
     * [HTTP_TRANSPORT_FAILURE] when no answer arrived at all.
     *
     * A separate path from [scrobble] rather than a change to it: the existing
     * fire-and-forget callers keep their shape, and the queue gets the one
     * thing it cannot infer from a body alone — whether waiting can ever help.
     * Last.fm's own code wins over the HTTP status because a refusal arrives
     * as HTTP 403 *and* a JSON body naming why, and the status alone cannot
     * tell a bad session from a suspended key.
     */
    suspend fun scrobbleStatus(
        artist: String,
        track: String,
        album: String?,
        timestampSec: Long,
        durationSec: Int?,
    ): Int {
        val apiKey = AppSettings.lastFmApiKey.value
        val secret = AppSettings.lastFmSecret.value
        if (apiKey.isBlank() || secret.isBlank()) return 10
        val sessionKey = AppSettings.lastFmSession.value
        if (sessionKey.isBlank()) return 9
        val params = mutableMapOf(
            "method" to "track.scrobble",
            "api_key" to apiKey,
            "artist" to artist,
            "track" to track,
            "timestamp" to timestampSec.toString(),
            "sk" to sessionKey,
        )
        if (!album.isNullOrBlank()) params["album"] = album
        if (durationSec != null && durationSec > 0) params["duration"] = durationSec.toString()
        val sigBase = params.entries.sortedBy { it.key }.joinToString("") { it.key + it.value } + secret
        params["api_sig"] = Md5.hex(sigBase)
        params["format"] = "json"
        val body =
            params.entries.joinToString("&") { (key, value) ->
                "${UrlCodec.encode(key)}=${UrlCodec.encode(value)}"
            }
        return try {
            val response =
                Http.postBytes(ENDPOINT, body.encodeToByteArray(), "application/x-www-form-urlencoded")
            val text = response.body?.decodeToString().orEmpty()
            lastFmErrorCode(text) ?: response.status
        } catch (cancellation: CancellationException) {
            throw cancellation
        } catch (failure: Exception) {
            HTTP_TRANSPORT_FAILURE
        }
    }

    /** Last.fm's own error code when the response body names one, else null. */
    private fun lastFmErrorCode(body: String): Int? {
        if (!body.contains("\"error\"")) return null
        return runCatching {
            json.parseToJsonElement(body).jsonObject["error"]?.jsonPrimitive?.intOrNull
        }.getOrNull()
    }

    private suspend fun call(
        method: String,
        extra: Map<String, String> = emptyMap(),
        signedSession: Boolean = false,
    ): String? {
        val apiKey = AppSettings.lastFmApiKey.value
        val secret = AppSettings.lastFmSecret.value
        if (apiKey.isBlank() || secret.isBlank()) return null
        val params = mutableMapOf(
            "method" to method,
            "api_key" to apiKey,
        )
        params.putAll(extra)
        if (signedSession) {
            val sk = AppSettings.lastFmSession.value
            if (sk.isBlank()) return null
            params["sk"] = sk
        }
        val sigBase = params.entries.sortedBy { it.key }.joinToString("") { it.key + it.value } + secret
        params["api_sig"] = Md5.hex(sigBase)
        params["format"] = "json"
        return runCatching { Http.postForm(ENDPOINT, params) }.getOrNull()
    }
}
