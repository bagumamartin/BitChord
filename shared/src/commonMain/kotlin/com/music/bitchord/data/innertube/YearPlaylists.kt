package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.ShelfItem
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.serialization.json.JsonObject

/**
 * The year's playlists from YouTube Music — "Hits of 2026", "Pop Hits 2026" and
 * their like — as this account has them.
 *
 * YouTube publishes a set per part of the world. The Recap page on youtube.com
 * hands out the one for wherever the connection is, which the account may not
 * even be able to open, and the Music app's own page answers only the app. A
 * signed-in search does go by the account, and lists every one it can play. Of
 * those the shelf shows the year itself and the genres YouTube Music gives this
 * account; [Found.all] has them all.
 */
internal object YearPlaylists {

    class Found(val row: List<ShelfItem>, val all: List<ShelfItem>)

    /** Search's "Featured playlists" filter: YouTube Music's own. */
    private const val FEATURED = "EgeKAQQoADgBagwQDhAKEAMQBRAJEAQ%3D"
    private const val MAX_PAGES = 12
    private const val AT_ONCE = 4

    private val YEAR = Regex("""\b20\d{2}\b""")

    /** The year the Recap page's own playlists are for. */
    fun yearOf(titles: List<String>): String? =
        titles.mapNotNull { YEAR.find(it)?.value }.maxOrNull()

    /** "Hip Hop" of "Hip Hop Hits 2026", "" of "Hits of 2026", else null. */
    fun genreOf(title: String, year: String): String? =
        Regex("""^(.*?)\s*\bHits (?:of )?$year$""", RegexOption.IGNORE_CASE)
            .find(title.trim())?.groupValues?.get(1)?.trim()

    private fun key(name: String) = name.lowercase().replace('-', ' ').trim()

    /** "R&B & soul" is a playlist under that name, under "R&B" or "soul". */
    private fun names(genre: String): List<String> =
        (listOf(genre) + genre.split(" & ")).map(::key).distinct()

    /**
     * [listed] with the shelf's picked out. [known] is the Recap page's own
     * list: its order is followed where it has the genre, and it stands in for
     * a genre search has nothing for.
     */
    fun arrange(year: String, genres: List<String>, known: List<ShelfItem>, listed: List<ShelfItem>): Found {
        val all = listed.filter { genreOf(it.title, year) != null }.distinctBy { it.browseId }
        val byName = (known + all).filter { genreOf(it.title, year) != null }
            .associateBy { key(genreOf(it.title, year).orEmpty()) }
        val row = LinkedHashSet<ShelfItem>()
        byName[""]?.let(row::add)
        val ofGenres = genres.flatMap { genre ->
            val full = byName[key(genre)]
            if (full != null) listOf(full) else names(genre).mapNotNull(byName::get)
        }
        val order = known.mapNotNull { genreOf(it.title, year)?.let(::key) }
        row += ofGenres.distinctBy { it.browseId }.sortedBy { item ->
            val place = order.indexOf(key(genreOf(item.title, year).orEmpty()))
            if (place >= 0) place else order.size + all.indexOfFirst { it.browseId == item.browseId }
        }
        return Found(row.toList(), (row + all).distinctBy { it.browseId })
    }

    /** The playlists, or null when YouTube gave too few to make a shelf of. */
    suspend fun load(): Found? {
        val known = InnertubeParser.parseRecap(Innertube.recapLanding()).popular
        val year = yearOf(known.map { it.title }) ?: return null
        val listed = mutableListOf<ShelfItem>()
        var page: JsonObject = Innertube.search("Hits $year", FEATURED)
        for (index in 1..MAX_PAGES) {
            listed += official(page)
            val token = InnertubeParser.continuationToken(page) ?: break
            if (index == MAX_PAGES) break
            page = Innertube.searchContinuation(token)
        }
        val genres = InnertubeParser.parseMoodAndGenres(Innertube.browse("FEmusic_moods_and_genres", hl = "en"))
            .lastOrNull()?.items.orEmpty().map { it.title }
        val have = listed.mapNotNull { genreOf(it.title, year)?.let(::key) }.toSet()
        // A long list leaves some out, so a genre it does not have is asked for.
        listed += genres.filter { genre -> names(genre).none { it in have } }
            .chunked(AT_ONCE).flatMap { some ->
                coroutineScope { some.map { async { ask(it, year) } }.awaitAll() }
            }.filterNotNull()
        return arrange(year, genres, known, listed).takeIf { it.row.size >= 3 }
    }

    /** The year's playlist of [genre]'s name, when there is one. */
    private suspend fun ask(genre: String, year: String): ShelfItem? {
        val found = try {
            official(Innertube.search("$genre Hits $year", FEATURED))
        } catch (e: CancellationException) { throw e } catch (e: Exception) { return null }
        return found.firstOrNull { genreOf(it.title, year)?.let(::key) in names(genre) }
    }

    private fun official(page: JsonObject): List<ShelfItem> =
        InnertubeParser.collectionItems(page).filter { it.browseId?.startsWith("VLRDCLAK") == true }
}
