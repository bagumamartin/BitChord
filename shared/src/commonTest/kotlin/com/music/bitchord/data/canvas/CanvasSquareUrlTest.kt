package com.music.bitchord.data.canvas

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.*

/**
 * Regression tests for the independent square motion cover ([CanvasArtworkDto.squareUrl]).
 * The square sleeve header and the fullscreen lyrics backdrop must be able to
 * show distinct clips; [fallbackUrl] is only a decode-failure retry of [url].
 */
class CanvasSquareUrlTest {

    @Test fun squareUrlIsIndependentFromUrl() {
        val dto = CanvasArtworkDto(
            url = "https://video.invalid/full-tall.mp4",
            squareUrl = "https://video.invalid/square-1x1.mp4",
            fallbackUrl = "https://video.invalid/full-raw.mp4",
            source = "apple",
        )
        assertNotEquals(dto.url, dto.squareUrl, "Square cover must be a distinct clip from the fullscreen canvas")
        assertNotEquals(dto.url, dto.fallbackUrl, "Fallback is a rendition of the full clip, not the square cover")
        assertNotEquals(dto.squareUrl, dto.fallbackUrl)
    }

    @Test fun squareUrlDefaultsToNull() {
        val dto = CanvasArtworkDto(url = "https://video.invalid/only.mp4", source = "SPOTIFY")
        assertNull(dto.squareUrl, "Providers without a square rendition leave squareUrl null")
    }

    @Test fun squareUrlSurvivesCacheRoundTrip() = runTest {
        val cache = CanvasLookupCache(backgroundScope)
        val dto = CanvasArtworkDto(
            url = "https://video.invalid/full.mp4",
            squareUrl = "https://video.invalid/square.mp4",
            source = "apple",
        )
        val first = cache.resolve("song") { dto }
        val second = cache.resolve("song") { error("must serve from cache") }
        assertEquals(dto.squareUrl, first?.squareUrl)
        assertEquals(dto.squareUrl, second?.squareUrl, "Cached entry must retain the square cover URL")
        assertEquals(dto.url, second?.url)
    }

    @Test fun distinctSquareUrlsCacheSeparately() = runTest {
        val cache = CanvasLookupCache(backgroundScope)
        val withSquare = CanvasArtworkDto(
            url = "https://video.invalid/full.mp4",
            squareUrl = "https://video.invalid/square.mp4",
            source = "apple",
        )
        val withoutSquare = CanvasArtworkDto(
            url = "https://video.invalid/full.mp4",
            source = "SPOTIFY",
        )
        cache.resolve("song|withSquare") { withSquare }
        cache.resolve("song|withoutSquare") { withoutSquare }
        val a = cache.resolve("song|withSquare") { error("cached") }
        val b = cache.resolve("song|withoutSquare") { error("cached") }
        assertEquals("https://video.invalid/square.mp4", a?.squareUrl)
        assertNull(b?.squareUrl)
    }

    @Test fun matchesIgnoresSquareUrl() {
        val dto = CanvasArtworkDto(
            url = "https://video.invalid/full.mp4",
            squareUrl = "https://video.invalid/square.mp4",
            title = "Song",
            artist = "Artist",
            source = "apple",
        )
        assertTrue(dto.matches("Song", "Artist", null))
        assertTrue(dto.matches("song", "artist", null), "Matching is case-insensitive")
        assertFalse(dto.matches("Other", "Artist", null))
    }
}
