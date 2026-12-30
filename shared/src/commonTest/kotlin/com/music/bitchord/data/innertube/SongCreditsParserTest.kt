package com.music.bitchord.data.innertube

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class SongCreditsParserTest {

    private fun section(title: String, vararg runs: String): String {
        val subtitle = runs.joinToString(",") { """{"text":"$it"}""" }
        return """{"dismissableDialogContentSectionRenderer":{"title":{"runs":[{"text":"$title"}]},"subtitle":{"runs":[$subtitle]}}}"""
    }

    private fun dialog(sections: List<String>, kind: String): JsonObject = Json.parseToJsonElement(
        """
        {"onResponseReceivedActions":[{"openPopupAction":{"popup":{"dismissableDialogRenderer":{
          "title":"Song credits","sections":[${sections.joinToString(",")}],
          "metadata":{"musicMultiRowListItemRenderer":{"secondTitle":{"runs":[$kind]}}}
        }}}}]}
        """,
    ) as JsonObject

    private val song2011 = """{"text":"Song"},{"text":" • "},{"text":"2011"}"""

    @Test
    fun readsEachRole() {
        val credits = SongCreditsParser.parse(
            dialog(
                listOf(
                    section("Performed by", "Kelly Rowland", "\\n", "Lil Wayne"),
                    section("Written by", "Rico Love", "\\n", "Dwayne Carter"),
                    section("Produced by", "Jim Jonsin\\nRico Love"),
                    section("Music metadata provided by", "Motown"),
                ),
                song2011,
            ),
        )
        assertEquals(listOf("Kelly Rowland", "Lil Wayne"), credits.performers)
        assertEquals(listOf("Rico Love", "Dwayne Carter"), credits.writers)
        assertEquals(listOf("Jim Jonsin", "Rico Love"), credits.producers)
        assertEquals("Motown", credits.source)
        assertEquals("2011", credits.year)
    }

    @Test
    fun aSongWithoutCreditsStillHasItsYear() {
        val credits = SongCreditsParser.parse(dialog(emptyList(), song2011))
        assertEquals(SongCredits(year = "2011"), credits)
    }

    @Test
    fun anUnknownRoleOrAnotherAnswerIsLeftOut() {
        val credits = SongCreditsParser.parse(dialog(listOf(section("Dreamt by", "Somebody")), """{"text":"Song"}"""))
        assertEquals(SongCredits(), credits)
        assertNull(SongCreditsParser.parse(JsonObject(emptyMap())).source)
    }
}
