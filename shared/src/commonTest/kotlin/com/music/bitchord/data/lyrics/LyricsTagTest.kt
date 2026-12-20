package com.music.bitchord.data.lyrics

import kotlin.test.Test
import kotlin.test.assertEquals

class LyricsTagTest {

    @Test
    fun `unsynced download lyrics stay plain text`() {
        val lines = listOf(
            LyricLineDto(timeMs = 0L, text = "First line"),
            LyricLineDto(
                timeMs = 0L,
                text = "Lead",
                background = LyricLineDto(timeMs = 0L, text = "Answer"),
            ),
        )

        val portable = with(LyricsTag) { lines.toPortableLrc() }

        assertEquals("First line\nLead Answer", portable)
    }

    @Test
    fun `synced download lyrics keep line timestamps`() {
        val lines = listOf(
            LyricLineDto(timeMs = 1_000L, text = "First line"),
            LyricLineDto(timeMs = 2_500L, text = "Second line"),
        )

        val portable = with(LyricsTag) { lines.toPortableLrc() }

        assertEquals("[00:01.00]First line\n[00:02.50]Second line", portable)
    }

    @Test
    fun `sidecar name replaces only the audio extension`() {
        assertEquals("/tmp/song.lrc", LyricsTagBridge.sidecarPath("/tmp/song.m4a"))
        assertEquals("song.lrc", LyricsTagBridge.sidecarPath("song"))
        assertEquals("/tmp/archive.song.lrc", LyricsTagBridge.sidecarPath("/tmp/archive.song.flac"))
    }
}
