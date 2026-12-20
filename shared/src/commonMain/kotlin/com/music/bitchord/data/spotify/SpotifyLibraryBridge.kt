package com.music.bitchord.data.spotify

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * Swift-facing bridge over [SpotifyLibrary].
 *
 * One call per thing the library browser does — list the account's playlists
 * (Liked Songs first), load one playlist's tracks with per-page progress, and
 * fetch a playlist's full-size cover — so the Swift UI can fill in as the
 * pages arrive instead of waiting for the whole list.
 */
object SpotifyLibraryBridge {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    fun interface ResultCallback {
        fun onResult(json: String?, message: String?)
    }

    /** The signed-in Spotify account's playlists, Liked Songs first. */
    fun playlists(callback: ResultCallback) = deliver(callback) {
        val items = SpotifyLibrary.playlists().map { playlist ->
            buildJsonObject {
                put("id", playlist.id)
                put("name", playlist.name)
                put("owner", playlist.owner)
                put("imageUrl", playlist.imageUrl)
            }
        }
        buildJsonObject { put("playlists", JsonArray(items)) }.toString()
    }

    /** A playlist's tracks. [onPage] fires after each page with the running list. */
    fun tracks(
        playlistId: String,
        onPage: (String) -> Unit,
        callback: ResultCallback,
    ) = scope.launch {
        try {
            val tracks = SpotifyLibrary.tracks(playlistId) { soFar ->
                onPage(encodeTracks(soFar))
            }
            callback.onResult(encodeTracks(tracks), null)
        } catch (e: Throwable) {
            callback.onResult(null, e.message ?: e.toString())
        }
    }

    /** A playlist's cover at its largest size. */
    fun cover(playlistId: String, callback: ResultCallback) = deliver(callback) {
        val url = SpotifyLibrary.cover(playlistId)
        buildJsonObject { put("imageUrl", url) }.toString()
    }

    private fun encodeTracks(tracks: List<SpotifyTrack>): String =
        buildJsonObject {
            put(
                "tracks",
                JsonArray(tracks.map { track ->
                    buildJsonObject {
                        put("id", track.id)
                        put("title", track.title)
                        put("artist", track.artist)
                        put("album", track.album)
                        put("durationMs", track.durationMs)
                        put("imageUrl", track.imageUrl)
                    }
                }),
            )
        }.toString()

    private fun deliver(callback: ResultCallback, block: suspend () -> String) {
        scope.launch {
            try {
                callback.onResult(block(), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }
}
