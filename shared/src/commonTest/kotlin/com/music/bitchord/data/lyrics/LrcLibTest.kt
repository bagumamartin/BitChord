package com.music.bitchord.data.lyrics

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** LRCLIB submission parsing and the capability advertised in Settings. */
class LrcLibTest {

    @Test
    fun `enhanced lrc word stamps are parsed into timed words`() {
        val raw = "[00:01.24]<00:01.24>Is <00:01.30>this <00:01.53>real <00:01.80>life"

        val lines = LrcLib.parseSyncedLyrics(raw)

        assertNotNull(lines)
        val line = lines.single()
        assertTrue(line.isWordSynced)
        assertEquals(4, line.words.size)
        assertEquals("Is", line.words[0].text)
        assertEquals(1240L, line.words[0].startMs)
        assertEquals(1300L, line.words[0].endMs)
        assertEquals("life", line.words[3].text)
        assertEquals(1800L, line.words[3].startMs)
    }

    @Test
    fun `enhanced lrc offset applies to line and word timings`() {
        val raw = "[offset:+500]\n[00:01.00]<00:01.00>hello <00:01.50>world"

        val line = LrcLib.parseSyncedLyrics(raw)?.single()

        assertNotNull(line)
        assertEquals(1500L, line.timeMs)
        assertEquals(1500L, line.words[0].startMs)
        assertEquals(2000L, line.words[1].startMs)
    }

    @Test
    fun `plain lrc remains line synced without invented words`() {
        val raw = "[00:01.00]First line\n[00:05.00]Second line\n[00:09.00]Third line"

        val lines = LrcLib.parseSyncedLyrics(raw)

        assertNotNull(lines)
        assertEquals(3, lines.size)
        assertEquals(1000L, lines[0].timeMs)
        assertEquals("First line", lines[0].text)
        assertEquals(5000L, lines[1].timeMs)
        assertTrue(lines.all { !it.isWordSynced })
    }

    @Test
    fun `multiple line timestamps produce multiple entries`() {
        val raw = "[00:01.00][00:10.00]Chorus line"

        val lines = LrcLib.parseSyncedLyrics(raw)

        assertNotNull(lines)
        assertEquals(2, lines.size)
        assertEquals(1000L, lines[0].timeMs)
        assertEquals(10000L, lines[1].timeMs)
    }

    @Test
    fun `metadata and plain text are not lyric timings`() {
        assertNull(LrcLib.parseSyncedLyrics(""))
        assertNull(LrcLib.parseSyncedLyrics("just some words with no timestamps"))
        val lines = LrcLib.parseSyncedLyrics(
            "[ar:Some Artist]\n[ti:Some Title]\n[00:01.00]Real line",
        )
        assertEquals(listOf("Real line"), lines?.map { it.text })
    }

    @Test
    fun `settings advertises conditional word sync instead of whole lines only`() {
        assertTrue(LyricsSource.LRCLIB.wordSynced)
        assertTrue(LyricsSource.LRCLIB.detail.contains("word by word", ignoreCase = true))
        assertTrue(!LyricsSource.LRCLIB.detail.contains("whole lines only", ignoreCase = true))
    }

    @Test
    fun `a track matching title artist and duration scores`() {
        val track = LrcLib.Track(
            trackName = "Bohemian Rhapsody",
            artistName = "Queen",
            duration = 355.0,
        )

        val score = LrcLib.candidateScore(track, "Bohemian Rhapsody", "Queen", 355_000L)

        assertNotNull(score)
        assertTrue(score > 0)
    }

    @Test
    fun `a different title or duration does not score`() {
        val track = LrcLib.Track(
            trackName = "Bohemian Rhapsody",
            artistName = "Queen",
            duration = 355.0,
        )

        assertNull(LrcLib.candidateScore(track, "Some Other Song", "Queen", 355_000L))
        assertNull(LrcLib.candidateScore(track, "Bohemian Rhapsody", "Queen", 120_000L))
    }
}
