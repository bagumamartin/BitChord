package com.music.bitchord.data.lyrics

import com.music.bitchord.data.settings.AppSettings
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Lyrics to write into a track about to be saved.
 *
 * [Embeddable.plain] is the portable text/LRC form and [Embeddable.enhanced]
 * retains word timings for BitChord's own tag and sidecar. The download host
 * writes both forms; a failed lookup never invalidates the audio download.
 */
internal object LyricsTag {

    class Embeddable(val plain: String, val enhanced: String?)

    suspend fun forTrack(
        videoId: String,
        title: String,
        artist: String,
        durationMs: Long,
        album: String?,
    ): Embeddable? {
        val sources = if (AppSettings.syncedLyrics.value) {
            AppSettings.lyricsSourcesSet()
        } else {
            emptySet()
        }
        if (sources.isEmpty()) return null
        // An unknown duration is not a reason to refuse. Upstream logs it and
        // carries on — "that must not make bulk downloads the one path that
        // never saves lyrics" — and a length-dependent provider matching worse
        // is a better trade than a downloaded track with no lyrics at all.

        val found = try {
            withTimeoutOrNull(LOOKUP_MS) {
                LyricsRepository.lyrics(
                    videoId = videoId,
                    title = title,
                    artist = artist,
                    durationMs = durationMs,
                    album = album,
                    sources = sources,
                    order = AppSettings.lyricsSourceOrderList(),
                    prioritizeSyllableSync = AppSettings.prioritizeSyllableSync.value,
                )
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } ?: return null

        if (found.lines.none { it.text.isNotBlank() }) return null

        val lrc = found.lines.toPortableLrc()
        if (lrc.length > MAX_LRC_CHARS) return null
        if (lrc.isBlank()) return null
        val enhanced = found.lines.toEnhancedLrc().takeIf {
            it.isNotBlank() && it.length <= MAX_LRC_CHARS * 2
        }
        return Embeddable(plain = lrc, enhanced = enhanced)
    }

    /** Keep unsynced text free of invented zero timestamps; synced text stays LRC. */
    internal fun List<LyricLineDto>.toPortableLrc(): String {
        if (isEmpty()) return ""
        if (none { it.timeMs > 0L }) {
            return joinToString("\n") { line ->
                line.background?.let { (line.text + " " + it.text).trim() } ?: line.text
            }
        }
        return toLrc()
    }

    private const val MAX_LRC_CHARS = 64_000
    private const val LOOKUP_MS = 30_000L
}
