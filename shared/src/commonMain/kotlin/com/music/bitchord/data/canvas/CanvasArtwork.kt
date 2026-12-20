package com.music.bitchord.data.canvas

/**
 * A looping video that stands in for a track's cover art — Spotify Canvas or
 * Apple Music motion artwork. [fallbackUrl] is a second rendition of the same
 * clip, tried once if the preferred one will not decode. [squareUrl] is an
 * independent square-format motion cover for the square sleeve/header.
 * [backdropUrl] is the dedicated fullscreen lyrics backdrop; it always prefers
 * Spotify's clip when Spotify matched, so the backdrop and the square cover can
 * come from different providers simultaneously (cross-provider pairing).
 */
data class CanvasArtworkDto(
    val url: String,
    val title: String? = null,
    val artist: String? = null,
    val album: String? = null,
    val source: String,
    val fallbackUrl: String? = null,
    val squareUrl: String? = null,
    val backdropUrl: String? = null,
    /** Provider-reported track length; the Swift-side matcher uses it as
     *  supporting evidence when the playing source also reported one. */
    val durationMs: Long? = null,
    /** Provider track id / ISRC when the catalogue exposes one; an explicit
     *  id match is the strongest validation signal. */
    val trackId: String? = null,
) {
    fun matches(wantTitle: String, wantArtist: String, wantAlbum: String?): Boolean {
        // Compared with titlesMatchForCanvas so feat. credits and version
        // suffixes do not drop the candidate here; the Swift-side confidence
        // matcher makes the final accept/reject call with the full metadata.
        val titleOk = title == null || wantTitle.isBlank() ||
            titlesMatchForCanvas(title, wantTitle)
        val titleArtists = splitArtists(wantArtist)
        val ourArtists = splitArtists(artist.orEmpty())
        val artistOk = artist == null || wantArtist.isBlank() || when (source) {
            // The community index credits the primary artist, not necessarily
            // every featured performer listed by the playing source.
            "community" -> titleArtists.isNotEmpty() && ourArtists.isNotEmpty() &&
                titleArtists.any { want -> ourArtists.any { it == want } }
            else -> titleArtists.isNotEmpty() && ourArtists.isNotEmpty() &&
                titleArtists.all { want -> ourArtists.any { it == want } }
        }
        val albumOk = album.isNullOrBlank() || wantAlbum.isNullOrBlank() ||
            album.normalizeForMatch() == wantAlbum.normalizeForMatch()
        return titleOk && artistOk && albumOk
    }
}

/** Community song names sometimes append featured performers to the title. */
internal fun String.communityTitleKey(): String = normalizeForMatch()
    .replace(Regex("\\s+(?:feat|featuring|ft)\\s+.+$"), "")
    .trim()

/**
 * Title key for candidate comparison: normalised with trailing feat. credits
 * dropped ("song (feat. x)" keys as "song"). Version/edition words are kept
 * in the key; [titlesMatchForCanvas] decides whether an extended title still
 * refers to the same recording, and the Swift-side matcher judges version
 * evidence separately.
 */
internal fun String.titleMatchKey(): String {
    // Strip parenthesised/bracketed asides first so "Song (Live)" and
    // "Song (feat. Guest)" key as "song", mirroring the Swift-side matcher.
    val work = replace(Regex("\\([^)]*\\)|\\[[^]]*]|\\{[^}]*}"), " ")
    var key = work.normalizeForMatch()
    key = key.replace(Regex("\\s+(?:feat|ft|featuring)\\s+.+$"), "")
    return key.trim()
}

/** Version/edition words that may extend a title without changing the recording. */
private val CANVAS_VERSION_WORDS = setOf(
    "live", "remix", "remixes", "rmx", "acoustic", "unplugged", "instrumental", "instr",
    "sped", "spedup", "slowed", "karaoke", "remaster", "remastered", "edit", "radioedit",
    "version", "mono", "stereo", "deluxe", "extended",
)

/**
 * Whether two titles refer to the same recording: equal keys, or one key
 * extending the other with a version/edition word ("song" matches "song live
 * at wembley" and "song remastered", but "i live" does not match
 * "i live more").
 */
internal fun titlesMatchForCanvas(a: String, b: String): Boolean {
    val ka = a.titleMatchKey()
    val kb = b.titleMatchKey()
    if (ka.isEmpty() || kb.isEmpty()) return ka == kb
    if (ka == kb) return true
    val (shorter, longer) = if (ka.length <= kb.length) ka to kb else kb to ka
    if (!longer.startsWith("$shorter ")) return false
    val next = longer.removePrefix("$shorter ").substringBefore(' ')
    return next in CANVAS_VERSION_WORDS
}

internal const val CANVAS_UA =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) " +
        "Chrome/122.0.0.0 Safari/537.36"

/** Fold case, punctuation and common diacritics so catalogue names can match. */
internal fun String.normalizeForMatch(): String =
    lowercase()
        .replace(Regex("[àáâãäåāăą]"), "a")
        .replace(Regex("[èéêëēĕėęě]"), "e")
        .replace(Regex("[ìíîïĩīĭįı]"), "i")
        .replace(Regex("[òóôõöōŏő]"), "o")
        .replace(Regex("[ùúûüũūŭůűų]"), "u")
        .replace(Regex("[ýÿŷ]"), "y")
        .replace(Regex("[çćĉċč]"), "c")
        .replace(Regex("[ñńņň]"), "n")
        .replace("æ", "ae")
        .replace("œ", "oe")
        .replace("ß", "ss")
        .replace(Regex("[^a-z0-9\\s]"), " ")
        .replace(Regex("\\s+"), " ")
        .trim()

internal fun splitArtists(raw: String): List<String> =
    raw.split(ARTIST_SEPARATORS)
        .map { it.normalizeForMatch() }
        .filter { it.isNotBlank() }

private val ARTIST_SEPARATORS = Regex(
    "(?:\\s*,\\s*|\\s*&\\s*|\\s+×\\s+|\\s+x\\s+|\\bfeat\\.?\\b|\\bft\\.?\\b|\\bfeaturing\\b|\\bwith\\b)",
    RegexOption.IGNORE_CASE,
)

/** YouTube Music packaging that catalogue searches never see. */
internal fun String.cleanedForCanvas(): String = replace(CANVAS_NOISE, " ")
    .substringBefore(" | ")
    .replace(Regex("\\s+"), " ")
    .trim()
    .ifBlank { this }

private val CANVAS_NOISE = Regex(
    """\((?:from|official|lyrical|video|audio)[^)]*\)|\[[^]]*]|""" +
        """\b(?:official (?:video|audio|music video)|lyrical|full song|4k video)\b""",
    RegexOption.IGNORE_CASE,
)

internal expect fun canvasNowMs(): Long
