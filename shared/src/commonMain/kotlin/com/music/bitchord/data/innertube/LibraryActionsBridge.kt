package com.music.bitchord.data.innertube

import com.music.bitchord.data.LikeState
import com.music.bitchord.data.model.LikeStatus
import com.music.bitchord.data.model.PlaylistPrivacy
import com.music.bitchord.data.model.SongMenu
import com.music.bitchord.data.model.UserPlaylist
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json

/**
 * Swift-facing writes: like, save, playlists. Same Innertube endpoints as
 * upstream `YtMusicRepository`.
 */
object LibraryActionsBridge {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { encodeDefaults = true; ignoreUnknownKeys = true }

    /** Songs per playlist edit, upstream's figure. */
    private const val EDIT_CHUNK = 50
    private const val MAX_PAGES = 100

    fun interface DoneCallback {
        fun onResult(ok: Boolean, message: String?)
    }

    fun interface JsonCallback {
        fun onResult(json: String?, message: String?)
    }

    fun rate(videoId: String, status: String, callback: DoneCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                val target = LikeStatus.valueOf(status)
                Innertube.rate(videoId, target)
                Innertube.checkSession(generation)
                LikeState.set(videoId, target)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    fun likeStatus(videoId: String): String =
        LikeState.get(videoId)?.name ?: ""

    fun ratePlaylist(playlistId: String, saved: Boolean, callback: DoneCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.ratePlaylist(playlistId, saved)
                Innertube.checkSession(generation)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    fun setSubscribed(channelId: String, subscribed: Boolean, callback: DoneCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.setSubscribed(channelId, subscribed)
                Innertube.checkSession(generation)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    fun sendFeedback(token: String, callback: DoneCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.sendFeedback(token)
                Innertube.checkSession(generation)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    fun createPlaylist(title: String, privacy: String, videoIds: List<String>, callback: JsonCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                val p = PlaylistPrivacy.entries.firstOrNull { it.name.equals(privacy, true) }
                    ?: PlaylistPrivacy.PRIVATE
                val ids = videoIds.filter { it.isNotBlank() }.distinct()
                val id = Innertube.createPlaylist(title, p, videoIds = ids.take(EDIT_CHUNK))
                // The playlist exists from here on, so a refused chunk is
                // counted rather than reported as nothing having been made.
                var failed = 0
                ids.drop(EDIT_CHUNK).chunked(EDIT_CHUNK).forEach { chunk ->
                    Innertube.checkSession(generation)
                    try {
                        Innertube.addToPlaylist(id, chunk)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        failed += chunk.size
                    }
                }
                Innertube.checkSession(generation)
                callback.onResult("""{"playlistId":${json.encodeToString(id)},"failed":$failed}""", null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    /**
     * Removes a track from the account's listening history via its feedback
     * token. Port of upstream `YtMusicRepository.removeFromHistory`.
     */
    fun removeFromHistory(token: String, callback: DoneCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.sendFeedback(token)
                Innertube.checkSession(generation)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    fun deletePlaylist(playlistId: String, callback: DoneCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.deletePlaylist(playlistId)
                Innertube.checkSession(generation)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    /**
     * Adds songs in order, skipping those the playlist already has, as upstream
     * `addSongsToPlaylists`. The skip is also what makes a retry safe: a list
     * refused part-way picks up where it stopped instead of doubling its start.
     * Answers `{"added":n,"alreadyThere":n}`.
     */
    fun addToPlaylist(playlistId: String, videoIds: List<String>, callback: JsonCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                val wanted = videoIds.filter { it.isNotBlank() }.distinct()
                val known = playlistVideoIds(playlistId)
                Innertube.checkSession(generation)
                val missing = wanted.filterNot { it in known }
                missing.chunked(EDIT_CHUNK).forEach { chunk ->
                    Innertube.checkSession(generation)
                    Innertube.addToPlaylist(playlistId, chunk)
                }
                Innertube.checkSession(generation)
                callback.onResult(
                    """{"added":${missing.size},"alreadyThere":${wanted.size - missing.size}}""", null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    /**
     * What the playlist already holds, every page of it. A page that can't be
     * read ends the walk with what was found: not knowing must not block an add.
     */
    private suspend fun playlistVideoIds(playlistId: String): Set<String> {
        val out = HashSet<String>()
        try {
            var response = Innertube.browse("VL" + playlistId.removePrefix("VL"))
            for (page in 0 until MAX_PAGES) {
                val shelf = InnertubeParser.parsePlaylistShelf(response) ?: break
                shelf.songs.forEach { out += it.videoId }
                response = Innertube.browseContinuation(shelf.continuation ?: break)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            // Fall through with the pages already read.
        }
        return out
    }

    fun removeFromPlaylist(playlistId: String, setVideoId: String, videoId: String, callback: DoneCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.removeFromPlaylist(playlistId, listOf(setVideoId to videoId))
                Innertube.checkSession(generation)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    fun renamePlaylist(playlistId: String, title: String, callback: DoneCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.renamePlaylist(playlistId, title)
                Innertube.checkSession(generation)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    fun setPlaylistPrivacy(playlistId: String, privacy: String, callback: DoneCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.setPlaylistPrivacy(playlistId, privacy)
                Innertube.checkSession(generation)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    fun movePlaylistItem(
        playlistId: String,
        setVideoId: String,
        successorSetVideoId: String?,
        callback: DoneCallback,
    ) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                Innertube.movePlaylistItem(playlistId, setVideoId, successorSetVideoId)
                Innertube.checkSession(generation)
                callback.onResult(true, null)
            } catch (e: Throwable) {
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    fun userPlaylists(callback: JsonCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                val list = InnertubeParser.parseUserPlaylists(
                    Innertube.browse("FEmusic_liked_playlists"),
                )
                Innertube.checkSession(generation)
                callback.onResult(
                    json.encodeToString(ListSerializer(UserPlaylist.serializer()), list),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    fun songMenu(videoId: String, callback: JsonCallback) {
        val generation = Innertube.sessionGeneration
        scope.launch {
            try {
                Innertube.checkSession(generation)
                val menu = InnertubeParser.parseSongMenu(Innertube.next(videoId), videoId)
                    ?: SongMenu()
                menu.likeStatus?.let {
                    runCatching { LikeState.set(videoId, LikeStatus.valueOf(it)) }
                }
                Innertube.checkSession(generation)
                callback.onResult(json.encodeToString(SongMenu.serializer(), menu), null)
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }
}
