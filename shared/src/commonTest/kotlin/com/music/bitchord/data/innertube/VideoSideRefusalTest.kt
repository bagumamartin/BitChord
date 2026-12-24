package com.music.bitchord.data.innertube

import com.music.bitchord.data.innertube.UpstreamPlaybackExtractor.VideoSideRefused
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull

/** A refused request is not an answer about the video. */
class VideoSideRefusalTest {
    private val side = VideoSide(
        url = "https://media.invalid/video", width = 1_920, height = 1_080, itag = 137,
        mimeType = "video/mp4; codecs=\"avc1.640028\"", codecs = "avc1.640028", bitrate = 2_800_000,
        headers = emptyMap(), availableVideoHeights = listOf(1_080), urlHasNParameter = false,
        clientName = "VISIONOS", profileId = "VISIONOS_0_1", musicVideoType = null, renditions = emptyList(),
    )

    private val visitors = mutableListOf<Boolean>()

    private fun ask(
        extracted: VideoSide? = null,
        direct: (String?) -> VideoSide?,
    ): VideoSide? = runBlocking {
        UpstreamPlaybackExtractor.firstVideoSide(
            videoId = "video",
            direct = { direct(it) },
            visitor = { fresh -> visitors += fresh; if (fresh) "fresh" else "kept" },
            extracted = { extracted },
        )
    }

    @Test
    fun theBotCheckIsAnErrorAndNotAMissingPicture() {
        assertFailsWith<VideoSideRefused> { ask { throw VideoSideRefused("LOGIN_REQUIRED") } }
        assertEquals(listOf(false, true), visitors)
    }

    @Test
    fun aFreshVisitorIsTriedWhenTheKeptOneIsRefused() {
        assertEquals(side, ask { if (it == "fresh") side else throw VideoSideRefused("LOGIN_REQUIRED") })
    }

    @Test
    fun aVideoWithoutAUsablePictureIsAnAnswer() {
        assertNull(ask { null })
        assertEquals(listOf(false), visitors)
    }

    @Test
    fun theExtractorMayStillServeARefusedVideo() {
        assertEquals(side, ask(extracted = side) { throw VideoSideRefused("LOGIN_REQUIRED") })
    }
}
