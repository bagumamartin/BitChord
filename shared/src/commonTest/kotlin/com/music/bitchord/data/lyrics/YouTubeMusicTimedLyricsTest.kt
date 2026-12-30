package com.music.bitchord.data.lyrics

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Fixtures for the mobile response path used by ytmusicapi's timed get_lyrics. */
class YouTubeMusicTimedLyricsTest {

    private val json = Json { ignoreUnknownKeys = true; isLenient = true }

    @Test
    fun `timed lines are parsed from timedLyricsModel lyricsData`() {
        val response = timedResponse(
            lyric("second line", startMs = 5700L, endMs = 7200L, id = 2),
            lyric("first line", startMs = 1240L, endMs = 3100L, id = 1),
        )

        val lines = YouTubeMusicTimedLyrics.parse(response)

        assertEquals(2, lines.size)
        assertEquals("first line", lines[0].text)
        assertEquals(1240L, lines[0].timeMs)
        assertEquals(3100L, lines[0].sungUntilMs)
        assertEquals("second line", lines[1].text)
        assertEquals(5700L, lines[1].timeMs)
    }

    @Test
    fun `a line of only notes is a break and is not repeated`() {
        val lines = YouTubeMusicTimedLyrics.parse(
            timedResponse(
                lyric("sung ♪", startMs = 1000L, endMs = 2000L, id = 1),
                lyric("♪", startMs = 3000L, endMs = 4000L, id = 2),
                lyric("♪ \uD83C\uDFB5", startMs = 5000L, endMs = 6000L, id = 3),
                lyric("sung again", startMs = 9000L, endMs = 9900L, id = 4),
            ),
        )
        assertEquals(listOf("sung ♪", "", "sung again"), lines.map { it.text })
        assertTrue(YouTubeMusicTimedLyrics.parse(timedResponse(lyric("♪", startMs = 0L, endMs = 9L, id = 1))).isEmpty())
    }

    @Test
    fun `any entry without cueRange rejects the whole timed result`() {
        val response = timedResponse(
            lyric("timed line"),
            lyric("untimed line", withCueRange = false),
        )

        assertTrue(YouTubeMusicTimedLyrics.parse(response).isEmpty())
    }

    @Test
    fun `a cueRange missing either endpoint rejects the whole timed result`() {
        assertTrue(YouTubeMusicTimedLyrics.parse(
            timedResponse(lyric("missing start", startMs = null)),
        ).isEmpty())
        assertTrue(YouTubeMusicTimedLyrics.parse(
            timedResponse(lyric("missing end", endMs = null)),
        ).isEmpty())
    }

    @Test
    fun `malformed entries are not partially accepted`() {
        val response = timedResponse(
            "\"not an object\"",
            lyric("valid line"),
        )

        assertTrue(YouTubeMusicTimedLyrics.parse(response).isEmpty())
    }

    @Test
    fun `an array outside the verified mobile path is not an answer`() {
        val response = json.parseToJsonElement(
            """{"timedLyricsData":[${lyric("wrong path")}]}""",
        ) as JsonObject

        assertTrue(YouTubeMusicTimedLyrics.parse(response).isEmpty())
    }

    @Test
    fun `an empty timedLyricsData array is not an answer`() {
        assertTrue(YouTubeMusicTimedLyrics.parse(timedResponse()).isEmpty())
    }

    @Test
    fun `lyrics tab is selected by page type and not title or position`() {
        val target = lyricsBrowseTarget(nextResponse())

        assertEquals("MPLYt_lyrics", target?.browseId)
        assertEquals("lyrics-params", target?.params)
    }

    @Test
    fun `fetch reads next then browses the selected lyrics id`() = runTest {
        var nextVideoId: String? = null
        var browsedId: String? = null

        val lines = YouTubeMusicTimedLyrics.lyrics(
            videoId = "dQw4w9WgXcQ",
            next = { id ->
                nextVideoId = id
                nextResponse()
            },
            browse = { id ->
                browsedId = id
                timedResponse(lyric("from mobile browse"))
            },
        )

        assertEquals("dQw4w9WgXcQ", nextVideoId)
        assertEquals("MPLYt_lyrics", browsedId)
        assertEquals("from mobile browse", lines?.single()?.text)
    }

    @Test
    fun `fetch returns null rather than an untimed fallback`() = runTest {
        val lines = YouTubeMusicTimedLyrics.lyrics(
            videoId = "dQw4w9WgXcQ",
            next = { nextResponse() },
            browse = { timedResponse(lyric("plain only", withCueRange = false)) },
        )

        assertNull(lines)
    }

    @Test
    fun `an invalid video id spends neither request`() = runTest {
        var called = false

        val lines = YouTubeMusicTimedLyrics.lyrics(
            videoId = "short",
            next = { called = true; error("unexpected next") },
            browse = { called = true; error("unexpected browse") },
        )

        assertNull(lines)
        assertFalse(called)
    }

    @Test
    fun `cancellation is not swallowed as a provider miss`() = runTest {
        assertFailsWith<CancellationException> {
            YouTubeMusicTimedLyrics.lyrics(
                videoId = "dQw4w9WgXcQ",
                next = { throw CancellationException("race loser") },
                browse = { error("unexpected browse") },
            )
        }
    }

    private fun timedResponse(vararg entries: String): JsonObject = json.parseToJsonElement(
        """{
          "contents": {
            "elementRenderer": {
              "newElement": {
                "type": {
                  "componentType": {
                    "model": {
                      "timedLyricsModel": {
                        "lyricsData": {
                          "timedLyricsData": [${entries.joinToString(",")}],
                          "sourceMessage": "Source: LyricFind"
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }""",
    ) as JsonObject

    private fun lyric(
        text: String,
        startMs: Long? = 1000L,
        endMs: Long? = 2000L,
        id: Int = 1,
        withCueRange: Boolean = true,
    ): String {
        if (!withCueRange) return """{"lyricLine":${JsonPrimitive(text)}}"""
        val start = startMs?.let { """"startTimeMilliseconds":"$it",""" }.orEmpty()
        val end = endMs?.let { """"endTimeMilliseconds":"$it",""" }.orEmpty()
        return """{"lyricLine":${JsonPrimitive(text)},"cueRange":{$start${end}"metadata":{"id":"$id"}}}"""
    }

    private fun nextResponse(): JsonObject = json.parseToJsonElement(
        """{
          "contents": {
            "singleColumnMusicWatchNextResultsRenderer": {
              "tabbedRenderer": {
                "watchNextTabbedResultsRenderer": {
                  "tabs": [
                    {
                      "tabRenderer": {
                        "title": "Lyrics",
                        "endpoint": { "browseEndpoint": ${browseEndpoint("MPLYwrong", "MUSIC_PAGE_TYPE_TRACK_RELATED")} }
                      }
                    },
                    {
                      "tabRenderer": {
                        "unselectable": true,
                        "endpoint": { "browseEndpoint": ${browseEndpoint("MPLYdisabled", LYRICS_PAGE_TYPE)} }
                      }
                    },
                    {
                      "tabRenderer": {
                        "endpoint": {
                          "browseEndpoint": ${browseEndpoint("MPLYt_lyrics", LYRICS_PAGE_TYPE, "lyrics-params")}
                        }
                      }
                    }
                  ]
                }
              }
            }
          }
        }""",
    ) as JsonObject

    private fun browseEndpoint(browseId: String, pageType: String, params: String? = null): String {
        val paramsJson = params?.let { ""","params":${JsonPrimitive(it)}""" }.orEmpty()
        return """{
          "browseId":${JsonPrimitive(browseId)}$paramsJson,
          "browseEndpointContextSupportedConfigs": {
            "browseEndpointContextMusicConfig": { "pageType":${JsonPrimitive(pageType)} }
          }
        }"""
    }

    private companion object {
        const val LYRICS_PAGE_TYPE = "MUSIC_PAGE_TYPE_TRACK_LYRICS"
    }
}
