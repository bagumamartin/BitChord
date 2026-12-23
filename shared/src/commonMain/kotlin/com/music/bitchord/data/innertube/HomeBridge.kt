package com.music.bitchord.data.innertube

import com.music.bitchord.data.DebugLog

import com.music.bitchord.data.model.HomeFeed
import com.music.bitchord.data.model.HomeShelf
import com.music.bitchord.data.model.MoodGenreSection
import com.music.bitchord.data.model.RecapPage
import com.music.bitchord.data.model.ShelfItem
import com.music.bitchord.data.model.ShelfLayout
import com.music.bitchord.data.model.Song
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.concurrent.atomics.AtomicLong
import kotlin.concurrent.atomics.AtomicReference
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json

/**
 * Home / Explore / history, matching upstream `YtMusicRepository`:
 * Home = recently played (signed-in) + FEmusic_home + the upstream
 * FEmusic_new_releases and FEmusic_explore supplements, plus FEmusic_home's
 * continuation for signed-in paging.
 */
@OptIn(ExperimentalAtomicApi::class)
object HomeBridge {

    private val bridgeScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true }

    private const val HISTORY = "FEmusic_history"
    private const val RECAP_REQUEST = "\u0000recap"
    private const val RECENT_TITLE = "Recents"
    private const val RECENT_LIMIT = 20

    private data class FeedBatch(
        val index: Int,
        val shelves: List<HomeShelf> = emptyList(),
        val recap: RecapPage? = null,
        val isRecap: Boolean = false,
    )

    fun interface FeedCallback {
        fun onResult(json: String?, message: String?)
    }

    fun interface MoodCallback {
        fun onResult(json: String?, message: String?)
    }

    fun interface ArtworkCallback {
        fun onResult(url: String?, message: String?)
    }

    /**
     * Category shelves, kept so a category's cover and its contents are one
     * request rather than two. Only identical active requests share a flight;
     * the app-owned page repository controls freshness and disk persistence.
     */
    private val moodLock = Mutex()
    private val moodGenreFlights = mutableMapOf<String, Deferred<List<HomeShelf>>>()
    private val requestIds = AtomicLong(0)
    private val requests = AtomicReference<Map<Long, Job>>(emptyMap())
    private fun updateRequests(change: (Map<Long, Job>) -> Map<Long, Job>) {
        while (true) {
            val old = requests.load()
            if (requests.compareAndSet(old, change(old))) return
        }
    }
    fun interface ProgressiveCallback {
        fun onResult(json: String?, complete: Boolean, message: String?)
    }
    fun cancelFeed(requestId: Long) { requests.load()[requestId]?.cancel() }
    fun homeProgressive(callback: ProgressiveCallback): Long = startFeed(true, callback)
    fun exploreProgressive(callback: ProgressiveCallback): Long = startFeed(false, callback)

    private fun startFeed(home: Boolean, callback: ProgressiveCallback): Long {
        val id = requestIds.fetchAndAdd(1) + 1
        val generation = Innertube.sessionGeneration
        val job = bridgeScope.launch(start = CoroutineStart.LAZY) {
            try {
                Innertube.ensureSessionScope()
                if (Innertube.cookie == null) Innertube.ensureVisitorData()
                Innertube.checkSession(generation)
                progressiveFeed(home, generation, publish = { feed, complete ->
                    callback.onResult(json.encodeToString(HomeFeed.serializer(), feed), complete, null)
                })
            } catch (e: Throwable) {
                callback.onResult(null, true, e.message ?: "Feed unavailable")
            } finally { updateRequests { it - id } }
        }
        updateRequests { it + (id to job) }
        job.start()
        return id
    }

    internal suspend fun progressiveFeed(
        home: Boolean, generation: Long,
        publish: (HomeFeed, Boolean) -> Unit,
        browse: suspend (String) -> kotlinx.serialization.json.JsonObject = { Innertube.browse(it) },
        recapLanding: suspend () -> kotlinx.serialization.json.JsonObject = { Innertube.recapLanding() },
    ) = coroutineScope {
        // Supplements are independent and never hold the primary feed off screen.
        val parts = mutableListOf<List<HomeShelf>>()
        val extras = if (home) listOf(HISTORY, "FEmusic_new_releases", "FEmusic_explore", RECAP_REQUEST)
            else listOf("FEmusic_charts")
        val completed = kotlinx.coroutines.channels.Channel<FeedBatch>(extras.size + 1)
        val primary = async {
            val response = browse(if (home) "FEmusic_home" else "FEmusic_explore")
            completed.send(FeedBatch(-1, InnertubeParser.parseHome(response)))
            response
        }
        val extraJobs = extras.mapIndexed { index, name ->
            launch {
                val batch = try {
                    when (name) {
                        RECAP_REQUEST -> {
                            if (Innertube.cookie == null) FeedBatch(index, isRecap = true)
                            else {
                                val recap = try {
                                    InnertubeParser.parseRecap(recapLanding()).takeUnless { it.isEmpty }
                                } catch (e: CancellationException) { throw e }
                                  catch (_: Exception) { null }
                                FeedBatch(index, recap = recap, isRecap = true)
                            }
                        }
                        HISTORY -> {
                            val shelves = if (Innertube.cookie == null) emptyList() else {
                                val songs = InnertubeParser.collectSongsDeep(browse(name)).distinctBy { it.videoId }.take(RECENT_LIMIT)
                                if (songs.isEmpty()) emptyList() else listOf(HomeShelf(
                                    title = RECENT_TITLE,
                                    items = songs.map {
                                        ShelfItem(it.title, it.artist, it.thumbnailUrl, it.videoId, null, it.isExplicit, it.isVideo)
                                    },
                                    layout = ShelfLayout.LIST,
                                ))
                            }
                            FeedBatch(index, shelves)
                        }
                        else -> FeedBatch(index, InnertubeParser.parseHome(browse(name)))
                    }
                } catch (e: CancellationException) { throw e }
                  catch (_: Exception) { FeedBatch(index) }
                completed.send(batch)
            }
        }
        try {
            // Home publishes each batch as it arrives. Only history jumps
            // ahead of existing shelves. Explore keeps its charts at the end.
            var token: String? = null
            var chips = emptyList<com.music.bitchord.data.model.HomeChip>()
            var recap: RecapPage? = null
            repeat(extras.size + 1) { count ->
                val batch = completed.receive()
                if (batch.isRecap) recap = batch.recap
                if (batch.index == -1) {
                    val response = primary.await()
                    token = InnertubeParser.continuationToken(response)
                    if (home) chips = InnertubeParser.parseHomeChips(response)
                }
                if (batch.shelves.isNotEmpty()) {
                    if ((home && batch.index == 0) || (!home && batch.index == -1)) parts.add(0, batch.shelves)
                    else parts.add(batch.shelves)
                }
                Innertube.checkSession(generation)
                val shelves = if (home) parts.flatten() else parts.flatten().distinctBy { it.title.lowercase() }
                val complete = count == extras.size
                if (complete) check(shelves.isNotEmpty()) { "No results from YouTube Music" }
                if (shelves.isNotEmpty()) publish(HomeFeed(shelves, token, chips, recap), complete)
            }
        } finally { extraJobs.forEach { it.cancel() }; completed.close() }
    }

    fun home(callback: FeedCallback) {
        homeProgressive { payload, complete, message ->
            if (complete) callback.onResult(payload, message)
        }
    }

    /**
     * The server-defined mood and genre categories behind Explore.
     *
     * Separate from [explore] because it is a different browse response with a
     * different shape: shelves the app chose to show, versus categories YouTube
     * itself defines. Explore paints the shelves and the categories, so both are
     * needed, and neither can be derived from the other.
     */
    fun moodAndGenres(callback: MoodCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.ensureSessionScope()
                if (Innertube.cookie == null) Innertube.ensureVisitorData()
                // hl="en": the Swift side resolves mood categories by their
                // English names and scores shelves against English scene words,
                // so this one request keeps English while gl stays real.
                val sections = InnertubeParser.parseMoodAndGenres(
                    Innertube.browse("FEmusic_moods_and_genres", hl = "en")
                )
                check(sections.isNotEmpty()) { "No mood or genre categories" }
                callback.onResult(
                    json.encodeToString(
                        ListSerializer(MoodGenreSection.serializer()), sections
                    ),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    /**
     * The playlist shelves behind one mood/genre category.
     *
     * Cached because the same response supplies the category's tile artwork, so
     * without the cache a listener who taps a category whose cover has already
     * appeared waits for the same bytes twice. Keyed by browse id *and* params:
     * two categories can share an id and differ only by params, and collapsing
     * them would show one category's playlists under another's name.
     */
    private suspend fun categoryShelves(browseId: String, params: String?): List<HomeShelf> {
        val generation = Innertube.sessionGeneration
        val key = "$generation:$browseId:${params.orEmpty()}"
        val flight = moodLock.withLock {
            Innertube.checkSession(generation)
            // A finished category stays here for the session: the tile's cover
            // and the page behind it read the same response, and a tap on a
            // tile whose art has appeared should not fetch it again. Another
            // session's entries can never be read (the key carries the
            // generation), so they go as soon as a new one asks.
            moodGenreFlights.keys.removeAll { !it.startsWith("$generation:") }
            moodGenreFlights[key] ?: bridgeScope.async(start = CoroutineStart.LAZY) {
                // hl="en": MoodStation scores these shelves against English
                // scene words; the real gl still rides along.
                val shelves = InnertubeParser.parseHome(Innertube.browse(browseId, params, hl = "en"))
                Innertube.checkSession(generation)
                shelves
            }.also { moodGenreFlights[key] = it; it.start() }
        }
        try { return flight.await().also { Innertube.checkSession(generation) } }
        catch (e: Throwable) {
            // Only a failure is forgotten, so the next tap tries again; a
            // result is the cache.
            moodLock.withLock { if (moodGenreFlights[key] === flight) moodGenreFlights.remove(key) }
            throw e
        }
    }

    fun moodGenreShelves(browseId: String, params: String?, callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                val shelves = categoryShelves(browseId, params)
                callback.onResult(json.encodeToString(HomeFeed.serializer(), HomeFeed(shelves)), null)
            } catch (e: Throwable) { callback.onResult(null, e.message ?: "Category unavailable") }
        }
    }
    fun moodGenreArtwork(browseId: String, params: String?, callback: ArtworkCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                val cover = categoryShelves(browseId, params).asSequence().flatMap { it.items.asSequence() }
                    .mapNotNull { it.thumbnailUrl }.firstOrNull { it.isNotBlank() }
                callback.onResult(cover, null)
            } catch (e: Throwable) { callback.onResult(null, e.message ?: "Artwork unavailable") }
        }
    }

    fun homeChip(params: String, callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.ensureSessionScope()
                Innertube.checkSession(generation)
                val page = Innertube.browse("FEmusic_home", params)
                Innertube.checkSession(generation)
                val feed = HomeFeed(InnertubeParser.parseHome(page), InnertubeParser.continuationToken(page))
                callback.onResult(json.encodeToString(HomeFeed.serializer(), feed), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: "Home filter unavailable")
            }
        }
    }

    fun collection(browseId: String, params: String?, token: String?, callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.ensureSessionScope()
                Innertube.checkSession(generation)
                val response = if (token == null) Innertube.browse(browseId, params)
                    else Innertube.browseContinuation(token)
                Innertube.checkSession(generation)
                val items = InnertubeParser.collectionItems(response)
                val shelves = if (items.isEmpty()) emptyList() else listOf(HomeShelf(title = "", items = items))
                val feed = HomeFeed(shelves, InnertubeParser.continuationToken(response))
                callback.onResult(json.encodeToString(HomeFeed.serializer(), feed), null)
            } catch (e: Throwable) { callback.onResult(null, e.message ?: "Collection unavailable") }
        }
    }

    fun moreHome(token: String, callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.ensureSessionScope()
                val response = Innertube.browseContinuation(token)
                val feed = HomeFeed(
                    shelves = InnertubeParser.parseHomeContinuation(response),
                    continuation = InnertubeParser.continuationToken(response),
                )
                callback.onResult(json.encodeToString(HomeFeed.serializer(), feed), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    fun explore(callback: FeedCallback) {
        exploreProgressive { payload, complete, message ->
            if (complete) callback.onResult(payload, message)
        }
    }

    fun moreExplore(token: String, callback: FeedCallback) {
        moreHome(token, callback)
    }

    fun history(callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.ensureSessionScope()
                if (Innertube.cookie == null) {
                    callback.onResult(
                        json.encodeToString(ListSerializer(Song.serializer()), emptyList()),
                        null,
                    )
                    return@launch
                }
                val songs = fetchHistory()
                callback.onResult(json.encodeToString(ListSerializer(Song.serializer()), songs), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    /**
     * The listener's own Recaps page (`FErecap_landing`). Empty pages (a
     * signed-out session, or an account with no recaps yet) come back as an
     * empty [RecapPage] rather than an error, so Home can simply show nothing.
     */
    fun recap(callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.ensureSessionScope()
                Innertube.checkSession(generation)
                if (Innertube.cookie == null) {
                    callback.onResult(json.encodeToString(HomeFeed.serializer(), HomeFeed(shelves = emptyList())), null)
                    return@launch
                }
                val page = InnertubeParser.parseRecap(Innertube.recapLanding())
                Innertube.checkSession(generation)
                callback.onResult(
                    json.encodeToString(HomeFeed.serializer(), HomeFeed(shelves = emptyList(), recap = page.takeUnless { it.isEmpty })),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: "Recap unavailable")
            }
        }
    }

    /**
     * The year's playlists as this account has them: the shelf's, then all of
     * them. No shelves when YouTube had none to give.
     */
    fun yearPlaylists(callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.ensureSessionScope()
                Innertube.checkSession(generation)
                val found = YearPlaylists.load()
                Innertube.checkSession(generation)
                val shelves = found?.let { listOf(HomeShelf("row", it.row), HomeShelf("all", it.all)) }
                callback.onResult(json.encodeToString(HomeFeed.serializer(), HomeFeed(shelves = shelves.orEmpty())), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: "Playlists unavailable")
            }
        }
    }

    /**
     * The dedicated Recents shelf alone, for swapping in place when a play has
     * been registered and Home becomes visible again (upstream's
     * `refreshHomeRecents`). Never touches the rest of the Home feed.
     */
    fun recents(callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.ensureSessionScope()
                Innertube.checkSession(generation)
                val shelf = if (Innertube.cookie == null) null else recentlyPlayed()
                Innertube.checkSession(generation)
                callback.onResult(
                    json.encodeToString(HomeFeed.serializer(), HomeFeed(shelves = listOfNotNull(shelf))),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: "Recents unavailable")
            }
        }
    }

    private fun feed(browseIds: List<String>, callback: FeedCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.ensureSessionScope()
                if (Innertube.cookie == null) Innertube.ensureVisitorData()
                val shelves = browseIds
                    .map { id ->
                        async {
                            runCatching { InnertubeParser.parseHome(Innertube.browse(id)) }
                                .getOrDefault(emptyList())
                        }
                    }
                    .awaitAll()
                    .flatten()
                    .distinctBy { it.title.lowercase() }
                check(shelves.isNotEmpty()) { "No results from YouTube Music" }
                callback.onResult(
                    json.encodeToString(HomeFeed.serializer(), HomeFeed(shelves)),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    private suspend fun recentlyPlayed(): HomeShelf? {
        if (Innertube.cookie == null) return null
        val songs = fetchHistory().take(RECENT_LIMIT)
        if (songs.isEmpty()) return null
        return HomeShelf(
            title = RECENT_TITLE,
            items = songs.map {
                ShelfItem(
                    title = it.title,
                    subtitle = it.artist,
                    thumbnailUrl = it.thumbnailUrl,
                    videoId = it.videoId,
                    browseId = null,
                    isExplicit = it.isExplicit,
                    isVideo = it.isVideo,
                )
            },
            layout = ShelfLayout.LIST,
        )
    }

    private suspend fun fetchHistory(): List<Song> =
        InnertubeParser.collectSongsDeep(Innertube.browse(HISTORY)).distinctBy { it.videoId }
}
