package com.music.bitchord.data.lyrics

import com.music.bitchord.data.settings.AppSettings
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlin.math.floor
import kotlin.math.roundToLong

/**
 * Word-synced, line-synced, and static lyrics from the SpicyLyrics developer API
 * (`GET https://api.spicylyrics.org/v1/lyrics/{id}`).
 *
 * Opt-in and disabled by default: callers supply their own server secret key
 * (`sl_sk_...`) from developers.spicylyrics.org, stored in the Keychain secret
 * tier. With no key configured this provider makes no network requests at all.
 */
object SpicyLyrics {

    private const val API_BASE = "https://api.spicylyrics.org/v1/lyrics"

    /** Read live from [AppSettings] so key edits take effect immediately. */
    private val apiKey: String
        get() = AppSettings.spicyLyricsApiKey.value

    val hasApiKey: Boolean get() = apiKey.isNotBlank()

    /**
     * Fetches lyrics by ISRC when known, falling back to an Apple Music catalog
     * track ID when no ISRC is available or the ISRC lookup misses.
     */
    suspend fun lyrics(
        title: String,
        artist: String,
        durationMs: Long,
        isrc: String? = null,
    ): List<LyricLineDto>? = lyricsWithKey(
        title = title,
        artist = artist,
        durationMs = durationMs,
        isrc = isrc,
        key = apiKey,
    )

    internal suspend fun lyricsWithKey(
        title: String,
        artist: String,
        durationMs: Long,
        isrc: String? = null,
        key: String,
    ): List<LyricLineDto>? {
        val cleanKey = normalizeSpicyLyricsApiKey(key).takeIf { it.isNotBlank() } ?: return null
        val cleanIsrc = isrc?.trim()?.takeIf { it.isValidTrackIdentifier() }
        if (cleanIsrc != null) {
            fetchById(cleanIsrc, cleanKey)?.let { return it }
        }
        val appleId = PaxSenix.searchAppleTrackId(title, artist, durationMs)
            ?.trim()
            ?.takeIf { it.isValidTrackIdentifier() }
            ?: return null
        return fetchById(appleId, cleanKey)
    }

    private suspend fun fetchById(trackId: String, key: String): List<LyricLineDto>? {
        val body = lyricsGetBearer("$API_BASE/$trackId", key) ?: return null
        return parse(body)
    }

    /**
     * Parses SpicyLyrics API v1 `Syllable`, `Line`, and `Static` payloads.
     *
     * Handles both `Body`-wrapped envelopes and top-level objects, PascalCase
     * and camelCase keys, and timestamps encoded either as floating-point
     * seconds or integer milliseconds.
     */
    internal fun parse(raw: String): List<LyricLineDto>? {
        val root = runCatching { lyricsJson.parseToJsonElement(raw) }.getOrNull() as? JsonObject
            ?: return null
        val payload = root.obj("Body", "body", "Data", "data") ?: root
        if (payload.bool("error", "Error") == true) return null

        val type = payload.str("Type", "type")?.trim()?.lowercase()
        val content = payload.arr("Content", "content")
        val linesArr = payload.arr("Lines", "lines")
        val inSeconds = detectSecondsUnit(payload)

        return when (type) {
            "syllable" -> content?.let { parseSyllable(it, inSeconds) }
            "line" -> content?.let { parseLine(it, inSeconds) }
            "static" -> (linesArr ?: content)?.let { parseStatic(it) }
            else -> when {
                content != null && content.any { (it as? JsonObject)?.obj("Lead", "lead") != null } ->
                    parseSyllable(content, inSeconds)
                content != null && content.any { (it as? JsonObject)?.num("StartTime", "startTime") != null } ->
                    parseLine(content, inSeconds)
                linesArr != null -> parseStatic(linesArr)
                content != null -> parseStatic(content)
                else -> null
            }
        }?.takeIf { found -> found.any { it.text.isNotBlank() } }
    }

    private fun parseSyllable(content: JsonArray, inSeconds: Boolean): List<LyricLineDto> {
        val out = mutableListOf<LyricLineDto>()
        for (element in content) {
            val item = element as? JsonObject ?: continue
            val kind = item.str("Type", "type")?.trim()?.lowercase()
            if (kind == "gap" || kind == "instrumental") continue
            val alignment = if (item.bool("OppositeAligned", "oppositeAligned") == true) {
                LyricAlignment.End
            } else {
                LyricAlignment.Start
            }
            val leadObj = item.obj("Lead", "lead") ?: continue
            val leadWords = parseSyllableGroup(leadObj, inSeconds)
            val leadStart = leadObj.num("StartTime", "startTime")?.toMs(inSeconds)
            val leadEnd = leadObj.num("EndTime", "endTime")?.toMs(inSeconds)
            val leadText = leadWords.joinToString(" ") { it.text }
                .ifBlank { leadObj.str("Text", "text")?.trim().orEmpty() }
            if (leadText.isBlank()) continue

            val background = parseBackground(item.field("Background", "background"), inSeconds)
            val timeMs = when {
                leadWords.isNotEmpty() -> minOf(leadStart ?: leadWords.first().startMs, leadWords.first().startMs)
                leadStart != null -> leadStart
                else -> continue
            }
            val sungUntilMs = if (leadWords.isEmpty()) {
                leadEnd?.takeIf { it > timeMs }
            } else {
                maxOf(leadEnd ?: leadWords.last().endMs, leadWords.last().endMs)
            }

            out += LyricLineDto(
                timeMs = timeMs,
                text = leadText,
                words = leadWords,
                sungUntilMs = sungUntilMs,
                background = background,
                alignment = alignment,
            )
        }
        return out.sortedBy { it.timeMs }.withInstrumentalGaps()
    }

    private fun parseBackground(element: JsonElement?, inSeconds: Boolean): LyricLineDto? {
        if (element == null) return null
        val groups: List<JsonObject> = when (element) {
            is JsonObject -> listOf(element)
            is JsonArray -> element.mapNotNull { it as? JsonObject }
            else -> emptyList()
        }
        if (groups.isEmpty()) return null

        val allWords = mutableListOf<LyricWordDto>()
        val fallbackTexts = mutableListOf<String>()
        var earliestStart: Long? = null
        var latestEnd: Long? = null

        for (group in groups) {
            val words = parseSyllableGroup(group, inSeconds)
            val start = group.num("StartTime", "startTime")?.toMs(inSeconds)
            val end = group.num("EndTime", "endTime")?.toMs(inSeconds)
            if (start != null) earliestStart = minOf(earliestStart ?: start, start)
            if (end != null) latestEnd = maxOf(latestEnd ?: end, end)
            if (words.isNotEmpty()) {
                allWords += words
            } else {
                group.str("Text", "text")?.trim()?.takeIf { it.isNotEmpty() }?.let(fallbackTexts::add)
            }
        }

        return if (allWords.isNotEmpty()) {
            val startMs = minOf(earliestStart ?: allWords.first().startMs, allWords.first().startMs)
            val endMs = maxOf(latestEnd ?: allWords.last().endMs, allWords.last().endMs)
            LyricLineDto(
                timeMs = startMs,
                text = allWords.joinToString(" ") { it.text },
                words = allWords,
                sungUntilMs = endMs,
            )
        } else {
            val text = fallbackTexts.joinToString(" ").trim()
            val startMs = earliestStart ?: return null
            if (text.isEmpty()) return null
            LyricLineDto(
                timeMs = startMs,
                text = text,
                sungUntilMs = latestEnd?.takeIf { it > startMs },
            )
        }
    }

    /**
     * Merges consecutive `IsPartOfWord = true` syllables into single space-delimited
     * [LyricWordDto] entries matching BitChord's word-sync contract.
     */
    private fun parseSyllableGroup(group: JsonObject, inSeconds: Boolean): List<LyricWordDto> {
        val raw = group.arr("Syllables", "syllables") ?: return emptyList()
        val words = mutableListOf<LyricWordDto>()
        val currentText = StringBuilder()
        var wordStart: Long? = null
        var wordEnd: Long = 0L

        fun flush() {
            val text = currentText.toString().trim()
            val start = wordStart
            if (text.isNotEmpty() && start != null) {
                words += LyricWordDto(start, wordEnd.coerceAtLeast(start), text)
            }
            currentText.clear()
            wordStart = null
            wordEnd = 0L
        }

        for (element in raw) {
            val syl = element as? JsonObject ?: continue
            val text = syl.str("Text", "text")?.takeIf { it.isNotBlank() } ?: continue
            val start = syl.num("StartTime", "startTime")?.toMs(inSeconds) ?: continue
            val end = syl.num("EndTime", "endTime")?.toMs(inSeconds) ?: start
            val isPartOfWord = syl.bool("IsPartOfWord", "isPartOfWord", "isPartofWord") == true

            if (wordStart == null) {
                wordStart = start
                wordEnd = end.coerceAtLeast(start)
            } else {
                wordEnd = maxOf(wordEnd, end)
            }
            currentText.append(text)
            if (!isPartOfWord) {
                flush()
            }
        }
        flush()
        return words
    }

    private fun parseLine(content: JsonArray, inSeconds: Boolean): List<LyricLineDto> {
        val out = mutableListOf<LyricLineDto>()
        for (element in content) {
            val item = element as? JsonObject ?: continue
            val kind = item.str("Type", "type")?.trim()?.lowercase()
            if (kind == "gap" || kind == "instrumental") continue
            val text = item.str("Text", "text")?.trim()?.takeIf { it.isNotEmpty() } ?: continue
            val start = item.num("StartTime", "startTime")?.toMs(inSeconds) ?: continue
            val end = item.num("EndTime", "endTime")?.toMs(inSeconds)
            val alignment = if (item.bool("OppositeAligned", "oppositeAligned") == true) {
                LyricAlignment.End
            } else {
                LyricAlignment.Start
            }
            out += LyricLineDto(
                timeMs = start,
                text = text,
                sungUntilMs = end?.takeIf { it > start },
                alignment = alignment,
            )
        }
        return out.sortedBy { it.timeMs }.withInstrumentalGaps()
    }

    private fun parseStatic(entries: JsonArray): List<LyricLineDto> =
        entries.mapNotNull { element ->
            val text = when (element) {
                is JsonPrimitive -> element.contentOrNull
                is JsonObject -> element.str("Text", "text")
                else -> null
            }?.trim()?.takeIf { it.isNotEmpty() } ?: return@mapNotNull null
            LyricLineDto(timeMs = 0L, text = text)
        }

    /**
     * SpicyLyrics v1 responses typically report timestamps in floating-point
     * seconds (`7.357`), while some mirrors/wrappers report integer milliseconds
     * (`1200`). Detecting the unit once across the whole document keeps every
     * line and syllable consistent.
     */
    private fun detectSecondsUnit(root: JsonObject): Boolean {
        var hasFraction = false
        var maxVal = 0.0

        fun visit(element: JsonElement) {
            when (element) {
                is JsonObject -> {
                    for ((key, value) in element) {
                        if (key.equals("StartTime", ignoreCase = true) || key.equals("EndTime", ignoreCase = true)) {
                            val n = (value as? JsonPrimitive)?.let { it.doubleOrNull ?: it.contentOrNull?.toDoubleOrNull() }
                            if (n != null && n.isFinite() && n >= 0.0) {
                                if (n != floor(n)) hasFraction = true
                                if (n > maxVal) maxVal = n
                            }
                        } else {
                            visit(value)
                        }
                    }
                }
                is JsonArray -> element.forEach(::visit)
                else -> Unit
            }
        }

        visit(root)
        if (hasFraction) return true
        return maxVal <= 1_800.0
    }

    private fun Double.toMs(inSeconds: Boolean): Long =
        (if (inSeconds) (this * 1000.0).roundToLong() else this.roundToLong()).coerceAtLeast(0L)

    private fun String.isValidTrackIdentifier(): Boolean =
        isNotEmpty() && all { it.isLetterOrDigit() || it == '-' || it == '_' }

    private fun JsonObject.field(vararg names: String): JsonElement? {
        for (name in names) {
            this[name]?.let { return it }
        }
        return entries.firstOrNull { (k, _) -> names.any { k.equals(it, ignoreCase = true) } }?.value
    }

    private fun JsonObject.obj(vararg names: String): JsonObject? = field(*names) as? JsonObject

    private fun JsonObject.arr(vararg names: String): JsonArray? = field(*names) as? JsonArray

    private fun JsonObject.str(vararg names: String): String? =
        (field(*names) as? JsonPrimitive)?.contentOrNull

    private fun JsonObject.bool(vararg names: String): Boolean? =
        (field(*names) as? JsonPrimitive)?.booleanOrNull

    private fun JsonObject.num(vararg names: String): Double? =
        (field(*names) as? JsonPrimitive)?.let { it.doubleOrNull ?: it.contentOrNull?.toDoubleOrNull() }
}

/**
 * Normalizes a pasted SpicyLyrics API key (`sl_sk_...` or `Bearer sl_sk_...`).
 */
internal fun normalizeSpicyLyricsApiKey(value: String): String =
    normalizePaxSenixApiKey(value)
