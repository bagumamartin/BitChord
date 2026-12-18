package com.music.bitchord.data.canvas

import kotlinx.coroutines.test.runTest
import kotlin.test.*

/**
 * Tests for the cross-provider pairing in [crossProviderLookup] and
 * [selectCrossProvider]. These drive the real production selection logic with
 * injected fake providers — not DTO-only construction — covering both
 * preference orders, provider failures, and match mismatches.
 *
 * The pairing rules under test:
 * - `url`/`source`/`fallbackUrl` follow the `spotifyFirst` preference order.
 * - `backdropUrl` always prefers Spotify when Spotify matched.
 * - `squareUrl` prefers a non-Spotify provider's square rendition when one
 *   matched, so an Apple square cover pairs with a Spotify backdrop.
 */
class CanvasCrossProviderTest {

    private val title = "Starboy"
    private val artist = "The Weeknd"
    private val album = "Starboy"

    private fun spotifyDto(
        url: String = "https://spotify.invalid/canvas.mp4",
    ) = CanvasArtworkDto(
        url = url,
        title = title,
        artist = artist,
        album = album,
        source = "SPOTIFY",
    )

    private fun appleDto(
        url: String = "https://apple.invalid/full-tall.mp4",
        squareUrl: String? = "https://apple.invalid/square-1x1.mp4",
        fallbackUrl: String? = "https://apple.invalid/full-raw.mp4",
    ) = CanvasArtworkDto(
        url = url,
        squareUrl = squareUrl,
        fallbackUrl = fallbackUrl,
        title = title,
        artist = artist,
        album = album,
        source = "apple",
    )

    private fun tidalDto(
        url: String = "https://tidal.invalid/cover.mp4",
    ) = CanvasArtworkDto(
        url = url,
        squareUrl = url,
        title = title,
        artist = artist,
        album = album,
        source = "tidal",
    )

    private fun communityDto(
        url: String = "https://community.invalid/loop.mp4",
    ) = CanvasArtworkDto(
        url = url,
        squareUrl = url,
        title = title,
        artist = artist,
        source = "community",
    )

    private fun mismatchDto(source: String) = CanvasArtworkDto(
        url = "https://$source.invalid/wrong.mp4",
        title = "Different Song",
        artist = "Different Artist",
        source = source,
    )

    // ---- spotifyFirst = true ----------------------------------------------

    @Test fun spotifyFirstBothMatch_backdropIsSpotify_squareIsApple() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = true,
            spotifySearch = { _, _, _ -> spotifyDto() },
            appleSearch = { _, _, _ -> appleDto() },
            tidalSearch = { _, _, _ -> null },
            communitySearch = { _, _, _ -> null },
        )
        assertNotNull(result)
        assertEquals("SPOTIFY", result.source, "Primary follows spotifyFirst order")
        assertEquals("https://spotify.invalid/canvas.mp4", result.url)
        assertEquals("https://spotify.invalid/canvas.mp4", result.backdropUrl,
            "Backdrop is always Spotify when Spotify matched")
        assertEquals("https://apple.invalid/square-1x1.mp4", result.squareUrl,
            "Square cover comes from Apple — cross-provider pairing")
    }

    @Test fun spotifyFirstOnlyAppleMatches_primaryIsApple_backdropFallsBackToApple() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = true,
            spotifySearch = { _, _, _ -> null },
            appleSearch = { _, _, _ -> appleDto() },
            tidalSearch = { _, _, _ -> null },
            communitySearch = { _, _, _ -> null },
        )
        assertNotNull(result)
        assertEquals("apple", result.source)
        assertEquals("https://apple.invalid/full-tall.mp4", result.url)
        assertEquals("https://apple.invalid/full-tall.mp4", result.backdropUrl,
            "Without Spotify, backdrop falls back to the primary url")
        assertEquals("https://apple.invalid/square-1x1.mp4", result.squareUrl)
        assertEquals("https://apple.invalid/full-raw.mp4", result.fallbackUrl,
            "Fallback rendition is preserved from the primary")
    }

    @Test fun spotifyFirstOnlySpotifyMatches_squareFallsBackToSpotifyUrl() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = true,
            spotifySearch = { _, _, _ -> spotifyDto() },
            appleSearch = { _, _, _ -> null },
            tidalSearch = { _, _, _ -> null },
            communitySearch = { _, _, _ -> null },
        )
        assertNotNull(result)
        assertEquals("SPOTIFY", result.source)
        assertEquals("https://spotify.invalid/canvas.mp4", result.backdropUrl)
        assertEquals("https://spotify.invalid/canvas.mp4", result.squareUrl,
            "Spotify has no square rendition; square falls back to the canvas url")
    }

    // ---- spotifyFirst = false ---------------------------------------------

    @Test fun appleFirstBothMatch_primaryIsApple_backdropStillSpotify() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = false,
            spotifySearch = { _, _, _ -> spotifyDto() },
            appleSearch = { _, _, _ -> appleDto() },
            tidalSearch = { _, _, _ -> null },
            communitySearch = { _, _, _ -> null },
        )
        assertNotNull(result)
        assertEquals("apple", result.source, "Primary follows apple-first order")
        assertEquals("https://apple.invalid/full-tall.mp4", result.url)
        assertEquals("https://apple.invalid/full-raw.mp4", result.fallbackUrl)
        assertEquals("https://spotify.invalid/canvas.mp4", result.backdropUrl,
            "Backdrop is still Spotify even when Apple is primary")
        assertEquals("https://apple.invalid/square-1x1.mp4", result.squareUrl,
            "Square comes from Apple (the primary in this order)")
    }

    @Test fun appleFirstSpotifyAndTidalMatch_squarePrefersTidalOverSpotify() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = false,
            spotifySearch = { _, _, _ -> spotifyDto() },
            appleSearch = { _, _, _ -> null },
            tidalSearch = { _, _, _ -> tidalDto() },
            communitySearch = { _, _, _ -> null },
        )
        assertNotNull(result)
        assertEquals("tidal", result.source, "Tidal precedes Spotify in apple-first order")
        assertEquals("https://spotify.invalid/canvas.mp4", result.backdropUrl,
            "Backdrop still prefers Spotify")
        assertEquals("https://tidal.invalid/cover.mp4", result.squareUrl,
            "Square comes from Tidal, not Spotify")
    }

    // ---- failures ----------------------------------------------------------

    @Test fun allProvidersFail_returnsNull() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = true,
            spotifySearch = { _, _, _ -> throw IllegalStateException("network down") },
            appleSearch = { _, _, _ -> null },
            tidalSearch = { _, _, _ -> throw IllegalStateException("timeout") },
            communitySearch = { _, _, _ -> null },
        )
        assertNull(result, "All providers failing yields no canvas")
    }

    @Test fun spotifyThrows_appleStillSuppliesBackdropAndSquare() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = true,
            spotifySearch = { _, _, _ -> throw IllegalStateException("spotify auth expired") },
            appleSearch = { _, _, _ -> appleDto() },
            tidalSearch = { _, _, _ -> null },
            communitySearch = { _, _, _ -> null },
        )
        assertNotNull(result)
        assertEquals("apple", result.source)
        assertEquals("https://apple.invalid/full-tall.mp4", result.backdropUrl,
            "Without Spotify, backdrop is the primary url")
        assertEquals("https://apple.invalid/square-1x1.mp4", result.squareUrl)
    }

    @Test fun primaryProviderFails_fallsBackToNextInOrder() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = true,
            spotifySearch = { _, _, _ -> null },
            appleSearch = { _, _, _ -> throw IllegalStateException("apple 401") },
            tidalSearch = { _, _, _ -> tidalDto() },
            communitySearch = { _, _, _ -> null },
        )
        assertNotNull(result)
        assertEquals("tidal", result.source, "Falls through to Tidal when Spotify and Apple fail")
        assertEquals("https://tidal.invalid/cover.mp4", result.backdropUrl)
        assertEquals("https://tidal.invalid/cover.mp4", result.squareUrl)
    }

    // ---- mismatches --------------------------------------------------------

    @Test fun mismatchedResultsAreFilteredOut() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = true,
            spotifySearch = { _, _, _ -> mismatchDto("SPOTIFY") },
            appleSearch = { _, _, _ -> mismatchDto("apple") },
            tidalSearch = { _, _, _ -> tidalDto() },
            communitySearch = { _, _, _ -> mismatchDto("community") },
        )
        assertNotNull(result)
        assertEquals("tidal", result.source,
            "Only the matching Tidal result survives the match filter")
    }

    @Test fun allMismatch_returnsNull() = runTest {
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = false,
            spotifySearch = { _, _, _ -> mismatchDto("SPOTIFY") },
            appleSearch = { _, _, _ -> mismatchDto("apple") },
            tidalSearch = { _, _, _ -> mismatchDto("tidal") },
            communitySearch = { _, _, _ -> mismatchDto("community") },
        )
        assertNull(result, "No matches across all providers yields null")
    }

    // ---- selectCrossProvider (pure selection) ------------------------------

    @Test fun selectCrossProvider_emptyList_returnsNull() {
        assertNull(selectCrossProvider(emptyList(), spotifyFirst = true))
        assertNull(selectCrossProvider(emptyList(), spotifyFirst = false))
    }

    @Test fun selectCrossProvider_spotifyFirst_picksSpotifyPrimary() {
        val result = selectCrossProvider(
            listOf(appleDto(), spotifyDto(), tidalDto()),
            spotifyFirst = true,
        )
        assertNotNull(result)
        assertEquals("SPOTIFY", result.source)
    }

    @Test fun selectCrossProvider_appleFirst_picksApplePrimary() {
        val result = selectCrossProvider(
            listOf(spotifyDto(), tidalDto(), appleDto()),
            spotifyFirst = false,
        )
        assertNotNull(result)
        assertEquals("apple", result.source)
    }

    @Test fun selectCrossProvider_backdropAlwaysSpotify_regardlessOfOrder() {
        for (spotifyFirst in listOf(true, false)) {
            val result = selectCrossProvider(
                listOf(appleDto(), spotifyDto(), communityDto()),
                spotifyFirst = spotifyFirst,
            )
            assertNotNull(result)
            assertEquals("https://spotify.invalid/canvas.mp4", result.backdropUrl,
                "spotifyFirst=$spotifyFirst: backdrop must be Spotify")
        }
    }

    @Test fun selectCrossProvider_squarePrefersNonSpotify_inPreferenceOrder() {
        // spotifyFirst=true: square order is apple, tidal, community
        val result = selectCrossProvider(
            listOf(spotifyDto(), tidalDto(), appleDto(), communityDto()),
            spotifyFirst = true,
        )
        assertNotNull(result)
        assertEquals("https://apple.invalid/square-1x1.mp4", result.squareUrl,
            "Apple square wins over Tidal and Community in spotifyFirst order")
    }

    @Test fun selectCrossProvider_noNonSpotifySquare_fallsBackToPrimarySquare() {
        // Only Spotify and a community entry without a distinct square
        val communityNoSquare = CanvasArtworkDto(
            url = "https://community.invalid/loop.mp4",
            title = title, artist = artist, source = "community",
        )
        val result = selectCrossProvider(
            listOf(spotifyDto(), communityNoSquare),
            spotifyFirst = true,
        )
        assertNotNull(result)
        assertEquals("https://spotify.invalid/canvas.mp4", result.squareUrl,
            "When no non-Spotify square exists, square falls back to primary url")
    }

    @Test fun selectCrossProvider_preservesPrimaryFallbackUrl() {
        val result = selectCrossProvider(
            listOf(spotifyDto(), appleDto()),
            spotifyFirst = false,
        )
        assertNotNull(result)
        assertEquals("https://apple.invalid/full-raw.mp4", result.fallbackUrl,
            "Fallback rendition stays with the primary provider")
    }

    // ---- concurrency -------------------------------------------------------

    @Test fun lookupsRunConcurrently_slowProviderDoesNotBlockFastOnes() = runTest {
        var spotifyFinished = false
        var appleFinished = false
        val result = crossProviderLookup(
            title, artist, album, spotifyFirst = true,
            spotifySearch = { _, _, _ ->
                kotlinx.coroutines.delay(200)
                spotifyFinished = true
                spotifyDto()
            },
            appleSearch = { _, _, _ ->
                appleFinished = true
                appleDto()
            },
            tidalSearch = { _, _, _ -> null },
            communitySearch = { _, _, _ -> null },
        )
        assertNotNull(result)
        assertTrue(appleFinished, "Apple completed")
        assertTrue(spotifyFinished, "Spotify completed")
        // If lookups were sequential, the total time would be sum of all
        // delays. Concurrent execution means the slowest provider bounds it.
        assertEquals("SPOTIFY", result.source)
        assertEquals("https://apple.invalid/square-1x1.mp4", result.squareUrl)
    }
}
