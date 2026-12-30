package com.music.bitchord.data.lyrics

/** Shorter instrumental breaks aren't worth interrupting the line for. */
internal const val MIN_GAP_MS = 4_000L

/**
 * Marks the instrumental stretches with blank lines, the way an LRC file
 * marks them with a bare timestamp.
 */
internal fun List<LyricLineDto>.withInstrumentalGaps(): List<LyricLineDto> {
    if (isEmpty()) return this
    val out = ArrayList<LyricLineDto>(size + 4)
    if (first().timeMs >= MIN_GAP_MS) out += LyricLineDto(0L, "")
    forEachIndexed { index, line ->
        out += line
        val next = getOrNull(index + 1) ?: return@forEachIndexed
        if (!line.hasKnownEnd) return@forEachIndexed
        val silence = next.timeMs - line.endMs
        if (silence >= MIN_GAP_MS && line.endMs > line.timeMs) out += LyricLineDto(line.endMs, "")
    }
    return out
}

/** Notes a source writes in place of words, the emoji ones as their two halves. */
private val NOTES = setOf('\u2669', '\u266A', '\u266B', '\u266C', '\uD83C', '\uDFB5', '\uDFB6')

/** What may follow an emoji to say how it is drawn. */
private val VARIATIONS = setOf('\uFE0E', '\uFE0F')

/**
 * True for a line that is only music notes, like YouTube Music's "♪": the
 * source's way of saying that nobody sings here.
 */
internal fun isInstrumentalMark(text: String): Boolean =
    text.any { it in NOTES } && text.all { it in NOTES || it in VARIATIONS || it.isWhitespace() }

/** [text], or the empty text of a break when it is only notes. */
internal fun lyricText(text: String): String = if (isInstrumentalMark(text)) "" else text

/** Drops a break right after another one, which only repeats it. */
internal fun List<LyricLineDto>.withoutDoubledGaps(): List<LyricLineDto> =
    filterIndexed { index, line -> !line.isGap || getOrNull(index - 1)?.isGap != true }
