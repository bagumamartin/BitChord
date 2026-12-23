package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.HomeFeed
import com.music.bitchord.data.model.HomeShelf
import com.music.bitchord.data.model.Song
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json

/**
 * Signed-in library shelves — playlists, albums, artists — matching upstream
 * `LibraryScreen`. Track lists are not drawn as card rows: a run of songs
 * from one album becomes a row of identical sleeves.
 */
object LibraryBridge {

    private const val LIBRARY_SONGS = "FEmusic_liked_videos"
    private const val MIXED_FOR_YOU = "FEmusic_mixed_for_you"

    private val bridgeScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true }

    private val FEEDS = listOf(
        "Playlists" to "FEmusic_liked_playlists",
        "Albums" to "FEmusic_liked_albums",
        "Artists" to "FEmusic_library_corpus_track_artists",
        "Subscriptions" to "FEmusic_library_corpus_artists",
    )

    fun interface FeedCallback {
        fun onResult(json: String?, message: String?)
    }

    /**
     * Songs explicitly added to the library (`FEmusic_liked_videos`) —
     * distinct from Liked Music, which is a rating, not membership. Same
     * `[Song]` JSON contract as the history bridge, decoded Apple-side into
     * `[YouTubeSong]`.
     */
    fun librarySongs(callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.ensureSessionScope()
                if (Innertube.cookie == null) {
                    Innertube.checkSession(generation)
                    callback.onResult(
                        json.encodeToString(ListSerializer(Song.serializer()), emptyList()),
                        null,
                    )
                    return@launch
                }
                val songs = LinkedHashMap<String, Song>()
                var page = Innertube.browse(LIBRARY_SONGS)
                var token = InnertubeParser.continuationToken(page)
                InnertubeParser.collectSongsDeep(page).forEach { songs.getOrPut(it.videoId) { it } }
                val seenTokens = HashSet<String>()
                var pages = 1
                while (token != null && pages < 12 && seenTokens.add(token)) {
                    Innertube.checkSession(generation)
                    page = Innertube.browseContinuation(token)
                    val before = songs.size
                    InnertubeParser.collectSongsDeep(page).forEach { songs.getOrPut(it.videoId) { it } }
                    if (songs.size == before) break
                    token = InnertubeParser.continuationToken(page)
                    pages += 1
                }
                Innertube.checkSession(generation)
                callback.onResult(json.encodeToString(ListSerializer(Song.serializer()), songs.values.toList()), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    fun madeForYou(callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.ensureSessionScope()
                if (Innertube.cookie == null) {
                    Innertube.checkSession(generation)
                    callback.onResult(
                        json.encodeToString(HomeFeed.serializer(), HomeFeed(emptyList())),
                        null,
                    )
                    return@launch
                }
                val gridItems = fetchAllLibraryItems(MIXED_FOR_YOU, generation)
                val shelves = if (gridItems.isNotEmpty()) {
                    listOf(HomeShelf("Made for You", gridItems))
                } else {
                    InnertubeParser.parseHome(Innertube.browse(MIXED_FOR_YOU))
                }
                Innertube.checkSession(generation)
                callback.onResult(
                    json.encodeToString(HomeFeed.serializer(), HomeFeed(shelves)),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    /**
     * The first page of Home or Mixed for You as it reads in English.
     *
     * YouTube tells an account's mixes apart, and marks its Listen again shelf,
     * by title alone. The ids are the same in every language, so callers match
     * on those and take only the names from here.
     */
    fun inEnglish(mixes: Boolean, callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.ensureSessionScope()
                val page = Innertube.browse(if (mixes) MIXED_FOR_YOU else "FEmusic_home", hl = "en")
                val grid = if (mixes) InnertubeParser.parseLibraryItems(page) else emptyList()
                val shelves = if (grid.isEmpty()) InnertubeParser.parseHome(page) else listOf(HomeShelf("Mixes", grid))
                Innertube.checkSession(generation)
                callback.onResult(json.encodeToString(HomeFeed.serializer(), HomeFeed(shelves)), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    fun library(callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.ensureSessionScope()
                if (Innertube.cookie == null) {
                    Innertube.checkSession(generation)
                    callback.onResult(
                        json.encodeToString(HomeFeed.serializer(), HomeFeed(emptyList())),
                        null,
                    )
                    return@launch
                }
                val shelves = coroutineScope {
                    FEEDS.map { (title, browseId) ->
                        async {
                            val items = fetchAllLibraryItems(browseId, generation)
                            HomeShelf(title, items)
                        }
                    }.awaitAll().filter { it.items.isNotEmpty() }
                }
                Innertube.checkSession(generation)
                callback.onResult(
                    json.encodeToString(HomeFeed.serializer(), HomeFeed(shelves)),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    /**
     * Walks all continuation pages of a signed-in library browse endpoint
     * (Albums, Artists, Playlists, Subscriptions, Made for You) up to 12 pages
     * so large libraries aren't truncated at YouTube Music's ~100-item first page.
     */
    private suspend fun fetchAllLibraryItems(browseId: String, generation: Long): List<com.music.bitchord.data.model.ShelfItem> {
        val out = LinkedHashMap<String, com.music.bitchord.data.model.ShelfItem>()
        var page = Innertube.browse(browseId)
        InnertubeParser.parseLibraryItems(page).forEach { item ->
            val key = item.browseId ?: item.videoId ?: item.title
            out.getOrPut(key) { item }
        }
        var token = InnertubeParser.continuationToken(page)
        val seenTokens = HashSet<String>()
        var pages = 1
        while (token != null && pages < 12 && seenTokens.add(token)) {
            Innertube.checkSession(generation)
            page = Innertube.browseContinuation(token)
            val before = out.size
            InnertubeParser.parseLibraryItems(page).forEach { item ->
                val key = item.browseId ?: item.videoId ?: item.title
                out.getOrPut(key) { item }
            }
            if (out.size == before) break
            token = InnertubeParser.continuationToken(page)
            pages += 1
        }
        return out.values.toList()
    }
}
