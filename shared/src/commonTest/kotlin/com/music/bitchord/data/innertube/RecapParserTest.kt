package com.music.bitchord.data.innertube

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Fixtures for the listener's own Recaps page (`FErecap_landing` on
 * www.youtube.com). The signed-in response shape is the WEB client's: a
 * two-column tab whose section list carries `horizontalShelfViewModel`s of
 * `lockupViewModel`s (the listener's Recaps, recognised by their
 * `gstatic.com/music/listening_review/` artwork) and `trophyViewModel`s (the
 * monthly badges), then a `gridShelfViewModel` of public playlists.
 */
class RecapParserTest {

    private fun json(text: String): JsonObject = Json.parseToJsonElement(text) as JsonObject

    /** One Recap lockup in the real shape, with the fields the parser reads. */
    private fun recapLockup(
        title: String,
        contentId: String,
        artName: String,
        badgeText: String,
        backgroundColor: Long,
    ): String = """
        {
          "lockupViewModel": {
            "contentImage": {
              "collectionThumbnailViewModel": {
                "primaryThumbnail": {
                  "thumbnailViewModel": {
                    "image": {
                      "sources": [
                        {"url": "https://www.gstatic.com/music/listening_review/${artName}_60x60.png", "width": 60, "height": 60},
                        {"url": "https://www.gstatic.com/music/listening_review/${artName}_544x544.png", "width": 544, "height": 544}
                      ]
                    },
                    "overlays": [
                      {
                        "thumbnailOverlayBadgeViewModel": {
                          "thumbnailBadges": [
                            {"thumbnailBadgeViewModel": {"text": "$badgeText"}}
                          ]
                        }
                      }
                    ],
                    "backgroundColor": {"lightTheme": $backgroundColor, "darkTheme": $backgroundColor}
                  }
                }
              }
            },
            "metadata": {
              "lockupMetadataViewModel": {
                "title": {"content": "$title"},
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
                                      "browseEndpoint": {"browseId": "VL$contentId"}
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
            "contentId": "$contentId",
            "contentType": "LOCKUP_CONTENT_TYPE_ALBUM"
          }
        }
    """.trimIndent()

    /** One trophy badge in the real shape. */
    private fun trophyBadge(
        title: String,
        subtitle: String,
        earnTime: String,
        artistImage: String,
        badgeImage: String,
        channelId: String? = null,
    ): String {
        val channelLink = channelId?.let {
            ""","menuOnTapCommand": {"innertubeCommand": {"browseEndpoint": {"browseId": "$it"}}}"""
        } ?: ""
        return """
        {
          "trophyViewModel": {
            "trophyData": {
              "title": {"content": "$title"},
              "subtitle": {"content": "$subtitle"},
              "earnTime": {"content": "$earnTime"},
              "lightThemedTrophyImage": {
                "sources": [{"url": "$artistImage", "width": 105, "height": 105}]
              },
              "secondaryImage": {
                "sources": [{"url": "$badgeImage", "width": 46, "height": 46}]
              }$channelLink
            }
          }
        }
        """.trimIndent()
    }

    /** One public-playlist lockup from the grid shelf (ytimg artwork). */
    private fun popularLockup(title: String, contentId: String, subtitle: String): String = """
        {
          "lockupViewModel": {
            "contentImage": {
              "collectionThumbnailViewModel": {
                "primaryThumbnail": {
                  "thumbnailViewModel": {
                    "image": {
                      "sources": [
                        {"url": "https://i9.ytimg.com/s_p/$contentId/mqdefault.jpg", "width": 180, "height": 180},
                        {"url": "https://i9.ytimg.com/s_p/$contentId/maxresdefault.jpg", "width": 1200, "height": 1200}
                      ]
                    }
                  }
                }
              }
            },
            "metadata": {
              "lockupMetadataViewModel": {
                "title": {"content": "$title"},
                "metadata": {
                  "contentMetadataViewModel": {
                    "metadataRows": [
                      {"metadataParts": [{"text": {"content": "$subtitle", "commandRuns": [
                        {"onTap": {"innertubeCommand": {"browseEndpoint": {"browseId": "UCfixturechannel"}}}}
                      ]}}]},
                      {
                        "metadataParts": [
                          {
                            "text": {
                              "content": "View full playlist",
                              "commandRuns": [
                                {
                                  "onTap": {
                                    "innertubeCommand": {
                                      "browseEndpoint": {"browseId": "VL$contentId"}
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
            "contentId": "$contentId",
            "contentType": "LOCKUP_CONTENT_TYPE_ALBUM"
          }
        }
    """.trimIndent()

    /** A full page in the real shape: Recaps shelf, badges shelf, popular grid. */
    private fun fullPage(recapItems: String, badgeItems: String, popularItems: String): JsonObject = json(
        """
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
                                    "items": [$recapItems]
                                  }
                                }
                              ]
                            }
                          },
                          {
                            "itemSectionRenderer": {
                              "contents": [
                                {
                                  "horizontalShelfViewModel": {
                                    "items": [$badgeItems]
                                  }
                                }
                              ]
                            }
                          },
                          {
                            "itemSectionRenderer": {
                              "contents": [
                                {
                                  "gridShelfViewModel": {
                                    "contents": [$popularItems]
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
        """.trimIndent()
    )

    @Test
    fun parses_recaps_badges_and_popular_in_youtubes_order() {
        val page = InnertubeParser.parseRecap(fullPage(
            recapItems = listOf(
                recapLockup("2026 Recap", "LRYRfixture01", "YEARLY_REVIEW_2026", "100 songs", 1124441),
                recapLockup("September-November Recap '26", "RDRPfixture02", "FALL_2026", "49 songs", 5844245),
                recapLockup("June-August Recap '24", "LRSRfixture04", "SUMMER_3", "36 songs", 5844245),
            ).joinToString(","),
            badgeItems = listOf(
                trophyBadge(
                    "Top Listener of Chris Brown",
                    "You were in the top 0.01% of their audience of 87 million in November 2026",
                    "Dec 2, 2026",
                    "https://lh3.googleusercontent.com/artist-chris",
                    "https://www.gstatic.com/youtube/img/celebrations/music/top_listener/headphones_v0.png",
                    channelId = "UCchrisbrown",
                ),
                trophyBadge(
                    "Top Listener of Nicki Minaj",
                    "You were in the top 0.01% of their audience of 149 million in October 2026",
                    "Nov 2, 2026",
                    "https://lh3.googleusercontent.com/artist-nicki",
                    "https://www.gstatic.com/youtube/img/celebrations/music/top_listener/headphones_v0.png",
                ),
            ).joinToString(","),
            popularItems = listOf(
                popularLockup("Hits of 2026", "RDCLAK5uy_fixture01", "YouTube Music"),
                popularLockup("Pop Hits 2026", "RDCLAK5uy_fixture02", "YouTube Music"),
            ).joinToString(","),
        ))

        // Recaps: order kept, duplicates dropped by browseId.
        assertEquals(3, page.recaps.size)
        val yearly = page.recaps[0]
        assertEquals("2026 Recap", yearly.title)
        assertEquals("VLLRYRfixture01", yearly.browseId)
        assertEquals("https://www.gstatic.com/music/listening_review/YEARLY_REVIEW_2026_544x544.png", yearly.coverUrl)
        assertEquals(100, yearly.songCount)
        assertEquals(2026, yearly.year)
        assertTrue(yearly.yearly)
        assertEquals(1124441L, yearly.color)

        val fall = page.recaps[1]
        assertEquals("September-November Recap '26", fall.title)
        assertEquals("VLRDRPfixture02", fall.browseId)
        assertEquals(49, fall.songCount)
        assertEquals(2026, fall.year)
        assertFalse(fall.yearly)

        // SUMMER_3 has no _20dd in the artwork name; the year comes from '24.
        val summer3 = page.recaps[2]
        assertEquals("June-August Recap '24", summer3.title)
        assertEquals(2024, summer3.year)
        assertFalse(summer3.yearly)
        assertEquals(36, summer3.songCount)

        // Badges.
        assertEquals(2, page.badges.size)
        val badge = page.badges[0]
        assertEquals("Top Listener of Chris Brown", badge.title)
        assertEquals("You were in the top 0.01% of their audience of 87 million in November 2026", badge.detail)
        assertEquals("Dec 2, 2026", badge.date)
        assertEquals("https://lh3.googleusercontent.com/artist-chris", badge.imageUrl)
        assertEquals("https://www.gstatic.com/youtube/img/celebrations/music/top_listener/headphones_v0.png", badge.badgeUrl)
        assertEquals("UCchrisbrown", badge.artistBrowseId)
        assertNull(page.badges[1].artistBrowseId)

        // Popular playlists.
        assertEquals(2, page.popular.size)
        assertEquals("Hits of 2026", page.popular[0].title)
        assertEquals("YouTube Music", page.popular[0].subtitle)
        assertEquals("VLRDCLAK5uy_fixture01", page.popular[0].browseId)
        assertEquals("https://i9.ytimg.com/s_p/RDCLAK5uy_fixture01/maxresdefault.jpg", page.popular[0].thumbnailUrl)

        assertFalse(page.isEmpty)
    }

    @Test
    fun page_without_recaps_is_empty() {
        // A listener with nothing gets the ineligible page: a linear layout
        // with a preview image and a message, no Recaps shelf at all.
        val page = InnertubeParser.parseRecap(json(
            """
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
                                      "linearLayoutViewModel": {
                                        "items": [
                                          {"contentPreviewImageViewModel": {}},
                                          {"basicContentViewModel": {"paragraphs": [{"text": {"content": "No Recap available"}}]}}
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
            """.trimIndent()
        ))
        assertTrue(page.isEmpty)
        assertTrue(page.recaps.isEmpty())
        assertTrue(page.badges.isEmpty())
        assertTrue(page.popular.isEmpty())
    }

    @Test
    fun another_language_is_told_apart_by_structure_not_words() {
        // The same shape with German text: the parser must not match on words.
        val page = InnertubeParser.parseRecap(fullPage(
            recapItems = recapLockup("Dein Recap 2026", "LRYRde01", "YEARLY_REVIEW_2026", "100 Songs", 1124441),
            badgeItems = trophyBadge(
                "Top-Hörer von Chris Brown",
                "Du gehörst zu den Top 0,01 % ihrer Hörerschaft",
                "2. Dez. 2026",
                "https://lh3.googleusercontent.com/artist-chris",
                "https://www.gstatic.com/youtube/img/celebrations/music/top_listener/headphones_v0.png",
            ),
            popularItems = popularLockup("Hits 2026", "RDCLAK5uy_de01", "YouTube Music"),
        ))
        assertEquals(1, page.recaps.size)
        assertEquals("Dein Recap 2026", page.recaps[0].title)
        assertEquals(2026, page.recaps[0].year)
        assertTrue(page.recaps[0].yearly)
        assertEquals(100, page.recaps[0].songCount)
        assertEquals(1, page.badges.size)
        assertEquals("Top-Hörer von Chris Brown", page.badges[0].title)
        assertEquals(1, page.popular.size)
    }

    @Test
    fun unknown_extra_sections_are_ignored() {
        val page = InnertubeParser.parseRecap(json(
            """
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
                                    {"horizontalShelfViewModel": {"items": [${recapLockup("2026 Recap", "LRYRfixture01", "YEARLY_REVIEW_2026", "100 songs", 1124441)}]}}
                                  ]
                                }
                              },
                              {"messageRenderer": {"text": {"runs": [{"text": "Something else"}]}}},
                              {"unknownFutureRenderer": {"foo": "bar"}},
                              {
                                "itemSectionRenderer": {
                                  "contents": [
                                    {"horizontalShelfViewModel": {"items": [${recapLockup("2026 Recap", "LRYRfixture01", "YEARLY_REVIEW_2026", "100 songs", 1124441)}]}}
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
            """.trimIndent()
        ))
        // The duplicate Recap (same browseId) is dropped.
        assertEquals(1, page.recaps.size)
        assertEquals("VLLRYRfixture01", page.recaps[0].browseId)
    }

    @Test
    fun missing_fields_are_tolerated() {
        // A lockup with no badge text, no background colour, no metadata rows:
        // the browseId falls back to the content id, the rest stay null.
        val page = InnertubeParser.parseRecap(json(
            """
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
                                                          {"url": "https://www.gstatic.com/music/listening_review/SUMMER_2026_544x544.png", "width": 544, "height": 544}
                                                        ]
                                                      }
                                                    }
                                                  }
                                                }
                                              },
                                              "metadata": {
                                                "lockupMetadataViewModel": {
                                                  "title": {"content": "Summer Recap"}
                                                }
                                              },
                                              "contentId": "LRSRfixture03"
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
            """.trimIndent()
        ))
        assertEquals(1, page.recaps.size)
        val entry = page.recaps[0]
        assertEquals("Summer Recap", entry.title)
        assertEquals("VLLRSRfixture03", entry.browseId)
        assertNull(entry.songCount)
        assertNull(entry.color)
        assertEquals(2026, entry.year)
        assertFalse(entry.yearly)
    }

    @Test
    fun empty_response_is_reported_as_empty() {
        val page = InnertubeParser.parseRecap(json(
            """{"responseContext": {"visitorData": "abc"}}"""
        ))
        assertTrue(page.isEmpty)
        assertTrue(page.recaps.isEmpty())
        assertTrue(page.badges.isEmpty())
        assertTrue(page.popular.isEmpty())
    }
}
