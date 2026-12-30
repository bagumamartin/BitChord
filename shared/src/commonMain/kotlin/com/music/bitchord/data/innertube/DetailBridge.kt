package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.BrowseType
import com.music.bitchord.data.model.DetailPage
import com.music.bitchord.data.model.browseTypeOf
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json

/**
 * Swift-facing bridge for browsing detail pages (albums, artists, playlists).
 * Returns the page as serialized JSON. The Swift side decodes into its own
 * model types.
 */
object DetailBridge {

    private val bridgeScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true }

    fun interface DetailCallback {
        fun onResult(json: String?, message: String?)
    }

    fun browse(browseId: String, params: String?, callback: DetailCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                val notes = mutableListOf<String>()
                val response = Innertube.browseCollection(browseId, params, notes::add)
                val header = InnertubeParser.parseBrowseHeader(response)
                val songs = InnertubeParser.collectSongsDeep(response)
                val description = InnertubeParser.parseDescription(response)
                val playlistShelf = InnertubeParser.parsePlaylistShelf(response)
                val library = InnertubeParser.parseLibraryState(response)
                val owned = InnertubeParser.parsePlaylistOwned(response)
                if (notes.isEmpty() && playlistShelf?.songs.orEmpty().isEmpty() && songs.isEmpty()) {
                    notes += "has no songs (${InnertubeParser.outline(response)})"
                }

                val page = DetailPage(
                    browseId = browseId,
                    title = header?.title ?: "",
                    subtitle = header?.subtitle ?: "",
                    thumbnailUrl = header?.thumbnailUrl,
                    songs = playlistShelf?.songs ?: songs,
                    type = browseTypeOf(browseId),
                    sections = emptyList(),
                    description = description,
                    continuation = playlistShelf?.continuation
                        ?: InnertubeParser.continuationToken(response),
                    suggestedSongs = playlistShelf?.suggested.orEmpty(),
                    libraryPlaylistId = library?.playlistId,
                    librarySaved = library?.saved,
                    playlistOwned = owned,
                    isExplicit = header?.isExplicit,
                    note = notes.takeIf { it.isNotEmpty() }?.joinToString("; "),
                )
                Innertube.checkSession(generation)
                callback.onResult(
                    json.encodeToString(DetailPage.serializer(), page),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    fun browseArtist(browseId: String, callback: DetailCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                val response = Innertube.browse(browseId)
                val artistPage = InnertubeParser.parseArtistPage(response)
                val page = DetailPage(
                    browseId = browseId,
                    title = artistPage.name ?: "",
                    subtitle = artistPage.subscriberCountText ?: "",
                    thumbnailUrl = artistPage.thumbnailUrl,
                    songs = artistPage.songs,
                    type = BrowseType.ARTIST,
                    sections = artistPage.sections,
                    description = artistPage.description,
                    subscriberCountText = artistPage.subscriberCountText,
                    monthlyListenerCount = artistPage.monthlyListenerCount,
                    subscription = artistPage.subscription,
                )
                Innertube.checkSession(generation)
                callback.onResult(
                    json.encodeToString(DetailPage.serializer(), page),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    /** Who performed, wrote and produced a song; every list is empty where YouTube has none. */
    fun credits(videoId: String, callback: DetailCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                val credits = SongCreditsParser.parse(
                    Innertube.browse(SongCreditsParser.BROWSE_PREFIX + videoId, hl = "en"),
                )
                Innertube.checkSession(generation)
                callback.onResult(json.encodeToString(SongCredits.serializer(), credits), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    fun more(token: String, callback: DetailCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                val response = Innertube.browseContinuation(token)
                val playlistShelf = InnertubeParser.parsePlaylistShelf(response)
                val songs = playlistShelf?.songs
                    ?: InnertubeParser.collectSongsDeep(response)
                val page = DetailPage(
                    browseId = "",
                    title = "",
                    subtitle = "",
                    thumbnailUrl = null,
                    songs = songs,
                    continuation = playlistShelf?.continuation
                        ?: InnertubeParser.continuationToken(response),
                    suggestedSongs = playlistShelf?.suggested.orEmpty(),
                )
                Innertube.checkSession(generation)
                callback.onResult(json.encodeToString(DetailPage.serializer(), page), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }
}
