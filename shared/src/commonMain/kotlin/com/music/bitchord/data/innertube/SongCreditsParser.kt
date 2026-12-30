package com.music.bitchord.data.innertube

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject

/** Who made a song, as YouTube Music's own "Song credits" dialog lists them. */
@Serializable
data class SongCredits(
    val performers: List<String> = emptyList(),
    val writers: List<String> = emptyList(),
    val producers: List<String> = emptyList(),
    /** Who supplied the credits, usually the label. */
    val source: String? = null,
    val year: String? = null,
)

/**
 * Reads the `MPTC<videoId>` dialog. The roles are told apart by their English
 * titles, so the page has to be asked for in English.
 */
internal object SongCreditsParser {
    const val BROWSE_PREFIX = "MPTC"

    fun parse(response: JsonObject): SongCredits {
        val dialog = response.a("onResponseReceivedActions").orEmpty().firstNotNullOfOrNull {
            it.o("openPopupAction").o("popup").o("dismissableDialogRenderer")
        } ?: return SongCredits()

        var credits = SongCredits()
        for (section in dialog.a("sections").orEmpty()) {
            val row = section.o("dismissableDialogContentSectionRenderer") ?: continue
            val names = names(row.o("subtitle").a("runs"))
            if (names.isEmpty()) continue
            credits = when (row.o("title").runs().trim().lowercase()) {
                "performed by" -> credits.copy(performers = names)
                "written by" -> credits.copy(writers = names)
                "produced by" -> credits.copy(producers = names)
                "music metadata provided by" -> credits.copy(source = names.joinToString(", "))
                else -> credits
            }
        }
        val kind = dialog.o("metadata").o("musicMultiRowListItemRenderer").o("secondTitle").runs()
        return credits.copy(year = kind.split("•").map { it.trim() }.lastOrNull(::isYear))
    }

    /** One name to a line, split into a run each or written in one. */
    private fun names(runs: JsonArray?): List<String> =
        runs.orEmpty().joinToString("") { run: JsonElement -> run.s("text").orEmpty() }
            .split("\n").map { it.trim() }.filter { it.isNotEmpty() }.distinct()

    private fun isYear(text: String) = text.length == 4 && text.all { it in '0'..'9' }
}
