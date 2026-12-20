package com.music.bitchord.data.canvas

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import com.music.bitchord.data.settings.AppSettings

object CanvasBridge {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { encodeDefaults = true }
    private val cache = CanvasLookupCache(scope)

    fun interface CanvasCallback {
        fun onResult(json: String?)
    }

    fun lookup(title: String, artist: String, album: String?, callback: CanvasCallback) {
        scope.launch {
            val art = runCatching {
                val cleanTitle = title.cleanedForCanvas()
                val cleanArtist = artist.cleanedForCanvas()
                if (cleanTitle.isBlank() || cleanArtist.isBlank()) return@runCatching null
                val cleanAlbum = album?.cleanedForCanvas()?.takeIf { it.isNotBlank() }
                val spotifyFirst = AppSettings.prioritizeSpotifyCanvas.value
                val key = "song|${cleanTitle.lowercase()}|${cleanArtist.lowercase()}|album=${cleanAlbum?.lowercase().orEmpty()}|spotifyFirst=$spotifyFirst"
                cache.resolve(key) {
                    crossProviderLookup(cleanTitle, cleanArtist, cleanAlbum, spotifyFirst)
                }
            }.getOrNull()
            callback.onResult(art?.encode())
        }
    }

    /**
     * Album-page canvas: ask each catalogue for the release itself (Spotify last).
     * A separate lookup rather than the first track's. Album behavior is
     * intentionally left on the sequential firstHit path — cross-provider
     * pairing applies only to track lookups.
     */
    fun lookupAlbum(album: String, artist: String, callback: CanvasCallback) {
        scope.launch {
            val art = runCatching {
                val name = album.cleanedForCanvas()
                val credit = artist.cleanedForCanvas()
                if (name.isBlank() || credit.isBlank()) return@runCatching null
                val spotifyFirst = AppSettings.prioritizeSpotifyCanvas.value
                val key = "album|${name.lowercase()}|${credit.lowercase()}|spotifyFirst=$spotifyFirst"
                cache.resolve(key) {
                    if (spotifyFirst) firstHit(
                        { SpotifyCanvas.searchAlbum(name, credit) },
                        { AppleMusicCanvas.searchAlbum(name, credit) },
                        { TidalCanvas.searchAlbum(name, credit) },
                        { CommunityCanvas.searchAlbum(name, credit) },
                    ) { it.matches(name, credit, name) }
                    else firstHit(
                        { AppleMusicCanvas.searchAlbum(name, credit) },
                        { TidalCanvas.searchAlbum(name, credit) },
                        { CommunityCanvas.searchAlbum(name, credit) },
                        { SpotifyCanvas.searchAlbum(name, credit) },
                    ) { it.matches(name, credit, name) }
                }
            }.getOrNull()
            callback.onResult(art?.encode())
        }
    }

    private fun CanvasArtworkDto.encode(): String? =
        json.encodeToString(
            Payload.serializer(),
            Payload(
                url, source, fallbackUrl, squareUrl, backdropUrl,
                candidateTitle = title,
                candidateArtist = artist,
                candidateAlbum = album,
                candidateDurationMs = durationMs,
                candidateTrackId = trackId,
            ),
        )

    private suspend fun firstHit(
        vararg sources: suspend () -> CanvasArtworkDto?,
        accept: (CanvasArtworkDto) -> Boolean,
    ): CanvasArtworkDto? {
        for (source in sources) {
            val found = runCatching { source() }.getOrNull() ?: continue
            if (!accept(found)) continue
            return found
        }
        return null
    }

    @Serializable
    private data class Payload(
        val url: String,
        val source: String,
        val fallbackUrl: String? = null,
        val squareUrl: String? = null,
        val backdropUrl: String? = null,
        /** Candidate metadata for the Swift-side confidence matcher. All
         *  optional so older cached payloads still decode. */
        val candidateTitle: String? = null,
        val candidateArtist: String? = null,
        val candidateAlbum: String? = null,
        val candidateDurationMs: Long? = null,
        val candidateTrackId: String? = null,
    )
}

/**
 * Track lookup with cross-provider pairing. All four catalogues are queried
 * concurrently; the results are then combined so that:
 *
 * - [CanvasArtworkDto.url] / [CanvasArtworkDto.source] / [CanvasArtworkDto.fallbackUrl]
 *   come from the first match in the [spotifyFirst] preference order — the
 *   primary clip for ordinary non-lyrics surfaces.
 * - [CanvasArtworkDto.backdropUrl] always prefers Spotify's clip when Spotify
 *   matched, regardless of preference order — Spotify Canvas is the fullscreen
 *   lyrics backdrop.
 * - [CanvasArtworkDto.squareUrl] prefers a non-Spotify provider's square
 *   rendition when one matched, so an Apple/Tidal/community square cover can
 *   play simultaneously with a Spotify backdrop.
 *
 * Provider functions are injectable so tests can drive the real selection logic
 * with fakes. The [CanvasLookupCache] semaphore bounds concurrent lookups.
 */
internal suspend fun crossProviderLookup(
    cleanTitle: String,
    cleanArtist: String,
    cleanAlbum: String?,
    spotifyFirst: Boolean,
    spotifySearch: suspend (String, String, String?) -> CanvasArtworkDto? = { t, a, al -> SpotifyCanvas.search(t, a, al) },
    appleSearch: suspend (String, String, String?) -> CanvasArtworkDto? = { t, a, al -> AppleMusicCanvas.search(t, a, al) },
    tidalSearch: suspend (String, String, String?) -> CanvasArtworkDto? = { t, a, al -> TidalCanvas.search(t, a, al) },
    communitySearch: suspend (String, String, String?) -> CanvasArtworkDto? = { t, a, al -> CommunityCanvas.search(t, a, al) },
): CanvasArtworkDto? = coroutineScope {
    val spotify = async { runCatching { spotifySearch(cleanTitle, cleanArtist, cleanAlbum) }.getOrNull() }
    val apple = async { runCatching { appleSearch(cleanTitle, cleanArtist, cleanAlbum) }.getOrNull() }
    val tidal = async { runCatching { tidalSearch(cleanTitle, cleanArtist, cleanAlbum) }.getOrNull() }
    val community = async { runCatching { communitySearch(cleanTitle, cleanArtist, cleanAlbum) }.getOrNull() }

    val raw = listOf(spotify.await(), apple.await(), tidal.await(), community.await())
    val matches = raw.mapNotNull { dto ->
        dto?.takeIf { it.matches(cleanTitle, cleanArtist, cleanAlbum) }
    }
    if (matches.isEmpty()) return@coroutineScope null

    selectCrossProvider(matches, spotifyFirst)
}

/**
 * Pure selection over already-fetched, already-match-filtered provider results.
 * Extracted so the pairing rules are testable without network or cache.
 */
internal fun selectCrossProvider(
    matches: List<CanvasArtworkDto>,
    spotifyFirst: Boolean,
): CanvasArtworkDto? {
    if (matches.isEmpty()) return null

    val preferenceOrder = if (spotifyFirst) {
        listOf("SPOTIFY", "apple", "tidal", "community")
    } else {
        listOf("apple", "tidal", "community", "SPOTIFY")
    }

    val primary = preferenceOrder.firstNotNullOfOrNull { source ->
        matches.firstOrNull { it.source == source }
    } ?: matches.first()

    // Backdrop: always Spotify when Spotify matched — the fullscreen lyrics
    // backdrop is Spotify Canvas regardless of the primary preference.
    val spotifyMatch = matches.firstOrNull { it.source == "SPOTIFY" }
    val backdropUrl = spotifyMatch?.url ?: primary.url

    // Square cover: prefer the first non-Spotify match that carries a square
    // rendition, following the same preference order (minus Spotify). This is
    // what lets an Apple square cover pair with a Spotify backdrop.
    val squarePreferenceOrder = preferenceOrder.filter { it != "SPOTIFY" }
    val nonSpotifySquare = squarePreferenceOrder.firstNotNullOfOrNull { source ->
        matches.firstOrNull { it.source == source }?.squareUrl
    }
    val squareUrl = nonSpotifySquare ?: primary.squareUrl ?: primary.url

    return primary.copy(squareUrl = squareUrl, backdropUrl = backdropUrl)
}
