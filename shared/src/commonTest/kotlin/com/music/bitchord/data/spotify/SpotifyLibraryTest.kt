package com.music.bitchord.data.spotify

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/**
 * The parsing rules the Spotify library reader runs on, without a network.
 *
 * The shapes are the ones the web player's GraphQL endpoint actually returns:
 * a library page wrapping each playlist in a `PlaylistResponseWrapper`, a
 * playlist page with tracks under `itemV2.data`, and the Liked Songs page
 * with tracks under `me.library.tracks`.
 */
class SpotifyLibraryTest {

    private val json = Json { ignoreUnknownKeys = true; isLenient = true }

    // ---- Library page --------------------------------------------------------

    @Test
    fun playlistsReadNameOwnerAndCover() {
        val root = json.parseToJsonElement(
            """
            {"data":{"me":{"libraryV3":{"totalCount":1,"items":[
              {"item":{"__typename":"PlaylistResponseWrapper","_uri":"spotify:playlist:abc",
                "data":{"__typename":"Playlist","name":"Road",
                  "ownerV2":{"data":{"name":"Amit"}},
                  "images":{"items":[{"sources":[{"url":"https://i.scdn.co/x","width":64},
                    {"url":"https://i.scdn.co/xx","width":640}]}]}}}}
            ]}}}}
            """.trimIndent(),
        ).jsonObject
        val (items, total, raw) = parsePlaylistPage(root)
        assertEquals(1, total)
        assertEquals(1, raw)
        assertEquals("abc", items.single().id)
        assertEquals("Road", items.single().name)
        assertEquals("Amit", items.single().owner)
        // The widest source wins, not the first: Spotify lists sizes in no order.
        assertEquals("https://i.scdn.co/xx", items.single().imageUrl)
    }

    @Test
    fun nonPlaylistEntriesAreSkipped() {
        val root = json.parseToJsonElement(
            """
            {"data":{"me":{"libraryV3":{"totalCount":3,"items":[
              {"item":{"__typename":"PlaylistResponseWrapper","_uri":"spotify:playlist:abc",
                "data":{"__typename":"Playlist","name":"Road"}}},
              {"item":{"__typename":"FolderResponseWrapper","_uri":"spotify:folder:xyz",
                "data":{"__typename":"Folder","name":"A folder"}}},
              {"item":{"__typename":"PlaylistResponseWrapper","_uri":"spotify:playlist:def",
                "data":{"__typename":"Playlist","name":""}}}
            ]}}}}
            """.trimIndent(),
        ).jsonObject
        val (items, total, raw) = parsePlaylistPage(root)
        // The folder and the blank-named playlist are filtered; the raw count
        // still reports all three so paging advances correctly.
        assertEquals(1, items.size)
        assertEquals("abc", items.single().id)
        assertEquals(3, total)
        assertEquals(3, raw)
    }

    // ---- Playlist tracks page ------------------------------------------------

    @Test
    fun tracksReadTitleArtistDurationAndCover() {
        val root = json.parseToJsonElement(
            """
            {"data":{"playlistV2":{"content":{"totalCount":1,"items":[
              {"itemV2":{"data":{
                "name":"Song","uri":"spotify:track:t1",
                "artists":{"items":[{"profile":{"name":"Artist"}}]},
                "albumOfTrack":{"name":"Album","coverArt":{"sources":[{"url":"https://img"}]}},
                "duration":{"totalMilliseconds":180000}
              }}}
            ]}}}}
            """.trimIndent(),
        ).jsonObject
        val (items, total, raw) = parseTrackPage(root)
        assertEquals(1, total)
        assertEquals(1, raw)
        val track = items.single()
        assertEquals("t1", track.id)
        assertEquals("Song", track.title)
        assertEquals("Artist", track.artist)
        assertEquals("Album", track.album)
        assertEquals(180_000L, track.durationMs)
        assertEquals("https://img", track.imageUrl)
    }

    @Test
    fun trackDurationFieldIsAlsoRead() {
        // Some playlist pages carry `trackDuration` instead of `duration`.
        val root = json.parseToJsonElement(
            """
            {"data":{"playlistV2":{"content":{"totalCount":1,"items":[
              {"itemV2":{"data":{
                "name":"Song","uri":"spotify:track:t1",
                "artists":{"items":[{"profile":{"name":"Artist"}}]},
                "trackDuration":{"totalMilliseconds":239835}
              }}}
            ]}}}}
            """.trimIndent(),
        ).jsonObject
        val (items, _, _) = parseTrackPage(root)
        assertEquals(239_835L, items.single().durationMs)
    }

    @Test
    fun blankTitledRowsAreSkippedButCounted() {
        val root = json.parseToJsonElement(
            """
            {"data":{"playlistV2":{"content":{"totalCount":3,"items":[
              {"itemV2":{"data":{"name":"One","uri":"spotify:track:a","artists":{"items":[]}}}},
              {"itemV2":{"data":{"name":"  ","uri":"spotify:track:b","artists":{"items":[]}}}},
              {"itemV2":{"data":{"name":"Two","uri":"spotify:track:c","artists":{"items":[]}}}}
            ]}}}}
            """.trimIndent(),
        ).jsonObject
        val (items, total, raw) = parseTrackPage(root)
        assertEquals(listOf("One", "Two"), items.map { it.title })
        assertEquals(3, total)
        assertEquals(3, raw)
    }

    // ---- Liked Songs page ----------------------------------------------------

    @Test
    fun likedPageReadsTracksUnderLibrary() {
        val root = json.parseToJsonElement(
            """
            {"data":{"me":{"library":{"tracks":{"totalCount":1,"items":[
              {"track":{"_uri":"spotify:track:liked1","data":{
                "name":"Liked Song",
                "artists":{"items":[{"profile":{"name":"Someone"}}]},
                "albumOfTrack":{"name":"Album","coverArt":{"sources":[{"url":"https://img"}]}},
                "trackDuration":{"totalMilliseconds":213000}
              }}}
            ]}}}}}
            """.trimIndent(),
        ).jsonObject
        val (items, total, raw) = parseLikedPage(root)
        assertEquals(1, total)
        assertEquals(1, raw)
        val track = items.single()
        assertEquals("liked1", track.id)
        assertEquals("Liked Song", track.title)
        assertEquals("Someone", track.artist)
        assertEquals(213_000L, track.durationMs)
    }

    @Test
    fun emptyResponsesThrow() {
        val root = json.parseToJsonElement("""{"data":{}}""").jsonObject
        try {
            parsePlaylistPage(root)
            throw AssertionError("expected IllegalStateException")
        } catch (_: IllegalStateException) {}
        try {
            parseTrackPage(root)
            throw AssertionError("expected IllegalStateException")
        } catch (_: IllegalStateException) {}
        try {
            parseLikedPage(root)
            throw AssertionError("expected IllegalStateException")
        } catch (_: IllegalStateException) {}
    }
}
