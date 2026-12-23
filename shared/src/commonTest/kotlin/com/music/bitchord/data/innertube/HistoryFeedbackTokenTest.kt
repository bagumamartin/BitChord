package com.music.bitchord.data.innertube

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/**
 * Fixtures for the "Remove from history" feedback token on a history row's
 * menu, shaped like upstream's `extractFeedbackToken` tests. The token hangs
 * off a `menuServiceItemRenderer` whose icon type is `REMOVE_FROM_HISTORY`
 * (current) or `DELETE` (legacy), at any depth inside the item's subtree.
 */
class HistoryFeedbackTokenTest {

    /** A row needs a title to be read at all; the rest is what each test is about. */
    private fun json(text: String): JsonObject = JsonObject(mapOf("musicResponsiveListItemRenderer" to JsonObject(
        (Json.parseToJsonElement(text) as JsonObject) + (Json.parseToJsonElement(
            """{"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Title"}]}}}]}""",
        ) as JsonObject),
    )))

    @Test
    fun `extracts token from REMOVE_FROM_HISTORY menu item`() {
        val renderer = json(
            """
            {
              "playlistItemData": {"videoId": "abc123"},
              "menu": {
                "menuRenderer": {
                  "items": [
                    {
                      "menuServiceItemRenderer": {
                        "icon": {"iconType": "REMOVE_FROM_HISTORY"},
                        "serviceEndpoint": {
                          "feedbackEndpoint": {
                            "feedbackToken": "token-abc-123"
                          }
                        }
                      }
                    }
                  ]
                }
              }
            }
            """,
        )
        val song = InnertubeParser.collectSongsDeep(renderer).firstOrNull()
        assertEquals("token-abc-123", song?.feedbackToken)
    }

    @Test
    fun `extracts token from legacy DELETE icon type`() {
        val renderer = json(
            """
            {
              "playlistItemData": {"videoId": "abc123"},
              "menu": {
                "menuRenderer": {
                  "items": [
                    {
                      "menuServiceItemRenderer": {
                        "icon": {"iconType": "DELETE"},
                        "serviceEndpoint": {
                          "feedbackEndpoint": {
                            "feedbackToken": "legacy-token"
                          }
                        }
                      }
                    }
                  ]
                }
              }
            }
            """,
        )
        val song = InnertubeParser.collectSongsDeep(renderer).firstOrNull()
        assertEquals("legacy-token", song?.feedbackToken)
    }

    @Test
    fun `finds token nested deep inside the menu item subtree`() {
        val renderer = json(
            """
            {
              "playlistItemData": {"videoId": "abc123"},
              "menu": {
                "menuRenderer": {
                  "items": [
                    {
                      "menuServiceItemRenderer": {
                        "icon": {"iconType": "REMOVE_FROM_HISTORY"},
                        "serviceEndpoint": {
                          "commandExecutorCommand": {
                            "commands": [
                              {
                                "feedbackEndpoint": {
                                  "feedbackToken": "deeply-nested-token"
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
            """,
        )
        val song = InnertubeParser.collectSongsDeep(renderer).firstOrNull()
        assertEquals("deeply-nested-token", song?.feedbackToken)
    }

    @Test
    fun `skips toggle menu items when looking for the token`() {
        val renderer = json(
            """
            {
              "playlistItemData": {"videoId": "abc123"},
              "menu": {
                "menuRenderer": {
                  "items": [
                    {
                      "toggleMenuServiceItemRenderer": {
                        "defaultIcon": {"iconType": "LIBRARY_ADD"},
                        "defaultServiceEndpoint": {
                          "feedbackEndpoint": {"feedbackToken": "library-token"}
                        }
                      }
                    },
                    {
                      "menuServiceItemRenderer": {
                        "icon": {"iconType": "REMOVE_FROM_HISTORY"},
                        "serviceEndpoint": {
                          "feedbackEndpoint": {"feedbackToken": "history-token"}
                        }
                      }
                    }
                  ]
                }
              }
            }
            """,
        )
        val song = InnertubeParser.collectSongsDeep(renderer).firstOrNull()
        assertEquals("history-token", song?.feedbackToken)
    }

    @Test
    fun `returns null when no menu is present`() {
        val renderer = json(
            """
            {
              "playlistItemData": {"videoId": "abc123"},
              "flexColumns": [
                {
                  "musicResponsiveListItemFlexColumnRenderer": {
                    "text": {"runs": [{"text": "Some Song"}]}
                  }
                }
              ]
            }
            """,
        )
        val song = InnertubeParser.collectSongsDeep(renderer).firstOrNull()
        assertNull(song?.feedbackToken)
    }

    @Test
    fun `returns null when menu item has wrong icon type`() {
        val renderer = json(
            """
            {
              "playlistItemData": {"videoId": "abc123"},
              "menu": {
                "menuRenderer": {
                  "items": [
                    {
                      "menuServiceItemRenderer": {
                        "icon": {"iconType": "SHARE"},
                        "serviceEndpoint": {
                          "feedbackEndpoint": {"feedbackToken": "share-token"}
                        }
                      }
                    }
                  ]
                }
              }
            }
            """,
        )
        val song = InnertubeParser.collectSongsDeep(renderer).firstOrNull()
        assertNull(song?.feedbackToken)
    }

    @Test
    fun `returns null when menu item has no feedback token`() {
        val renderer = json(
            """
            {
              "playlistItemData": {"videoId": "abc123"},
              "menu": {
                "menuRenderer": {
                  "items": [
                    {
                      "menuServiceItemRenderer": {
                        "icon": {"iconType": "REMOVE_FROM_HISTORY"},
                        "serviceEndpoint": {
                          "browseEndpoint": {"browseId": "somewhere"}
                        }
                      }
                    }
                  ]
                }
              }
            }
            """,
        )
        val song = InnertubeParser.collectSongsDeep(renderer).firstOrNull()
        assertNull(song?.feedbackToken)
    }

    @Test
    fun `uses defaultIcon when icon is absent`() {
        val renderer = json(
            """
            {
              "playlistItemData": {"videoId": "abc123"},
              "menu": {
                "menuRenderer": {
                  "items": [
                    {
                      "menuServiceItemRenderer": {
                        "defaultIcon": {"iconType": "REMOVE_FROM_HISTORY"},
                        "serviceEndpoint": {
                          "feedbackEndpoint": {"feedbackToken": "default-icon-token"}
                        }
                      }
                    }
                  ]
                }
              }
            }
            """,
        )
        val song = InnertubeParser.collectSongsDeep(renderer).firstOrNull()
        assertEquals("default-icon-token", song?.feedbackToken)
    }
}
