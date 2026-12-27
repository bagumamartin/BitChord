package com.music.bitchord.data.innertube

import com.music.bitchord.data.settings.YtmCodecPreference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertSame
import kotlin.test.assertTrue

class UpstreamPlaybackExtractorTest {
    private fun stream(name: String) = StreamResolver.ResolvedStream(
        "https://media.invalid/$name", 128, "audio/mp4", emptyMap(),
    )

    @Test fun signedInStationBypassesVendorOnlyForLiveManifest() = runTest {
        val live = stream("live").copy(mimeType = "application/vnd.apple.mpegurl")
        val account = stream("account")
        for (candidate in listOf(live, stream("replay"), null)) {
            var vendorCalls = 0
            val result = UpstreamPlaybackExtractor.extractWithPaths(
                "station", 128, YtmCodecPreference.AUTO, authenticated = true, liveStation = true,
                cleanVision = { _, _, _ -> candidate },
                vendor = { _, _, _ -> vendorCalls++; account },
            )
            assertSame(if (candidate == live) live else account, result)
            assertEquals(if (candidate == live) 0 else 1, vendorCalls)
        }
    }

    @Test fun signedOutPlaybackKeepsCleanVisionFirst() = runTest {
        val calls = mutableListOf<String>()
        val result = UpstreamPlaybackExtractor.extractWithPaths(
            "track", 128, YtmCodecPreference.AAC,
            authenticated = false,
            cleanVision = { id, ceiling, codec ->
                calls += "clean:$id:$ceiling:$codec"
                stream("clean")
            },
            vendor = { _, _, _ -> calls += "vendor"; stream("vendor") },
        )
        assertEquals("https://media.invalid/clean", result?.url)
        assertEquals(listOf("clean:track:128:AAC"), calls)
    }

    @Test fun signedOutPlaybackFallsThroughToVendorWhenCleanVisionDeclines() = runTest {
        val calls = mutableListOf<String>()
        val result = UpstreamPlaybackExtractor.extractWithPaths(
            "track", 128, YtmCodecPreference.OPUS,
            authenticated = false,
            cleanVision = { _, _, _ -> calls += "clean"; null },
            vendor = { _, _, _ -> calls += "vendor"; stream("vendor") },
        )
        assertEquals("https://media.invalid/vendor", result?.url)
        assertEquals(listOf("clean", "vendor"), calls)
    }

    @Test fun signedInPlaybackUsesAuthenticatedVendorBeforeCleanVision() = runTest {
        val calls = mutableListOf<String>()
        val result = UpstreamPlaybackExtractor.extractWithPaths(
            "track", 256, YtmCodecPreference.AUTO,
            authenticated = true,
            cleanVision = { _, _, _ -> calls += "clean"; stream("clean") },
            vendor = { id, ceiling, codec ->
                calls += "vendor:$id:$ceiling:$codec"
                stream("vendor")
            },
        )
        assertEquals("https://media.invalid/vendor", result?.url)
        assertEquals(listOf("vendor:track:256:AUTO"), calls)
    }

    @Test fun signedInPlaybackFallsBackToCleanVisionWhenVendorDeclines() = runTest {
        val calls = mutableListOf<String>()
        val result = UpstreamPlaybackExtractor.extractWithPaths(
            "track", 128, YtmCodecPreference.OPUS,
            authenticated = true,
            cleanVision = { _, ceiling, codec ->
                calls += "clean:$ceiling:$codec"
                stream("clean")
            },
            vendor = { _, _, _ -> calls += "vendor"; null },
        )
        assertEquals("https://media.invalid/clean", result?.url)
        assertEquals(listOf("vendor", "clean:128:OPUS"), calls)
    }

    @Test fun signedInCleanVisionCanServeAfterVendorFailure() = runTest {
        val result = UpstreamPlaybackExtractor.extractWithPaths(
            "track", 128, YtmCodecPreference.AUTO,
            authenticated = true,
            cleanVision = { _, _, _ -> stream("clean") },
            vendor = { _, _, _ -> throw IllegalStateException("vendor refused") },
        )
        assertEquals("https://media.invalid/clean", result?.url)
    }

    @Test fun originalVendorFailureSurvivesAnUnsuccessfulFallback() = runTest {
        val failure = IllegalStateException("vendor refused")
        val error = assertFailsWith<IllegalStateException> {
            UpstreamPlaybackExtractor.extractWithPaths(
                "track", 128, YtmCodecPreference.AUTO,
                authenticated = true,
                cleanVision = { _, _, _ -> null },
                vendor = { _, _, _ -> throw failure },
            )
        }
        assertSame(failure, error)
    }

    @Test fun cancellationNeverFallsThroughToAnotherIdentity() = runTest {
        val calls = mutableListOf<String>()
        val failure = CancellationException("cancelled")
        val error = assertFailsWith<CancellationException> {
            UpstreamPlaybackExtractor.extractWithPaths(
                "track", 128, YtmCodecPreference.AUTO,
                authenticated = true,
                cleanVision = { _, _, _ -> calls += "clean"; stream("clean") },
                vendor = { _, _, _ -> calls += "vendor"; throw failure },
            )
        }
        assertSame(failure, error)
        assertEquals(listOf("vendor"), calls)
    }

    @Test fun extractorBoundaryUsesExactBitrateAndRejectsUnknownFiniteBudget() {
        assertTrue(UpstreamPlaybackExtractor.withinBudget(128_000, 128))
        assertFalse(UpstreamPlaybackExtractor.withinBudget(128_001, 128))
        assertFalse(UpstreamPlaybackExtractor.withinBudget(null, 128))
        assertFalse(UpstreamPlaybackExtractor.withinBudget(0, 128))
        assertTrue(UpstreamPlaybackExtractor.withinBudget(null, Int.MAX_VALUE))
    }

    @Test fun appleVideoHintsExcludeWebmVideoAndKeepDirectTransport() {
        val hints = UpstreamPlaybackExtractor.videoHints("VISIONOS_0_1")
        assertTrue(hints.wantVideo)
        assertEquals(1080, hints.maxVideoHeight)
        assertEquals("VISIONOS_0_1", hints.playbackClientOverrideId)
        assertFalse(hints.allowWebmVideo)
        assertFalse(hints.allowHls)
        assertFalse(hints.allowSabr)
        assertFalse(hints.allowProgressive)
        assertTrue(hints.allowBoundedRange)
    }

    @Test fun appleVideoPolicyKeepsOnlyReadyAvcMp4Renditions() {
        assertTrue(UpstreamPlaybackExtractor.isAvcVideo("video/mp4; codecs=\"avc1.640028\""))
        assertTrue(UpstreamPlaybackExtractor.isAvcVideo("video/mp4", "avc1.640028"))
        assertFalse(UpstreamPlaybackExtractor.isAvcVideo("video/webm; codecs=\"vp9\""))
        assertFalse(UpstreamPlaybackExtractor.isAvcVideo("video/mp4; codecs=\"av01.0.08M.08\""))
        assertFalse(UpstreamPlaybackExtractor.isAvcVideo("video/mp4; codecs=\"avc1.42001E, mp4a.40.2\""))
    }

    @Test fun renditionsKeepTheBestBitratePerHeightUpTo1080p() {
        val formats = Json.parseToJsonElement(
            """
            [
              {"mimeType":"video/mp4; codecs=\"avc1.640028\"","width":1920,"height":1080,"itag":137,"bitrate":2800000,"url":"https://r1.googlevideo.com/videoplayback?a=1"},
              {"mimeType":"video/mp4; codecs=\"avc1.640028\"","width":1920,"height":1080,"itag":137,"bitrate":9000000,"url":"https://r2.googlevideo.com/videoplayback?b=2"},
              {"mimeType":"video/mp4; codecs=\"avc1.4d401f\"","width":854,"height":480,"itag":135,"bitrate":1200000,"url":"https://r3.googlevideo.com/videoplayback?c=3"},
              {"mimeType":"video/mp4; codecs=\"avc1.4d401f\"","width":1280,"height":720,"itag":136,"bitrate":2000000,"url":"https://r4.googlevideo.com/videoplayback?n=throttled"},
              {"mimeType":"video/webm; codecs=\"vp9\"","width":1920,"height":1080,"itag":248,"bitrate":3000000,"url":"https://r5.googlevideo.com/videoplayback?d=4"},
              {"mimeType":"video/mp4; codecs=\"avc1.640028\"","width":3840,"height":2160,"itag":999,"bitrate":9000000,"url":"https://r6.googlevideo.com/videoplayback?e=5"},
              {"mimeType":"video/mp4; codecs=\"avc1.640028, mp4a.40.2\"","width":640,"height":360,"itag":18,"bitrate":500000,"url":"https://r7.googlevideo.com/videoplayback?f=6"}
            ]
            """.trimIndent()
        ).jsonArray
        val renditions = UpstreamPlaybackExtractor.avcRenditions(formats)
        // Shortest first; the throttled 720p, the WebM, the 2160p and the
        // muxed 360p are all left out.
        assertEquals(listOf(480, 1080), renditions.map { it.height })
        // Best bitrate per height wins.
        assertEquals("https://r2.googlevideo.com/videoplayback?b=2", renditions.first { it.height == 1080 }.url)
        assertEquals(9_000_000, renditions.first { it.height == 1080 }.bitrate)
        assertEquals(1_200_000, renditions.first { it.height == 480 }.bitrate)
        assertEquals(135, renditions.first { it.height == 480 }.itag)
        assertEquals("avc1.4d401f", renditions.first { it.height == 480 }.codecs)
    }

    @Test fun renditionsCanBeCappedLower() {
        val formats = Json.parseToJsonElement(
            """
            [
              {"mimeType":"video/mp4; codecs=\"avc1.640028\"","width":1920,"height":1080,"itag":137,"bitrate":2800000,"url":"https://r1.googlevideo.com/videoplayback?a=1"},
              {"mimeType":"video/mp4; codecs=\"avc1.4d401f\"","width":854,"height":480,"itag":135,"bitrate":1200000,"url":"https://r3.googlevideo.com/videoplayback?c=3"}
            ]
            """.trimIndent()
        ).jsonArray
        assertEquals(listOf(480), UpstreamPlaybackExtractor.avcRenditions(formats, maxHeight = 480).map { it.height })
    }

    @Test
    fun alignmentAudioLeavesHeAacForLast() {
        fun format(codec: String, bps: Int, name: String) = kotlinx.serialization.json.Json.parseToJsonElement(
            """{"mimeType":"audio/mp4; codecs=\"$codec\"","bitrate":$bps,"url":"https://r1---sn-a.googlevideo.com/videoplayback?id=$name"}"""
        )
        val he = format("mp4a.40.5", 49_000, "he")
        val opus = format("opus", 58_000, "opus")
        val lc = format("mp4a.40.2", 130_000, "lc")
        fun picked(vararg formats: kotlinx.serialization.json.JsonElement) =
            UpstreamPlaybackExtractor.lowBitrateAudioUrl(formats.toList())?.substringAfter("id=")
        assertEquals("opus", picked(he, opus, lc))
        assertEquals("lc", picked(he, lc))
        assertEquals("he", picked(he))
    }
}
