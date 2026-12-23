package com.music.bitchord.data.innertube

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.minutes
import kotlinx.serialization.json.Json

/**
 * O9's video side is asked for by whichever surface is showing the picture, and
 * several surfaces can ask at once. One track must mean one request per
 * generation, and a second attach of the same track must reuse the answer
 * rather than mint another signed URL.
 */
class VideoSideCoalescingTest {
    private suspend fun ask(videoId: String, forceRefresh: Boolean = false) = withTimeout(5_000) {
        kotlinx.coroutines.suspendCancellableCoroutine { continuation ->
            PlayerBridge.resolveVideo(videoId, forceRefresh = forceRefresh) { _, message ->
                if (message == null) continuation.resume(Unit)
                else continuation.resumeWithException(IllegalStateException(message))
            }
        }
    }

    private fun side(
        url: String = "https://media.invalid/video",
        renditions: List<VideoRendition> = emptyList(),
    ) = VideoSide(
        url = url,
        width = 1_920,
        height = 1_080,
        itag = 137,
        mimeType = "video/mp4; codecs=\"avc1.640028\"",
        codecs = "avc1.640028",
        bitrate = 2_800_000,
        headers = emptyMap(),
        availableVideoHeights = listOf(1_080),
        urlHasNParameter = false,
        clientName = "VISIONOS",
        profileId = "VISIONOS_0_1",
        musicVideoType = null,
        renditions = renditions,
    )

    private suspend fun withLoader(loader: suspend (String) -> VideoSide?, body: suspend () -> Unit) {
        val original = PlayerBridge.videoSideLoader
        PlayerBridge.videoSideLoader = loader
        try {
            body()
        } finally {
            PlayerBridge.videoSideLoader = original
        }
    }

    @Test
    fun concurrentAsksShareOneRequest() = runBlocking {
        var loads = 0
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        withLoader(
            {
                loads++
                entered.complete(Unit)
                release.await()
                // A real answer, not null: the second ask runs on the bridge's
                // own dispatcher and can arrive after the flight has landed,
                // and a null answer is deliberately not cached, so it flaked.
                side()
            }
        ) {
            val first = async { ask("coalesce-shared") }
            entered.await()
            val second = async { ask("coalesce-shared") }
            yield()
            release.complete(Unit)
            first.await()
            second.await()
        }
        assertEquals(1, loads)
    }

    @Test
    fun aSecondAskReusesTheCachedAnswer() = runBlocking {
        var loads = 0
        withLoader({ loads++; side() }) {
            ask("coalesce-cached")
            ask("coalesce-cached")
        }
        assertEquals(1, loads)
    }

    @Test
    fun aForcedAskBypassesTheCache() = runBlocking {
        var loads = 0
        withLoader({ loads++; side() }) {
            ask("coalesce-force")
            ask("coalesce-force", forceRefresh = true)
        }
        assertEquals(2, loads)
    }

    @Test
    fun aNullAnswerIsNotCached() = runBlocking {
        var loads = 0
        withLoader({ loads++; null }) {
            ask("coalesce-none")
            ask("coalesce-none")
        }
        assertEquals(2, loads)
    }

    @Test
    fun differentTracksDoNotShare() = runBlocking {
        var loads = 0
        withLoader({ loads++; null }) {
            ask("coalesce-one")
            ask("coalesce-two")
        }
        assertEquals(2, loads)
    }

    @Test
    fun theCacheEvictsTheOldestEntryInsteadOfClearing() = runBlocking {
        var loads = 0
        withLoader({ id -> loads++; side(url = "https://media.invalid/$id") }) {
            repeat(33) { ask("evict-$it") }
            assertEquals(33, loads)
            // The newest entry is still cached.
            ask("evict-32")
            assertEquals(33, loads)
            // The oldest was evicted when the 33rd landed, not the whole cache.
            ask("evict-0")
            assertEquals(34, loads)
        }
    }

    @Test
    fun aCachedAnswerExpiresAfterTheWindow() = runBlocking {
        val original = PlayerBridge.videoCacheWindow
        PlayerBridge.videoCacheWindow = 50.milliseconds
        try {
            var loads = 0
            withLoader({ loads++; side() }) {
                ask("coalesce-ttl")
                delay(120)
                ask("coalesce-ttl")
            }
            assertEquals(2, loads)
        } finally {
            PlayerBridge.videoCacheWindow = original
        }
    }

    @Test
    fun theDefaultWindowIsAnHour() {
        assertEquals(60.minutes, PlayerBridge.videoCacheWindow)
    }

    @Test
    fun thePayloadCarriesEveryRendition() = runBlocking {
        val renditions = listOf(
            VideoRendition("https://media.invalid/low", 854, 480, 135, "avc1.4d401f", 1_200_000),
            VideoRendition("https://media.invalid/high", 1_920, 1_080, 137, "avc1.640028", 2_800_000),
        )
        withLoader({ side(renditions = renditions) }) {
            val json = withTimeout(5_000) {
                kotlinx.coroutines.suspendCancellableCoroutine<String?> { continuation ->
                    PlayerBridge.resolveVideo("coalesce-renditions") { value, message ->
                        if (message == null) continuation.resume(value)
                        else continuation.resumeWithException(IllegalStateException(message))
                    }
                }
            }
            val payload = Json.decodeFromString(PlayerBridge.VideoSidePayload.serializer(), json!!)
            assertEquals(2, payload.renditions.size)
            assertEquals(480, payload.renditions[0].height)
            assertEquals(135, payload.renditions[0].itag)
            assertEquals("avc1.4d401f", payload.renditions[0].codecs)
            assertEquals(1_200_000, payload.renditions[0].bitrate)
            assertEquals(1_080, payload.renditions[1].height)
            // The existing fields stay exactly as they were.
            assertEquals(1_920, payload.width)
            assertEquals("VISIONOS_0_1", payload.profileId)
        }
    }
}
