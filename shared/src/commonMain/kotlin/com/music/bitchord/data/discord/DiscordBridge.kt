package com.music.bitchord.data.discord

import com.music.bitchord.data.http.Http
import com.music.bitchord.data.model.artworkAt
import com.music.bitchord.data.settings.AppSettings
import com.music.bitchord.data.settings.PlatformSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi
import kotlin.time.Clock
import kotlin.time.ExperimentalTime

/**
 * Discord Rich Presence payloads for the user gateway (same unofficial path
 * as upstream Kizzy). The live socket lives in Swift (`DiscordGateway`).
 */
@OptIn(ExperimentalTime::class)
object DiscordBridge {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true }
    /** Same application id as upstream so Discord keeps buttons and artwork on the card. */
    private const val APPLICATION_ID = "1411019391843172514"
    /** Large enough for the sleeve Discord draws; a row's own copy reads soft there. */
    private const val ART_PX = 480
    /** Renditions an old or low-resolution upload has no copy of. */
    private val MISSABLE_RENDITION = Regex("/(?:sddefault|hq720|maxresdefault)\\.([a-zA-Z0-9]+)$")

    /**
     * Who this app says it is to Discord: the web client in the browser that
     * signed in. The token belongs to that web session, and Discord revokes one
     * presented by another kind of client.
     */
    private const val KEY_USER_AGENT = "discord_user_agent"
    private const val DEFAULT_USER_AGENT =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)"

    /** The build upstream names; the external-assets endpoint wants one. */
    private const val CLIENT_BUILD_NUMBER = 352675

    val userAgent: String
        get() = PlatformSettings.getString(KEY_USER_AGENT, "").ifBlank { DEFAULT_USER_AGENT }

    /** Kept from the sign-in page, for every request the token is used in. */
    fun rememberUserAgent(value: String) = PlatformSettings.putString(KEY_USER_AGENT, value.trim())

    private val isPhone: Boolean get() = userAgent.contains("iPhone") || userAgent.contains("iPad")
    private val clientOs: String get() = if (isPhone) "iOS" else "Mac OS X"
    private val clientBrowser: String get() = if (isPhone) "Mobile Safari" else "Safari"

    private fun clientProperties(): String =
        """{"os":"$clientOs","browser":"$clientBrowser","device":"","browser_user_agent":${jsonStr(userAgent)},"release_channel":"stable","client_build_number":$CLIENT_BUILD_NUMBER}"""

    @OptIn(ExperimentalEncodingApi::class)
    private fun headers(token: String): Map<String, String> = mapOf(
        "Authorization" to token,
        "User-Agent" to userAgent,
        "X-Super-Properties" to Base64.encode(clientProperties().encodeToByteArray()),
    )

    fun interface TokenCallback {
        fun onResult(ok: Boolean, username: String?)
    }

    fun validateToken(token: String, callback: TokenCallback) {
        scope.launch {
            val user = runCatching {
                Http.getText(
                    "https://discord.com/api/v9/users/@me",
                    headers = headers(token),
                )
            }.getOrNull()
            val name = user?.let {
                runCatching {
                    json.parseToJsonElement(it).jsonObject["username"]?.jsonPrimitive?.content
                }.getOrNull()
            }
            if (name != null) {
                AppSettings.setDiscordToken(token)
                AppSettings.setDiscordUsername(name)
            }
            callback.onResult(name != null, name)
        }
    }

    fun identifyPayload(token: String): String =
        """{"op":2,"d":{"token":${jsonStr(token)},"properties":${clientProperties()},"compress":false,"intents":0}}"""

    fun interface ArtworkCallback {
        fun onResult(asset: String?)
    }

    /** Covers already registered with Discord, by address. */
    private val artworkAssets = MutableStateFlow<Map<String, String>>(emptyMap())

    /** The cover Discord can draw for [url]; null when it cannot reach one. */
    internal fun artworkFor(url: String?): String? {
        val sized = url?.artworkAt(ART_PX)?.takeIf { it.startsWith("http") } ?: return null
        // Discord fetches it with no fallback, so a video's cover goes at the
        // size every video has rather than one an old upload 404s on.
        val bare = sized.substringBefore('?')
        return if (MISSABLE_RENDITION.containsMatchIn(bare)) MISSABLE_RENDITION.replace(bare, "/hqdefault.$1") else sized
    }

    /** The registered asset for [url], when it has been asked for before. */
    fun cachedArtwork(url: String?): String? = artworkFor(url)?.let { artworkAssets.value[it] }

    /**
     * Register [url] with Discord and answer the asset a presence names it by.
     * The gateway draws no plain address: an image outside Discord has to go
     * through its external-assets endpoint first. Null on any failure, which
     * leaves the card with the application's own icon.
     */
    fun resolveArtwork(token: String, url: String?, callback: ArtworkCallback) {
        val image = artworkFor(url)
        if (image == null) {
            callback.onResult(null)
            return
        }
        scope.launch {
            val asset = artworkAssets.value[image] ?: runCatching {
                externalAsset(
                    Http.postJson(
                        "https://discord.com/api/v9/applications/$APPLICATION_ID/external-assets",
                        body = """{"urls":[${jsonStr(image)}]}""",
                        headers = headers(token),
                        timeoutMillis = 10_000,
                    ),
                )
            }.getOrNull()?.also { found -> artworkAssets.update { it + (image to found) } }
            callback.onResult(asset)
        }
    }

    /** `[{"external_asset_path":"external/…"}]` as the `mp:` name a presence uses. */
    internal fun externalAsset(response: String): String? = runCatching {
        json.parseToJsonElement(response).jsonArray.firstOrNull()?.jsonObject
            ?.get("external_asset_path")?.jsonPrimitive?.contentOrNull
            ?.takeIf { it.isNotBlank() }
            ?.let { "mp:$it" }
    }.getOrNull()

    fun presencePayload(
        title: String,
        artist: String,
        album: String?,
        positionMs: Long,
        durationMs: Long,
        speed: Float,
        videoId: String?,
        artwork: String?,
        audioQuality: String?,
    ): String {
        val swap = AppSettings.discordSwapTitle.value
        val detailsRaw = if (swap) artist else title
        val stateRaw = if (swap) title else artist
        val now = Clock.System.now().toEpochMilliseconds()
        val speedSafe = if (speed <= 0.01f) 1f else speed
        val start = now - (positionMs / speedSafe).toLong()
        val end = if (durationMs > 0) start + (durationMs / speedSafe).toLong() else start + 1
        val details = if (speedSafe != 1f) "$detailsRaw [${speedSafe}x]" else detailsRaw
        val activityName = AppSettings.discordActivityName.value.ifBlank { "BitChord" }
        val activityType = when (AppSettings.discordActivityType.value.lowercase()) {
            "playing" -> 0
            "streaming" -> 1
            "watching" -> 3
            "competing" -> 5
            else -> 2
        }
        val status = AppSettings.discordStatus.value.ifBlank { "online" }
        val displayType = if (AppSettings.discordUseDetails.value) 2 else 1
        val buttonLabels = buildList {
            if (AppSettings.discordButton1Visible.value) {
                add(
                    resolveVariables(
                        AppSettings.discordButton1Text.value.ifBlank { "Listen on YouTube Music" },
                        title, artist, album,
                    ),
                )
            }
            if (AppSettings.discordButton2Visible.value) {
                add(
                    resolveVariables(
                        AppSettings.discordButton2Text.value.ifBlank { "Visit BitChord" },
                        title, artist, album,
                    ),
                )
            }
        }
        val buttons = if (buttonLabels.isEmpty()) "" else {
            ""","buttons":[${buttonLabels.joinToString(",") { jsonStr(it) }}]"""
        }
        val assetFields = listOfNotNull(
            artwork?.let { """"large_image":${jsonStr(it)}""" },
            // The card's optional third line, which Discord takes as the
            // cover's own caption.
            audioQuality?.takeIf { it.isNotBlank() }?.let { """"large_text":${jsonStr(it)}""" },
        )
        val assets = if (assetFields.isEmpty()) "" else ""","assets":{${assetFields.joinToString(",")}}"""
        return """{"op":3,"d":{"since":$now,"status":${jsonStr(status)},"afk":false,"activities":[{"name":${jsonStr(activityName)},"type":$activityType,"details":${jsonStr(details)},"state":${jsonStr(stateRaw)},"status_display_type":$displayType,"timestamps":{"start":$start,"end":$end},"application_id":"$APPLICATION_ID"$assets$buttons}]}}"""
    }

    private fun resolveVariables(text: String, title: String, artist: String, album: String?): String =
        text
            .replace("{song_name}", title)
            .replace("{artist_name}", artist)
            .replace("{album_name}", album.orEmpty())

    fun heartbeatPayload(seq: Long): String = """{"op":1,"d":$seq}"""

    private fun jsonStr(s: String): String =
        "\"" + s.replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", " ") + "\""
}
