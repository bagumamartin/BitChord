package com.music.bitchord.data.lyrics

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * Lyrics-for-download API (upstream `LyricsTag`).
 *
 * The callback always delivers a result, including an empty result after a
 * failed or cancelled lookup, so a host waiting to finish a download cannot be
 * left suspended. [embedSidecar] retains the enhanced form when one exists.
 */
object LyricsTagBridge {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    fun interface EmbedCallback {
        fun onResult(plain: String?, enhanced: String?)
    }

    fun forTrack(
        videoId: String,
        title: String,
        artist: String,
        durationMs: Long,
        album: String?,
        callback: EmbedCallback,
    ) {
        scope.launch {
            val found = lookup(videoId, title, artist, durationMs, album)
            callback.onResult(found?.plain, found?.enhanced)
        }
    }

    /**
     * Fetch lyrics and write a `.lrc` sidecar next to [audioPath]
     * (`song.m4a` → `song.lrc`). Enhanced word timings win over the portable
     * form; an existing enhanced sidecar is never downgraded by a plain result.
     */
    fun embedSidecar(
        audioPath: String,
        videoId: String,
        title: String,
        artist: String,
        durationMs: Long,
        album: String?,
        callback: EmbedCallback,
    ) {
        scope.launch {
            val found = lookup(videoId, title, artist, durationMs, album)
            if (found != null) writeSidecar(audioPath, found)
            callback.onResult(found?.plain, found?.enhanced)
        }
    }

    private suspend fun lookup(
        videoId: String,
        title: String,
        artist: String,
        durationMs: Long,
        album: String?,
    ): LyricsTag.Embeddable? = try {
        LyricsTag.forTrack(videoId, title, artist, durationMs, album)
    } catch (_: CancellationException) {
        null
    } catch (_: Exception) {
        null
    }

    private fun writeSidecar(audioPath: String, found: LyricsTag.Embeddable) {
        val path = sidecarPath(audioPath)
        val enhanced = found.enhanced?.takeIf { it.isNotBlank() }
        if (enhanced != null) {
            runCatching { writeUtf8File(path, enhanced) }
            return
        }
        val plain = found.plain.takeIf { it.isNotBlank() } ?: return
        val existing = runCatching {
            readFileHead(path, MAX_SIDECAR_BYTES)?.decodeToString()
        }.getOrNull()
        if (existing?.let { WORD_STAMP.containsMatchIn(it) } == true) return
        runCatching { writeUtf8File(path, plain) }
    }

    private val WORD_STAMP = Regex("<\\d{1,3}:\\d{2}[.:]\\d{1,3}>")
    private const val MAX_SIDECAR_BYTES = 8 * 1024 * 1024

    internal fun sidecarPath(audioPath: String): String {
        val slash = audioPath.lastIndexOf('/')
        val name = if (slash >= 0) audioPath.substring(slash + 1) else audioPath
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val dir = if (slash >= 0) audioPath.substring(0, slash + 1) else ""
        return dir + stem + ".lrc"
    }
}
