package com.music.bitchord.data.innertube

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Fixtures for YouTube Music's real "Your Recap" endpoint
 * (`FEmusic_listening_review`). The signed-in response shape follows
 * YouTube.js's `Recap`/`HighlightsCarousel` parser: a `musicElementHeaderRenderer`
 * wrapping an `elementRenderer` whose model holds the highlight panels, then a
 * single-column tab whose section list carries regular recap carousels.
 */
class RecapParserTest {

    private fun json(text: String): JsonObject = Json.parseToJsonElement(text) as JsonObject

    private fun recursiveRecapJson(): JsonObject = json(
        """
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
                              "thumbnail": {
                                "image": {
                                  "thumbnails": [
                                    {"url": "https://img.example.com/recap-2026-small.jpg", "width": 120, "height": 120},
                                    {"url": "https://img.example.com/recap-2026.jpg", "width": 720, "height": 720}
                                  ]
                                },
                                "onTap": {
                                  "browseEndpoint": {"browseId": "VLRLRYR2026", "params": "thumb-params"}
                                }
                              },
                              "backgroundImage": {
                                "image": {"thumbnails": [{"url": "https://img.example.com/recap-2026-bg.jpg"}]},
                                "gradientImage": {"thumbnails": [{"url": "https://img.example.com/recap-2026-gradient.jpg"}]}
                              },
                              "strapline": "Your 2026 Recap",
                              "title": "Your Recap",
                              "description": "The music that shaped your year.",
                              "textOnTap": {
                                "browseEndpoint": {"browseId": "VLRLRYR2026", "params": "recap-params"}
                              },
                              "cta": {
                                "title": "Play Recap",
                                "onTap": {"watchEndpoint": {"videoId": "story-video"}}
                              }
                            },
                            {
                              "backgroundImage": {
                                "image": {"thumbnails": [{"url": "https://img.example.com/recap-2025.jpg"}]}
                              },
                              "strapline": "Your 2025 Recap",
                              "title": "2025 Recap",
                              "description": "A look back at last year.",
                              "textOnTap": {
                                "browseEndpoint": {"browseId": "VLLRSR2025"}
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
                            "itemSectionRenderer": {
                              "contents": [
                                {
                                  "musicCarouselShelfRenderer": {
                                    "header": {
                                      "musicCarouselShelfBasicHeaderRenderer": {
                                        "title": {"runs": [{"text": "Your Recaps"}]},
                                        "moreContentButton": {
                                          "buttonRenderer": {
                                            "navigationEndpoint": {
                                              "browseEndpoint": {
                                                "browseId": "UCme",
                                                "params": "more-params"
                                              }
                                            }
                                          }
                                        }
                                      }
                                    },
                                    "contents": [
                                      {
                                        "musicTwoRowItemRenderer": {
                                          "title": {"runs": [{"text": "Your Recap 2026"}]},
                                          "subtitle": {"runs": [{"text": "Recap"}]},
                                          "thumbnailRenderer": {
                                            "musicThumbnailRenderer": {
                                              "thumbnail": {
                                                "thumbnails": [{"url": "https://img.example.com/card-2026.jpg"}]
                                              }
                                            }
                                          },
                                          "navigationEndpoint": {
                                            "browseEndpoint": {"browseId": "VLRLRYR2026"}
                                          }
                                        }
                                      },
                                      {
                                        "musicTwoRowItemRenderer": {
                                          "title": {"runs": [{"text": "Your Recap 2025"}]},
                                          "subtitle": {"runs": [{"text": "Recap"}]},
                                          "thumbnailRenderer": {
                                            "musicThumbnailRenderer": {
                                              "thumbnail": {
                                                "thumbnails": [{"url": "https://img.example.com/card-2025.jpg"}]
                                              }
                                            }
                                          },
                                          "navigationEndpoint": {
                                            "browseEndpoint": {"browseId": "VLLRSR2025"}
                                          }
                                        }
                                      }
                                    ]
                                  }
                                }
                              ]
                            }
                          },
                          {
                            "messageRenderer": {
                              "text": {"runs": [{"text": "More recaps soon"}]}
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
    fun parses_highlights_header_with_multiple_recap_panels() {
        val page = InnertubeParser.parseRecap(recursiveRecapJson())

        assertEquals("Your Recap", page.title)
        assertEquals("Your 2026 Recap", page.subtitle)
        assertEquals("The music that shaped your year.", page.description)
        assertEquals("https://img.example.com/recap-2026.jpg", page.coverUrl)
        assertEquals(2, page.panels.size)

        val first = page.panels[0]
        assertEquals("Your Recap", first.title)
        assertEquals("Your 2026 Recap", first.strapline)
        assertEquals("The music that shaped your year.", first.description)
        assertEquals("https://img.example.com/recap-2026.jpg", first.thumbnailUrl)
        assertEquals("https://img.example.com/recap-2026-bg.jpg", first.backgroundUrl)
        assertEquals("VLRLRYR2026", first.browseId)
        assertEquals("recap-params", first.params)
        assertNull(first.videoId)
        assertEquals("Play Recap", first.ctaTitle)

        val second = page.panels[1]
        assertEquals("2025 Recap", second.title)
        assertEquals("VLLRSR2025", second.browseId)
        assertEquals("https://img.example.com/recap-2025.jpg", second.backgroundUrl)
        assertNull(second.thumbnailUrl)
    }

    @Test
    fun parses_recap_shelves_inside_item_sections_with_more_metadata() {
        val page = InnertubeParser.parseRecap(recursiveRecapJson())

        assertEquals(1, page.shelves.size)
        val shelf = page.shelves[0]
        assertEquals("Your Recaps", shelf.title)
        assertEquals(2, shelf.items.size)
        assertEquals("VLRLRYR2026", shelf.items[0].browseId)
        assertEquals("Your Recap 2026", shelf.items[0].title)
        assertEquals("VLLRSR2025", shelf.items[1].browseId)
        assertEquals("UCme", shelf.moreBrowseId)
        assertEquals("more-params", shelf.moreParams)
        assertEquals("CARDS", shelf.layout)
    }

    @Test
    fun parses_plain_music_header_and_panel_video_destination() {
        val page = InnertubeParser.parseRecap(json(
            """
            {
              "header": {
                "musicHeaderRenderer": {
                  "title": {"runs": [{"text": "Your Recap"}]},
                  "subtitle": {"runs": [{"text": "2024 in music"}]},
                  "description": {"runs": [{"text": "Revisit your year."}]},
                  "thumbnail": {
                    "musicThumbnailRenderer": {
                      "thumbnail": {"thumbnails": [{"url": "https://img.example.com/header-2024.jpg"}]}
                    }
                  }
                },
                "musicElementHeaderRenderer": {
                  "elementRenderer": {
                    "newElement": {
                      "type": {
                        "componentType": {
                          "model": {
                            "highlightsCarouselRenderer": {
                              "panels": [
                                {
                                  "title": "Recap Story",
                                  "textOnTap": {
                                    "commandExecutorCommand": {
                                      "commands": [
                                        {"watchEndpoint": {"videoId": "recap-story-2024"}}
                                      ]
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
                                      "title": {"runs": [{"text": "Recap playlists"}]}
                                    }
                                  },
                                  "contents": [
                                    {
                                      "musicTwoRowItemRenderer": {
                                        "title": {"runs": [{"text": "Your Recap 2024"}]},
                                        "subtitle": {"runs": [{"text": "Recap"}]},
                                        "thumbnailRenderer": {
                                          "musicThumbnailRenderer": {
                                            "thumbnail": {
                                              "thumbnails": [{"url": "https://img.example.com/card-2024.jpg"}]
                                            }
                                          }
                                        },
                                        "navigationEndpoint": {
                                          "browseEndpoint": {"browseId": "VLRLRYR2024"}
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
            """.trimIndent()
        ))

        assertEquals(1, page.panels.size)
        assertEquals("recap-story-2024", page.panels[0].videoId)
        assertNull(page.panels[0].browseId)
        assertEquals("https://img.example.com/header-2024.jpg", page.coverUrl)
        assertEquals(1, page.shelves.size)
        assertEquals("Your Recap 2024", page.shelves[0].items[0].title)
    }

    @Test
    fun accepts_plain_highlights_carousel_model_key_and_image_sources() {
        val page = InnertubeParser.parseRecap(json(
            """
            {
              "header": {
                "musicElementHeaderRenderer": {
                  "elementRenderer": {
                    "newElement": {
                      "type": {
                        "componentType": {
                          "model": {
                            "highlightsCarousel": {
                              "panels": [
                                {
                                  "image": {
                                    "sources": [
                                      {"url": "https://img.example.com/small.jpg", "width": 100, "height": 100},
                                      {"url": "https://img.example.com/large.jpg", "width": 900, "height": 900}
                                    ]
                                  },
                                  "caption": "Recap 2023",
                                  "description": "Your year in music.",
                                  "textOnTap": {
                                    "browseEndpoint": {"browseId": "VLRDRP2023", "params": "p3"}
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
              }
            }
            """.trimIndent()
        ))

        assertFalse(page.isEmpty)
        assertEquals("Recap 2023", page.title)
        assertEquals("Your year in music.", page.description)
        assertEquals("https://img.example.com/large.jpg", page.coverUrl)
        assertEquals("VLRDRP2023", page.panels[0].browseId)
        assertEquals("p3", page.panels[0].params)
        assertTrue(page.shelves.isEmpty())
    }

    @Test
    fun empty_recap_response_is_reported_as_empty() {
        val page = InnertubeParser.parseRecap(json(
            """{"responseContext": {"visitorData": "abc"}}"""
        ))
        assertTrue(page.isEmpty)
        assertTrue(page.panels.isEmpty())
        assertTrue(page.shelves.isEmpty())
        assertNull(page.coverUrl)
    }
}
