package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.Song
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json

/**
 * Swift-facing bridge for the AutoPlay radio — the `next` endpoint that
 * returns related tracks after the current queue runs out.
 */
object AutoPlayBridge {

    private val bridgeScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true }
    private val songListSerializer = ListSerializer(Song.serializer())

    fun interface AutoPlayCallback {
        fun onResult(json: String?, message: String?)
    }

    /**
     * [followsVideo] keeps a music video's station on music videos, as YouTube
     * built it; otherwise every row is the catalogue song.
     */
    fun related(videoId: String, followsVideo: Boolean, callback: AutoPlayCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                val response = Innertube.next(videoId)
                val songs = station(InnertubeParser.parseWatchQueue(response), videoId, followsVideo)
                Innertube.checkSession(generation)
                callback.onResult(
                    json.encodeToString(songListSerializer, songs),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    /**
     * The seed's own row says which kind it is. Most rows carry both cuts of a
     * track, so the kind that is wanted is nearly always there; songs stand in
     * when it is not.
     */
    internal fun station(rows: List<Song>, seed: String, followsVideo: Boolean): List<Song> {
        val pictures = followsVideo && rows.any { it.videoId == seed && it.isVideo }
        return rows.filter { it.isVideo == pictures }.let { kept ->
            // The seed alone is not a station.
            if (pictures && kept.none { it.videoId != seed }) rows.filterNot { it.isVideo } else kept
        }
    }

    /**
     * What [videoId] itself is, video or song, or null when YouTube does not
     * say: a link carries only the id.
     */
    fun song(videoId: String, callback: AutoPlayCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                val song = InnertubeParser.parseWatchQueue(Innertube.next(videoId))
                    .firstOrNull { it.videoId == videoId }
                Innertube.checkSession(generation)
                callback.onResult(song?.let { json.encodeToString(Song.serializer(), it) }, null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }
}
