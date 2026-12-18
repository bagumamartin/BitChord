package com.music.bitchord.data.lyrics

import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class SpicyLyricsTest {

    @Test
    fun `parses syllable payload in floating-point seconds with sub-word merging duets and background vocals`() {
        val raw = """
            {
              "Body": {
                "Type": "Syllable",
                "StartTime": 0,
                "EndTime": 14.5,
                "Content": [
                  {
                    "Type": "Gap",
                    "StartTime": 0,
                    "EndTime": 1.2
                  },
                  {
                    "Type": "Vocal",
                    "OppositeAligned": false,
                    "Lead": {
                      "StartTime": 1.2,
                      "EndTime": 3.8,
                      "Syllables": [
                        { "Text": "Hel", "StartTime": 1.2, "EndTime": 1.5, "IsPartOfWord": true },
                        { "Text": "lo", "StartTime": 1.5, "EndTime": 1.9, "IsPartOfWord": false },
                        { "Text": "world", "StartTime": 2.1, "EndTime": 3.8, "IsPartOfWord": false }
                      ]
                    },
                    "Background": [
                      {
                        "StartTime": 2.4,
                        "EndTime": 3.6,
                        "Syllables": [
                          { "Text": "ooh", "StartTime": 2.4, "EndTime": 3.6, "IsPartOfWord": false }
                        ]
                      }
                    ]
                  },
                  {
                    "Type": "Vocal",
                    "OppositeAligned": true,
                    "Lead": {
                      "StartTime": 4.0,
                      "EndTime": 5.5,
                      "Syllables": [
                        { "Text": "Reply", "StartTime": 4.0, "EndTime": 5.5, "IsPartOfWord": false }
                      ]
                    }
                  }
                ]
              }
            }
        """.trimIndent()

        val lines = SpicyLyrics.parse(raw)?.filterNot { it.isGap }
        assertNotNull(lines)
        assertEquals(2, lines.size)

        val first = lines[0]
        assertEquals(1_200L, first.timeMs)
        assertEquals("Hello world", first.text)
        assertEquals(LyricAlignment.Start, first.alignment)
        assertEquals(2, first.words.size)
        assertEquals(LyricWordDto(1_200L, 1_900L, "Hello"), first.words[0])
        assertEquals(LyricWordDto(2_100L, 3_800L, "world"), first.words[1])

        val bg = first.background
        assertNotNull(bg)
        assertEquals(2_400L, bg.timeMs)
        assertEquals("ooh", bg.text)
        assertEquals(listOf(LyricWordDto(2_400L, 3_600L, "ooh")), bg.words)

        val second = lines[1]
        assertEquals(4_000L, second.timeMs)
        assertEquals("Reply", second.text)
        assertEquals(LyricAlignment.End, second.alignment)
    }

    @Test
    fun `parses camelCase syllable payload encoded in integer milliseconds`() {
        val raw = """
            {
              "type": "Syllable",
              "startTime": 0,
              "endTime": 203450,
              "content": [
                {
                  "type": "Vocal",
                  "oppositeAligned": false,
                  "lead": {
                    "startTime": 1200,
                    "endTime": 4500,
                    "syllables": [
                      { "startTime": 1200, "endTime": 1800, "text": "Ex", "isPartofWord": true },
                      { "startTime": 1800, "endTime": 2400, "text": "ample", "isPartofWord": false },
                      { "startTime": 3200, "endTime": 4500, "text": "lyric", "isPartofWord": false }
                    ]
                  }
                }
              ]
            }
        """.trimIndent()

        val lines = SpicyLyrics.parse(raw)?.filterNot { it.isGap }
        assertNotNull(lines)
        assertEquals(1, lines.size)
        assertEquals(1_200L, lines[0].timeMs)
        assertEquals("Example lyric", lines[0].text)
        assertEquals(
            listOf(
                LyricWordDto(1_200L, 2_400L, "Example"),
                LyricWordDto(3_200L, 4_500L, "lyric"),
            ),
            lines[0].words,
        )
    }

    @Test
    fun `parses line-synced payload`() {
        val raw = """
            {
              "Type": "Line",
              "Content": [
                { "Text": "First line", "StartTime": 12.5, "EndTime": 16.0, "OppositeAligned": false },
                { "Text": "Second line", "StartTime": 16.5, "EndTime": 20.25, "OppositeAligned": true }
              ]
            }
        """.trimIndent()

        val lines = SpicyLyrics.parse(raw)?.filterNot { it.isGap }
        assertNotNull(lines)
        assertEquals(2, lines.size)
        assertEquals(12_500L, lines[0].timeMs)
        assertEquals(16_000L, lines[0].sungUntilMs)
        assertEquals("First line", lines[0].text)
        assertTrue(lines[0].words.isEmpty())
        assertEquals(LyricAlignment.Start, lines[0].alignment)
        assertEquals(16_500L, lines[1].timeMs)
        assertEquals(20_250L, lines[1].sungUntilMs)
        assertEquals(LyricAlignment.End, lines[1].alignment)
    }

    @Test
    fun `parses static payload`() {
        val raw = """
            {
              "Type": "Static",
              "Lines": [
                { "Text": "Line one" },
                { "Text": "" },
                { "Text": "Line two" }
              ]
            }
        """.trimIndent()

        val lines = SpicyLyrics.parse(raw)
        assertNotNull(lines)
        assertEquals(2, lines.size)
        assertEquals(0L, lines[0].timeMs)
        assertEquals("Line one", lines[0].text)
        assertEquals(0L, lines[1].timeMs)
        assertEquals("Line two", lines[1].text)
    }

    @Test
    fun `normalizes pasted bearer keys`() {
        assertEquals("sl_sk_abc123", normalizeSpicyLyricsApiKey("  sl_sk_abc123  "))
        assertEquals("sl_sk_abc123", normalizeSpicyLyricsApiKey("Bearer sl_sk_abc123"))
        assertEquals("sl_sk_abc123", normalizeSpicyLyricsApiKey("bearer   sl_sk_abc123 "))
    }

    @Test
    fun `returns null immediately without a configured key`() = runBlocking {
        val result = SpicyLyrics.lyricsWithKey(
            title = "Starboy",
            artist = "The Weeknd",
            durationMs = 230_000L,
            isrc = "USUG11600976",
            key = "   ",
        )
        assertNull(result)
    }
}
