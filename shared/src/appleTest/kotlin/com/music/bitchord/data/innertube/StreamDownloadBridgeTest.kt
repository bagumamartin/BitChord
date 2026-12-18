package com.music.bitchord.data.innertube

import com.music.bitchord.data.settings.YtmCodecPreference
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class StreamDownloadBridgeTest {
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
