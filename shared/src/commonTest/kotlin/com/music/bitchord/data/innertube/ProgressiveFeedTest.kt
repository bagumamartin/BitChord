package com.music.bitchord.data.innertube

import kotlinx.coroutines.delay
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlin.test.*

class ProgressiveFeedTest {
    private fun page(title: String) = Json.parseToJsonElement("""{
        "musicCarouselShelfRenderer": {
            "header":{"musicCarouselShelfBasicHeaderRenderer":{"title":{"runs":[{"text":"$title"}]}}},
            "contents":[{"musicTwoRowItemRenderer":{"title":{"runs":[{"text":"Album"}]},
            "navigationEndpoint":{"browseEndpoint":{"browseId":"MPRE-fixture"}}}}]
        }}""") as kotlinx.serialization.json.JsonObject

    @Test fun primaryHomeAppearsWithoutWaitingForSupplements() = runTest {
        Innertube.cookie = null
        val times = mutableListOf<Long>()
        val titles = mutableListOf<List<String>>()
        HomeBridge.progressiveFeed(true, Innertube.sessionGeneration, publish = { feed, _ ->
            times += testScheduler.currentTime
            titles += feed.shelves.map { it.title }
        }, browse = { id ->
            delay(if (id == "FEmusic_home") 50 else 500)
            page(id)
        })
        assertEquals(50L, times.first())
        assertEquals(500L, times.last())
        assertEquals(listOf("FEmusic_home"), titles.first())
        assertEquals(listOf("FEmusic_home", "FEmusic_new_releases", "FEmusic_explore"), titles.last())
    }
    @Test fun homeKeepsArrivalOrderWhenExploreWins() = runTest {
        Innertube.cookie = null
        var titles = emptyList<String>()
        HomeBridge.progressiveFeed(true, Innertube.sessionGeneration, publish = { feed, _ ->
            titles = feed.shelves.map { it.title }
        }, browse = { id ->
            delay(when (id) { "FEmusic_explore" -> 10L; "FEmusic_home" -> 20L; else -> 30L })
            page(id)
        })
        assertEquals(listOf("FEmusic_explore", "FEmusic_home", "FEmusic_new_releases"), titles)
    }

    @Test fun exploreAndChartsRunConcurrently() = runTest {
        Innertube.cookie = null
        val times = mutableListOf<Long>()
        HomeBridge.progressiveFeed(false, Innertube.sessionGeneration, publish = { _, _ -> times += testScheduler.currentTime },
            browse = { id -> delay(if (id == "FEmusic_explore") 50 else 300); page(id) })
        assertEquals(listOf(50L, 300L), times)
    }

    private fun recapPage(): kotlinx.serialization.json.JsonObject = Json.parseToJsonElement("""
{
        "contents": {
                "twoColumnBrowseResultsRenderer": {
                        "tabs": [
                                {
                                        "tabRenderer": {
                                                "content": {
                                                        "sectionListRenderer": {
                                                                "contents": [
                                                                        {
                                                                                "itemSectionRenderer": {
                                                                                        "contents": [
                                                                                                {
                                                                                                        "horizontalShelfViewModel": {
                                                                                                                "items": [
                                                                                                                        {
                                                                                                                                "lockupViewModel": {
                                                                                                                                        "contentImage": {
                                                                                                                                                "collectionThumbnailViewModel": {
                                                                                                                                                        "primaryThumbnail": {
                                                                                                                                                                "thumbnailViewModel": {
                                                                                                                                                                        "image": {
                                                                                                                                                                                "sources": [
                                                                                                                                                                                        {"url": "https://www.gstatic.com/music/listening_review/YEARLY_REVIEW_2026_544x544.png", "width": 544, "height": 544}
                                                                                                                                                                                ]
                                                                                                                                                                        },
                                                                                                                                                                        "overlays": [
                                                                                                                                                                                {
                                                                                                                                                                                        "thumbnailOverlayBadgeViewModel": {
                                                                                                                                                                                                "thumbnailBadges": [
                                                                                                                                                                                                        {"thumbnailBadgeViewModel": {"text": "100 songs"}}
                                                                                                                                                                                                ]
                                                                                                                                                                                        }
                                                                                                                                                                                }
                                                                                                                                                                        ],
                                                                                                                                                                        "backgroundColor": {"lightTheme": 1124441, "darkTheme": 1124441}
                                                                                                                                                                }
                                                                                                                                                        }
                                                                                                                                                }
                                                                                                                                        },
                                                                                                                                        "metadata": {
                                                                                                                                                "lockupMetadataViewModel": {
                                                                                                                                                        "title": {"content": "2026 Recap"},
                                                                                                                                                        "metadata": {
                                                                                                                                                                "contentMetadataViewModel": {
                                                                                                                                                                        "metadataRows": [
                                                                                                                                                                                {
                                                                                                                                                                                        "metadataParts": [
                                                                                                                                                                                                        {
                                                                                                                                                                                                                "text": {
                                                                                                                                                                                                                        "content": "View full playlist",
                                                                                                                                                                                                                        "commandRuns": [
                                                                                                                                                                                                                                {
                                                                                                                                                                                                                                        "onTap": {
                                                                                                                                                                                                                                                "innertubeCommand": {
                                                                                                                                                                                                                                                        "browseEndpoint": {"browseId": "VLLRYRfixture01"}
                                                                                                                                                                                                                                                }
                                                                                                                                                                                                                                        }
                                                                                                                                                                                                                                }
                                                                                                                                                                                                                        ]
                                                                                                                                                                                                                }
                                                                                                                                                                                                        }
                                                                                                                                                                                                ]
                                                                                                                                                                                }
                                                                                                                                                                        ]
                                                                                                                                                                }
                                                                                                                                                        }
                                                                                                                                                }
                                                                                                                                        },
                                                                                                                                        "contentId": "LRYRfixture01"
                                                                                                                                    }
                                                                                                                        }
                                                                                                                ]
                                                                                                        }
                                                                                                }
                                                                                        ]
                                                                                }
                                                                        }
                                                                ]
                                                        }
                                                }
                                        }
                                }
                        ]
                }
        }
}
    """.trimIndent()) as kotlinx.serialization.json.JsonObject

    @Test fun homePublishesRealRecapAlongsideShelves() = runTest {
        val previous = Innertube.cookie
        Innertube.cookie = "SAPISID=recap-test"
        try {
            val generation = Innertube.sessionGeneration
            var published: com.music.bitchord.data.model.HomeFeed? = null
            HomeBridge.progressiveFeed(true, generation, publish = { feed, complete ->
                if (complete) published = feed
            }, browse = { id -> page("Shelf $id") },
                recapLanding = { recapPage() })
            val feed = assertNotNull(published)
            val recap = assertNotNull(feed.recap)
            assertEquals(1, recap.recaps.size)
            assertEquals("2026 Recap", recap.recaps[0].title)
            assertEquals("VLLRYRfixture01", recap.recaps[0].browseId)
            assertEquals(100, recap.recaps[0].songCount)
            assertEquals(2026, recap.recaps[0].year)
            assertTrue(recap.recaps[0].yearly)
            assertTrue(feed.shelves.any { it.title == "Shelf FEmusic_home" })
        } finally {
            Innertube.cookie = previous
        }
    }

    @Test fun supplementalFailureRetainsPrimaryFeed() = runTest {
        Innertube.cookie = null
        val results = mutableListOf<Pair<List<String>, Boolean>>()
        HomeBridge.progressiveFeed(false, Innertube.sessionGeneration, publish = { feed, complete -> results += feed.shelves.map { it.title } to complete },
            browse = { if (it == "FEmusic_charts") error("offline") else page("Primary") })
        assertEquals(listOf("Primary"), results.last().first)
        assertTrue(results.last().second)
    }
    @Test fun accountSwitchDiscardsFeed() = runTest {
        Innertube.cookie = null
        val generation = Innertube.sessionGeneration
        try {
            assertFailsWith<Innertube.SessionChangedException> {
                HomeBridge.progressiveFeed(false, generation, publish = { _, _ -> fail("Obsolete feed was published") }, browse = {
                    Innertube.cookie = "SAPISID=new-account"
                    page("Obsolete")
                })
            }
        } finally { Innertube.cookie = null }
    }
}
