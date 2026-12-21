package com.music.bitchord.data.innertube

import kotlinx.serialization.json.Json
import kotlin.test.*

class CollectionTest {
    @Test fun albumsAndVideosKeepTheirDestinations() {
        val album = """{"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"Album"}]},"navigationEndpoint":{"browseEndpoint":{"browseId":"MPRE1"}}}}"""
        val video = """{"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"Video"}]},"aspectRatio":"MUSIC_TWO_ROW_ITEM_THUMBNAIL_ASPECT_RATIO_RECTANGLE_16_9","navigationEndpoint":{"watchEndpoint":{"videoId":"v1"}}}}"""
        val grid = Json.parseToJsonElement("""{"gridRenderer":{"items":[$album,$video,$album],"continuations":[{"nextContinuationData":{"continuation":"next"}}]}}""")
        val items = InnertubeParser.collectionItems(grid)
        assertEquals(listOf("MPRE1", "v1"), items.map { it.videoId ?: it.browseId })
        assertTrue(items.last().isVideo == true)
        assertEquals("next", InnertubeParser.continuationToken(grid))
        val next = Json.parseToJsonElement("""{"appendContinuationItemsAction":{"continuationItems":[$video]}}""")
        assertEquals("v1", InnertubeParser.collectionItems(next).single().videoId)
    }
}
