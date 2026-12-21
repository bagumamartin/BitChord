package com.music.bitchord.data.innertube

import com.music.bitchord.data.settings.YtmCodecPreference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.test.runTest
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
}
