package com.music.bitchord.data.sources

import com.music.bitchord.data.model.Song
import com.music.bitchord.data.settings.AppSettings
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class NativeDecoderFormatTest {

    @Test
    fun `Opus is eligible now that the native decoder includes libopus`() {
        assertFalse(StreamFormat(codec = "opus").isKnownUnsupportedByNativeDecoder)
        assertFalse(StreamFormat(codec = "webm").isKnownUnsupportedByNativeDecoder)
    }

    @Test
    fun `known unsupported codecs do not win source resolution`() {
        listOf(
            "ape",
            "wavpack",
            "audio/x-wavpack",
            "dsf",
            "audio/dff",
            "eac3-joc",
            "audio/e-ac-3",
            "audio/ec3-joc",
            "audio/mp4; codecs=\"ec-3\"",
            "dolby-atmos",
            "ac-4",
            "ac4",
            "audio/ac-4",
            "audio/ac4",
            "audio/vnd.dolby.dd-ac4",
            "audio/vnd.dts.hd",
            "audio/true-hd",
            "audio/x-ms-wma",
            "mpc",
            "wma",
            "truehd",
        ).forEach { codec ->
            assertTrue(
                StreamFormat(codec = codec).isKnownUnsupportedByNativeDecoder,
                "$codec must fall through to a playable source",
            )
        }
    }

    @Test
    fun `AC-4 is recognised but never labelled Atmos`() {
        // AC-4 normalises correctly from all common source spellings.
        assertEquals("ac4", StreamFormat(codec = "ac-4").codecFamily)
        assertEquals("ac4", StreamFormat(codec = "ac4").codecFamily)
        assertEquals("ac4", StreamFormat(codec = "audio/ac-4").codecFamily)
        assertEquals("ac4", StreamFormat(codec = "audio/vnd.dolby.dd-ac4").codecFamily)

        // AC-4 is NOT in the Atmos set — only E-AC-3 JOC carries Atmos here.
        assertFalse(StreamFormat(codec = "ac-4").isDolbyAtmos)
        assertFalse(StreamFormat(codec = "ac4").isDolbyAtmos)
        assertFalse(StreamFormat(codec = "audio/ac-4").isDolbyAtmos)

        // AC-4 is not lossless.
        assertFalse(StreamFormat(codec = "ac-4").isLossless == true)
    }

    @Test
    fun `AC-4 is not renderable by the Apple Dolby renderer`() {
        // PlaybackCodecCapabilities recognises AC-4 as a named codec but
        // canRenderDolby must return false — AVFoundation has no AC-4 decoder.
        val savedDolby = AppSettings.dolbyAtmos.value
        PlaybackCodecCapabilities.setAppleDolbyAvailable(true)
        AppSettings.setDolbyAtmos(true)
        try {
            assertFalse(PlaybackCodecCapabilities.canRenderDolby(codec = "ac-4", headers = emptyMap()))
            assertFalse(PlaybackCodecCapabilities.canRenderDolby(codec = "ac4", headers = emptyMap()))
            assertFalse(PlaybackCodecCapabilities.canRenderDolby(codec = "audio/ac-4", headers = emptyMap()))

            // EC-3 variants remain renderable — this must not regress.
            assertTrue(PlaybackCodecCapabilities.canRenderDolby(codec = "ec-3", headers = emptyMap()))
            assertTrue(PlaybackCodecCapabilities.canRenderDolby(codec = "eac3", headers = emptyMap()))
            assertTrue(PlaybackCodecCapabilities.canRenderDolby(codec = "eac3-joc", headers = emptyMap()))
            assertTrue(PlaybackCodecCapabilities.canRenderDolby(codec = "ac-3", headers = emptyMap()))
        } finally {
            PlaybackCodecCapabilities.setAppleDolbyAvailable(false)
            AppSettings.setDolbyAtmos(savedDolby)
        }
    }

    @Test
    fun `unknown codec claims remain probeable`() {
        assertFalse(StreamFormat(codec = "application/x-bit-chord-audio").isKnownUnsupportedByNativeDecoder)
        assertFalse(StreamFormat().isKnownUnsupportedByNativeDecoder)
    }

    @Test
    fun `lossless and Atmos aliases are normalized before ranking`() {
        assertTrue(StreamFormat(codec = "audio/flac").isLossless == true)
        assertTrue(StreamFormat(codec = "audio/wav").isLossless == true)
        assertTrue(StreamFormat(codec = "audio/eac3-joc").isDolbyAtmos)
    }

    @Test
    fun `resolver skips an unsupported stream and takes a playable provider`() = runTest {
        val unsupported = TestMusicSource(
            configId = "unsupported",
            streamFormat = StreamFormat(codec = "audio/e-ac-3"),
        )
        val playable = TestMusicSource(
            configId = "playable",
            streamFormat = StreamFormat(codec = "aac"),
        )

        val result = SourceResolver.bestAcross(
            sources = listOf(unsupported, playable),
            target = TrackMatcher.Target("Paniyon Sa", "Atif Aslam", 300),
            request = StreamRequest.Best,
        )

        assertNotNull(result)
        assertEquals("playable", result.first.configId)
        assertEquals("aac", result.second.format.codec)
    }
}

private class TestMusicSource(
    override val configId: String,
    private val streamFormat: StreamFormat,
) : MusicSource {
    override val kind: SourceKind = SourceKind.ADDON
    override val displayName: String = configId

    override suspend fun health(): SourceHealth = SourceHealth.Ok()

    override suspend fun search(
        query: String,
        limit: Int,
        waitForAll: Boolean,
        request: StreamRequest?, target: TrackMatcher.Target?,
    ): List<Song> = listOf(
        Song(videoId = configId, title = "Paniyon Sa", artist = "Atif Aslam", durationText = "5:00"),
    )

    override suspend fun stream(trackId: String, request: StreamRequest): SourceStream =
        SourceStream(url = "https://example.test/$trackId", format = streamFormat)
}
