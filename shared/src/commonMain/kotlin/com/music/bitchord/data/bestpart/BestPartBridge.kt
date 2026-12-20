package com.music.bitchord.data.bestpart

import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.innertube.Innertube
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Swift-facing bridge for "Best Part" — fetches the YouTube "Most replayed"
 * heatmap for a videoId, runs [BestPartSelector] over it, and returns the
 * result as JSON. Caches per videoId in memory; the Swift side persists to
 * disk. Coalesces in-flight fetches for the same videoId.
 *
 * The fetch is deliberately low-priority and lazy: it runs after playback
 * has already started and never blocks first audio. When the WEB_REMIX
 * `next` response carries no heatmap, a plain WEB `next` call to
 * youtube.com is tried as a fallback — some clients return the heatmap and
 * others do not.
 */
object BestPartBridge {

    private val bridgeScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true }

    /** In-memory cache: videoId → result (null means "fetched, no best part"). */
    private val cache = mutableMapOf<String, BestPartResult?>()
    private val cacheLock = Mutex()

    /** In-flight fetches, coalesced per videoId. */
    private val inFlight = mutableMapOf<String, MutableList<(BestPartResult?) -> Unit>>()
    private val inFlightLock = Mutex()

    fun interface BestPartCallback {
        fun onResult(json: String?, message: String?)
    }

    /**
     * Fetch the best part for [videoId]. The callback receives a JSON-encoded
     * [BestPartResult] on success, or null JSON with a null message when the
     * track has no meaningful best part (flat curve, too short, no heatmap).
     * A non-null message means the fetch itself failed.
     *
     * @param lyricLineStartsMillis synced lyric line start times for snapping
     * @param downbeatMillis analyzer downbeat times for snapping
     * @param trackDurationMillis full track duration for edge trimming
     */
    fun fetch(
        videoId: String,
        trackDurationMillis: Long,
        lyricLineStartsMillis: List<Long> = emptyList(),
        downbeatMillis: List<Long> = emptyList(),
        callback: BestPartCallback,
    ) {
        bridgeScope.launch {
            // Serve from cache when present.
            cacheLock.withLock {
                if (cache.containsKey(videoId)) {
                    val cached = cache[videoId]
                    callback.onResult(
                        cached?.let { json.encodeToString(BestPartResult.serializer(), it) },
                        null,
                    )
                    return@launch
                }
            }

            // Coalesce: if a fetch for this videoId is already running, attach.
            val shouldFetch = inFlightLock.withLock {
                val existing = inFlight[videoId]
                if (existing != null) {
                    existing.add { result -> deliver(result, callback) }
                    false
                } else {
                    inFlight[videoId] = mutableListOf({ result -> deliver(result, callback) })
                    true
                }
            }
            if (!shouldFetch) return@launch

            val result = try {
                computeBestPart(videoId, trackDurationMillis, lyricLineStartsMillis, downbeatMillis)
            } catch (e: Throwable) {
                DebugLog.d("BestPart fetch failed for $videoId: ${e.message}")
                null
            }

            cacheLock.withLock { cache[videoId] = result }

            val waiters = inFlightLock.withLock {
                inFlight.remove(videoId) ?: emptyList()
            }
            waiters.forEach { it(result) }
        }
    }

    private fun deliver(result: BestPartResult?, callback: BestPartCallback) {
        callback.onResult(
            result?.let { json.encodeToString(BestPartResult.serializer(), it) },
            null,
        )
    }

    private suspend fun computeBestPart(
        videoId: String,
        trackDurationMillis: Long,
        lyricLineStartsMillis: List<Long>,
        downbeatMillis: List<Long>,
    ): BestPartResult? {
        val generation = Innertube.sessionGeneration

        // Try the WEB_REMIX next first — it is what the app already uses.
        var markers = try {
            Innertube.checkSession(generation)
            val response = Innertube.next(videoId)
            HeatmapParser.parse(response)
        } catch (e: Throwable) {
            DebugLog.d("BestPart: WEB_REMIX next failed: ${e.message}")
            null
        }

        // Fall back to a plain WEB next against youtube.com when WEB_REMIX
        // returned no heatmap — the WEB client carries it more reliably.
        if (markers.isNullOrEmpty()) {
            markers = try {
                Innertube.checkSession(generation)
                val response = Innertube.nextWeb(videoId)
                HeatmapParser.parse(response)
            } catch (e: Throwable) {
                DebugLog.d("BestPart: WEB next fallback failed: ${e.message}")
                null
            }
        }

        if (markers.isNullOrEmpty()) return null
        Innertube.checkSession(generation)

        return BestPartSelector.select(
            markers = markers,
            trackDurationMillis = trackDurationMillis,
            lyricLineStartsMillis = lyricLineStartsMillis,
            downbeatMillis = downbeatMillis,
        )
    }

    /** Clear the in-memory cache (e.g. on account change). */
    fun clearCache() {
        bridgeScope.launch {
            cacheLock.withLock { cache.clear() }
        }
    }

    /** Pre-populate the cache from a persisted store (called by Swift at launch). */
    fun primeCache(videoId: String, resultJson: String?) {
        bridgeScope.launch {
            val result = resultJson?.let {
                runCatching { json.decodeFromString(BestPartResult.serializer(), it) }.getOrNull()
            }
            cacheLock.withLock { cache[videoId] = result }
        }
    }
}
