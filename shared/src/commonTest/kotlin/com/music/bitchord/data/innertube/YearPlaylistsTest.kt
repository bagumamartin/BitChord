package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.ShelfItem
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class YearPlaylistsTest {
    private fun items(vararg titles: String) = titles.map { ShelfItem(it, "YouTube Music", null, browseId = "VLRDCLAK_$it") }

    @Test fun readsTheYearAndTheGenreFromTheTitles() {
        assertEquals("2027", YearPlaylists.yearOf(listOf("Hits of 2027", "Pop Hits 2027", "Best of 2025")))
        assertNull(YearPlaylists.yearOf(listOf("Pop Hotlist")))
        assertEquals("", YearPlaylists.genreOf("Hits of 2027", "2027"))
        assertEquals("R&B", YearPlaylists.genreOf("R&B Hits 2027", "2027"))
        assertNull(YearPlaylists.genreOf("Pop Hits 2026", "2027"))
        assertNull(YearPlaylists.genreOf("2027 Grammy Nominees", "2027"))
    }

    @Test fun theShelfIsTheYearThenTheAccountsGenres() {
        val found = YearPlaylists.arrange(
            year = "2027",
            genres = listOf("African", "Dance & electronic", "Hip-hop", "Indie & alternative", "Jazz", "Pop", "R&B & soul"),
            known = items("Hits of 2027", "Pop Hits 2027", "Grime Hits 2027", "Indie Hits 2027"),
            listed = items("Hip Hop Hits 2027", "Dangdut Hits 2027", "Turkish Pop Hits 2027", "Dance Hits 2027",
                "Dance & Electronic Hits 2027", "Alternative Hits 2027", "Hits of 2027", "Indie Hits 2027",
                "R&B Hits 2027", "Pop Hits 2026"),
        )
        assertEquals(
            listOf("Hits of 2027", "Pop Hits 2027", "Indie Hits 2027", "Hip Hop Hits 2027", "Dance & Electronic Hits 2027",
                "Alternative Hits 2027", "R&B Hits 2027"),
            found.row.map { it.title },
        )
        assertEquals(found.row.map { it.title } + listOf("Dangdut Hits 2027", "Turkish Pop Hits 2027", "Dance Hits 2027"), found.all.map { it.title })
    }
}
