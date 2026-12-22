package com.music.bitchord.data.innertube

import com.music.bitchord.data.settings.YtmCodecPreference
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.delay
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class StreamDownloadBridgeTest {
    @Test fun smallOpeningThenShortRefillOnlyForWebmPlayback() {
        val chunk = 1024L * 1024
        assertEquals(49152L, StreamDownloadBridge.rangeSize(0, chunk, true))
        assertEquals(131072L, StreamDownloadBridge.rangeSize(49152, chunk, true))
        assertEquals(chunk, StreamDownloadBridge.rangeSize(180224, chunk, true))
        assertEquals(131072L, StreamDownloadBridge.rangeSize(0, chunk, false))
    }

    @Test fun slowOpeningCanLoseButFastOpeningIsNeverDuplicated() = runTest {
        var count = 0
        assertEquals(1, StreamDownloadBridge.openingRange { ++count })
        assertEquals(1, count)
        count = 0
        val winner = StreamDownloadBridge.openingRange {
            val n = ++count
            delay(if (n == 1) 8400 else 100)
            n
        }
        assertEquals(2, winner)
        assertEquals(1300L, testScheduler.currentTime)
    }

    @Test fun failedSecondAttemptKeepsTheOriginalAlive() = runTest {
        var count = 0
        assertEquals(42, StreamDownloadBridge.openingRange {
            if (++count == 2) error("bad response")
            delay(1800)
            42
        })
    }

    private suspend fun fixture(body: suspend () -> Unit) {
        val extract = StreamResolver.extraction
        val rebuild = StreamResolver.rebuild
        try {
            StreamResolver.rebuild = {}
            StreamResolver.onSessionChanged()
            body()
        } finally {
            StreamResolver.extraction = extract
            StreamResolver.rebuild = rebuild
            StreamResolver.onSessionChanged()
        }
    }

    @Test fun remintForwardsTheOriginalCodecPreferenceAndCeiling() = runTest {
        fixture {
            val calls = mutableListOf<Triple<String, Int, YtmCodecPreference>>()
            StreamResolver.extraction = { id, ceiling, codec ->
                calls += Triple(id, ceiling, codec)
                StreamResolver.ResolvedStream(
                    "https://media.invalid/fresh", 128, "audio/webm; codecs=\"opus\"", emptyMap(),
                )
            }
            val fresh = StreamDownloadBridge.resolveRemint("track", 128, YtmCodecPreference.OPUS)
            assertEquals(128, fresh?.kbps)
            assertEquals(listOf(Triple("track", 128, YtmCodecPreference.OPUS)), calls)
        }
    }

    @Test fun remintResumesOnlyForSameItagAndLength() {
        val a = "https://rr1---sn.googlevideo.com/videoplayback?itag=140&clen=2000"
        assertTrue(StreamDownloadBridge.canResumeAtOffset(a, "https://rr2---sn.googlevideo.com/videoplayback?itag=140&clen=2000"))
        assertTrue(!StreamDownloadBridge.canResumeAtOffset(a, "https://rr2---sn.googlevideo.com/videoplayback?itag=251&clen=2000"))
        assertTrue(!StreamDownloadBridge.canResumeAtOffset(a, "https://rr2---sn.googlevideo.com/videoplayback?itag=140&clen=2001"))
        assertTrue(!StreamDownloadBridge.canResumeAtOffset(a, "https://rr2---sn.googlevideo.com/videoplayback?itag=140"))
    }

    @Test fun nonRangedFallbackAcceptsOnlyMediaAtTheExpectedLength() {
        assertEquals(1000L, StreamDownloadBridge.validateFullGetResponse(
            200, "audio/mp4", null, 1000, 1000,
        ))
        assertEquals(2000L, StreamDownloadBridge.validateFullGetResponse(
            206, "audio/mp4", "bytes 0-1999/2000", 2000, null,
        ))
        assertNull(StreamDownloadBridge.validateFullGetResponse(
            200, "audio/mp4", null, null, null,
        ))
        kotlin.test.assertFails { StreamDownloadBridge.validateFullGetResponse(
            403, "text/html", null, null, null,
        ) }
        kotlin.test.assertFails { StreamDownloadBridge.validateFullGetResponse(
            200, "text/html", null, 1000, null,
        ) }
        kotlin.test.assertFails { StreamDownloadBridge.validateFullGetResponse(
            200, "audio/mp4", null, 1000, 2000,
        ) }
        kotlin.test.assertFails { StreamDownloadBridge.validateFullGetResponse(
            206, "audio/mp4", "bytes 10-20/21", null, null,
        ) }
        kotlin.test.assertFails { StreamDownloadBridge.validateFullGetResponse(
            200, "audio/mp4", null, 300L * 1024 * 1024, null,
        ) }
    }

    @Test fun fullGetFallbackOnlyForContinuationOfGooglevideo() {
        val yt = "https://rr1---sn.googlevideo.com/videoplayback?itag=140&clen=2000"
        assertTrue(StreamDownloadBridge.fullGetFallbackEligible(yt, 100))
        assertTrue(!StreamDownloadBridge.fullGetFallbackEligible(yt, 0))
        assertTrue(!StreamDownloadBridge.fullGetFallbackEligible("https://example.test/song.m4a", 100))
    }

    @Test fun renditionChangeMessageIsRecognised() {
        assertTrue(StreamDownloadBridge.isRenditionChanged("rendition changed: rerecord"))
        assertTrue(!StreamDownloadBridge.isRenditionChanged("refused: 403 HTTP 403"))
    }

    @Test fun remintRejectsOverBudgetAndUnknownBitrateStreams() = runTest {
        fixture {
            val calls = mutableListOf<Triple<String, Int, YtmCodecPreference>>()
            StreamResolver.extraction = { id, ceiling, codec ->
                calls += Triple(id, ceiling, codec)
                val kbps = when (id) {
                    "over" -> 256
                    "unknown" -> 0
                    else -> 128
                }
                StreamResolver.ResolvedStream(
                    "https://media.invalid/$id", kbps, "audio/mp4", emptyMap(),
                )
            }
            assertNull(StreamDownloadBridge.resolveRemint("over", 128, YtmCodecPreference.AAC))
            assertNull(StreamDownloadBridge.resolveRemint("unknown", 128, YtmCodecPreference.AAC))
            assertNotNull(StreamDownloadBridge.resolveRemint("valid", 128, YtmCodecPreference.AAC))
            assertEquals(listOf("over", "unknown", "valid"), calls.map { it.first })
            assertTrue(calls.all { it.second == 128 && it.third == YtmCodecPreference.AAC })
        }
    }
}
