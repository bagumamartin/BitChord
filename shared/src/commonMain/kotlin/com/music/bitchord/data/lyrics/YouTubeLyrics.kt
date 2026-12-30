package com.music.bitchord.data.lyrics

import com.music.bitchord.data.innertube.Innertube
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull

/** Lyrics providers keyed to the exact video being played, not a fuzzy title match. */
object YouTubeMusicLyrics {

    suspend fun lyrics(videoId: String): List<LyricLineDto>? = withContext(Dispatchers.Default) {
        if (!isVideoId(videoId)) return@withContext null
        val next = try {
            Innertube.next(videoId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            return@withContext null
        }
        val target = lyricsBrowseTarget(next) ?: return@withContext null
        val page = try {
            Innertube.browse(target.browseId, target.params)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            return@withContext null
        }
        val shelf = page.objectsNamed("musicDescriptionShelfRenderer").firstOrNull()
            ?: return@withContext null
        val text = shelf["description"]?.youtubeStrings()?.joinToString("").orEmpty().trim()
        text.lineSequence()
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .map { LyricLineDto(timeMs = 0L, text = lyricText(it)) }
            .toList()
            .withoutDoubledGaps()
            .dropWhile { it.isGap }
            .dropLastWhile { it.isGap }
            .takeIf { it.isNotEmpty() }
    }
}

/** The Lyrics tab endpoint in a `next` response. */
internal data class LyricsBrowseTarget(val browseId: String, val params: String?)

/**
 * Finds the tab by YouTube's stable page type, not its localized title or position.
 * Unselectable tabs and positional fallbacks are deliberately ignored: either can
 * send the lyrics request to a different page.
 */
internal fun lyricsBrowseTarget(next: JsonObject): LyricsBrowseTarget? {
    for (tab in next.objectsNamed("tabRenderer")) {
        if (tab.containsKey("unselectable")) continue
        val endpoint = tab.objectsNamed("browseEndpoint").firstOrNull {
            it.browsePageType() == LYRICS_PAGE_TYPE
        } ?: continue
        val browseId = (endpoint["browseId"] as? JsonPrimitive)?.contentOrNull
            ?.takeIf { it.isNotBlank() } ?: continue
        return LyricsBrowseTarget(
            browseId = browseId,
            params = (endpoint["params"] as? JsonPrimitive)?.contentOrNull,
        )
    }
    return null
}

private const val LYRICS_PAGE_TYPE = "MUSIC_PAGE_TYPE_TRACK_LYRICS"

private fun JsonObject.browsePageType(): String? =
    ((this["browseEndpointContextSupportedConfigs"] as? JsonObject)
        ?.get("browseEndpointContextMusicConfig") as? JsonObject)
        ?.get("pageType")?.let { (it as? JsonPrimitive)?.contentOrNull }

/**
 * YouTube Music's own timed lyrics for the exact playing video.
 *
 * The flow mirrors ytmusicapi's `get_watch_playlist` followed by
 * `get_lyrics(timestamps=True)`: read the Lyrics tab browse id from `next`, then
 * browse that id as ANDROID_MUSIC 7.21.50. The mobile response stores
 * `timedLyricsData` at `timedLyricsModel.lyricsData`; each line has a `cueRange`
 * with millisecond start and end values.
 *
 * This source is all-or-nothing. If any entry lacks a cue range with parseable
 * millisecond endpoints, the response returns no lines here. [YouTubeMusicLyrics]
 * remains the separate untimed source, so a partial mobile payload cannot mask a genuinely
 * timed result or be advertised as one.
 */
object YouTubeMusicTimedLyrics {

    suspend fun lyrics(videoId: String): List<LyricLineDto>? = lyrics(
        videoId = videoId,
        next = { Innertube.next(it) },
        browse = { Innertube.mobileLyricsBrowse(it) },
    )

    /** Internal fixture seam; no global transport or client state is changed. */
    internal suspend fun lyrics(
        videoId: String,
        next: suspend (String) -> JsonObject,
        browse: suspend (String) -> JsonObject,
    ): List<LyricLineDto>? = withContext(Dispatchers.Default) {
        if (!isVideoId(videoId)) return@withContext null
        val nextResponse = try {
            next(videoId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            return@withContext null
        }
        val target = lyricsBrowseTarget(nextResponse) ?: return@withContext null
        val page = try {
            browse(target.browseId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            return@withContext null
        }
        parse(page).takeIf { it.isNotEmpty() }
    }

    /** Parses only the verified mobile response path, rejecting partial timing. */
    internal fun parse(response: JsonObject): List<LyricLineDto> {
        val data = response.objectAt("contents")
            .objectAt("elementRenderer")
            .objectAt("newElement")
            .objectAt("type")
            .objectAt("componentType")
            .objectAt("model")
            .objectAt("timedLyricsModel")
            .objectAt("lyricsData")
        val entries = data?.get("timedLyricsData") as? JsonArray ?: return emptyList()
        if (entries.isEmpty()) return emptyList()

        val lines = entries.map { element ->
            val obj = element as? JsonObject ?: return emptyList()
            val text = (obj["lyricLine"] as? JsonPrimitive)
                ?.takeIf { it.isString }?.contentOrNull?.trim().orEmpty()
            if (text.isEmpty()) return emptyList()
            val cueRange = obj["cueRange"] as? JsonObject ?: return emptyList()
            val startMs = (cueRange["startTimeMilliseconds"] as? JsonPrimitive)?.longOrNull
                ?: return emptyList()
            val endMs = (cueRange["endTimeMilliseconds"] as? JsonPrimitive)?.longOrNull
                ?: return emptyList()
            LyricLineDto(
                timeMs = startMs.coerceAtLeast(0L),
                text = lyricText(text),
                sungUntilMs = endMs.takeIf { it > startMs }?.coerceAtLeast(0L),
            )
        }
        return lines.sortedBy { it.timeMs }.withoutDoubledGaps().takeIf { all -> all.any { !it.isGap } }.orEmpty()
    }
}

/** Timed YouTube transcript/captions for the exact playing video. */
object YouTubeTranscriptLyrics {

    suspend fun lyrics(videoId: String): List<LyricLineDto>? = withContext(Dispatchers.Default) {
        if (!isVideoId(videoId)) return@withContext null
        val response = try {
            Innertube.transcript(videoId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            return@withContext null
        }
        response.objectsNamed("transcriptCueRenderer").mapNotNull { cue ->
            val start = (cue["startOffsetMs"] as? JsonPrimitive)?.longOrNull
                ?: return@mapNotNull null
            val text = cue["cue"]?.youtubeStrings()?.joinToString("").orEmpty()
                .trim(' ', '\n', '♪')
            text.takeIf { it.isNotEmpty() }?.let { LyricLineDto(timeMs = start, text = it) }
        }.sortedBy { it.timeMs }.toList().takeIf { it.isNotEmpty() }
    }
}

/** Eleven URL-safe characters; invalid ids are rejected before spending a request. */
internal fun isVideoId(value: String): Boolean = VIDEO_ID.matches(value)

private val VIDEO_ID = Regex("""[A-Za-z0-9_-]{11}""")

/** Every object with this key, at any depth. */
private fun JsonElement.objectsNamed(name: String): Sequence<JsonObject> = sequence {
    when (this@objectsNamed) {
        is JsonObject -> for ((key, value) in this@objectsNamed) {
            if (key == name && value is JsonObject) yield(value)
            yieldAll(value.objectsNamed(name))
        }
        is JsonArray -> for (value in this@objectsNamed) yieldAll(value.objectsNamed(name))
        else -> Unit
    }
}

private fun JsonElement?.objectAt(key: String): JsonObject? =
    (this as? JsonObject)?.get(key) as? JsonObject

/** Human-readable text from YouTube's `text`, `simpleText`, and `runs` shapes. */
internal fun JsonElement.youtubeStrings(): List<String> = when (this) {
    is JsonPrimitive ->
        if (isString) contentOrNull?.let(::listOf).orEmpty() else emptyList()
    is JsonArray -> flatMap { it.youtubeStrings() }
    is JsonObject -> {
        val direct = (this["text"] as? JsonPrimitive)?.contentOrNull
            ?: (this["simpleText"] as? JsonPrimitive)?.contentOrNull
        direct?.let(::listOf) ?: values.flatMap { it.youtubeStrings() }
    }
}
