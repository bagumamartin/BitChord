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
        "header": {
                "musicElementHeaderRenderer": {
                        "elementRenderer": {
                                "newElement": {
                                        "type": {
                                                "componentType": {
                                                        "model": {
                                                                "highlightsCarouselRenderer": {
                                                                        "panels": [
                                                                                {
                                                                                        "title": "Your Recap",
                                                                                        "strapline": "Your 2026 Recap",
                                                                                        "description": "The music that shaped your year.",
                                                                                        "thumbnail": {
                                                                                                "image": {
                                                                                                        "thumbnails": [
                                                                                                                {
                                                                                                                        "url": "https://img.example.com/recap.jpg"
                                                                                                                }
                                                                                                        ]
                                                                                                }
                                                                                        },
                                                                                        "textOnTap": {
                                                                                                "browseEndpoint": {
                                                                                                        "browseId": "VLRLRYR2026"
                                                                                                }
                                                                                        }
                                                                                }
                                                                        ]
                                                                }
                                                        }
                                                }
                                        }
                                }
                        }
                }
        },
        "contents": {
                "singleColumnBrowseResultsRenderer": {
                        "tabs": [
                                {
                                        "tabRenderer": {
                                                "content": {
                                                        "sectionListRenderer": {
                                                                "contents": [
                                                                        {
                                                                                "musicCarouselShelfRenderer": {
                                                                                        "header": {
                                                                                                "musicCarouselShelfBasicHeaderRenderer": {
                                                                                                        "title": {
                                                                                                                "runs": [
                                                                                                                        {
                                                                                                                                "text": "Your Recaps"
                                                                                                                        }
                                                                                                                ]
                                                                                                        }
                                                                                                }
                                                                                        },
                                                                                        "contents": [
                                                                                                {
                                                                                                        "musicTwoRowItemRenderer": {
                                                                                                                "title": {
                                                                                                                        "runs": [
                                                                                                                                {
                                                                                                                                        "text": "Your Recap 2026"
                                                                                                                                }
                                                                                                                        ]
                                                                                                                },
                                                                                                                "subtitle": {
                                                                                                                        "runs": [
                                                                                                                                {
                                                                                                                                        "text": "Recap"
                                                                                                                                }
                                                                                                                        ]
                                                                                                                },
                                                                                                                "navigationEndpoint": {
                                                                                                                        "browseEndpoint": {
                                                                                                                                "browseId": "VLRLRYR2026"
                                                                                                                        }
                                                                                                                }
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
            }, browse = { id ->
                if (id == "FEmusic_listening_review") recapPage() else page("Shelf $id")
            })
            val feed = assertNotNull(published)
            val recap = assertNotNull(feed.recap)
            assertEquals("Your Recap", recap.title)
            assertEquals("Your 2026 Recap", recap.subtitle)
            assertEquals("https://img.example.com/recap.jpg", recap.coverUrl)
            assertEquals(1, recap.panels.size)
            assertEquals("VLRLRYR2026", recap.panels[0].browseId)
            assertEquals(1, recap.shelves.size)
            assertEquals("Your Recaps", recap.shelves[0].title)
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
