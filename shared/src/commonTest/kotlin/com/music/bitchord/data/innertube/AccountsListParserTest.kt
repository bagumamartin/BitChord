package com.music.bitchord.data.innertube

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * `parseAccountsList`, against the shapes the real `account/accounts_list`
 * response arrives in.
 *
 * The endpoint answers two shapes depending on what the client asked for: a
 * popup menu (`getMultiPageMenuAction`) where each channel is an `accountItem`
 * nested inside section renderers, or a full page
 * (`updateChannelSwitcherPageAction`) where each channel is an
 * `accountItemRenderer`. Both are built here as synthetic fixtures — no
 * network, no credentials — because the decisions the parser makes about a
 * body it is given are the part that has to stay put when the response is
 * refitted.
 *
 * Built with `buildJsonObject` rather than written as JSON text, so a fixture
 * change is a type change and a typo is a compile error rather than a test
 * that quietly asserts nothing.
 */
class AccountsListParserTest {

    // ---- Fixture builders ---------------------------------------------------

    private fun runs(vararg text: String): JsonObject = buildJsonObject {
        put("runs", buildJsonArray {
            text.forEach { add(buildJsonObject { put("text", JsonPrimitive(it)) }) }
        })
    }

    private fun thumbnails(vararg urls: String): JsonObject = buildJsonObject {
        put("thumbnails", buildJsonArray {
            urls.forEach { add(buildJsonObject { put("url", JsonPrimitive(it)) }) }
        })
    }

    private fun pageIdToken(pageId: String): JsonObject = buildJsonObject {
        put("pageIdToken", buildJsonObject { put("pageId", JsonPrimitive(pageId)) })
    }

    private fun datasyncIdToken(dataSyncId: String): JsonObject = buildJsonObject {
        put("datasyncIdToken", buildJsonObject { put("datasyncIdToken", JsonPrimitive(dataSyncId)) })
    }

    private fun signinToken(url: String): JsonObject = buildJsonObject {
        put("accountSigninToken", buildJsonObject { put("signinUrl", JsonPrimitive(url)) })
    }

    /**
     * One channel entry as the popup shape carries it (`accountItem`) or the
     * page shape carries it (`accountItemRenderer`). The fields are identical;
     * only the wrapping key differs.
     */
    private fun accountItem(
        wrapperKey: String,
        name: String,
        handle: String = "",
        avatarUrl: String? = null,
        isSelected: Boolean = false,
        pageId: String? = null,
        dataSyncId: String? = null,
        signinUrl: String? = null,
    ): JsonObject = buildJsonObject {
        put(wrapperKey, buildJsonObject {
            put("accountName", runs(name))
            if (handle.isNotBlank()) put("channelHandle", runs(handle))
            avatarUrl?.let { put("accountPhoto", thumbnails(it)) }
            put("isSelected", JsonPrimitive(isSelected))
            put("serviceEndpoint", buildJsonObject {
                put("selectActiveIdentityEndpoint", buildJsonObject {
                    put("supportedTokens", buildJsonArray {
                        signinUrl?.let { add(signinToken(it)) }
                        pageId?.let { add(pageIdToken(it)) }
                        dataSyncId?.let { add(datasyncIdToken(it)) }
                    })
                })
            })
        })
    }

    /** The popup-menu response shape: actions[].getMultiPageMenuAction... */
    private fun popupResponse(vararg items: JsonObject): JsonObject = buildJsonObject {
        put("actions", buildJsonArray {
            add(buildJsonObject {
                put("getMultiPageMenuAction", buildJsonObject {
                    put("menu", buildJsonObject {
                        put("multiPageMenuRenderer", buildJsonObject {
                            put("sections", buildJsonArray {
                                add(buildJsonObject {
                                    put("accountSectionListRenderer", buildJsonObject {
                                        put("contents", buildJsonArray {
                                            add(buildJsonObject {
                                                put("accountItemSectionRenderer", buildJsonObject {
                                                    put("contents", buildJsonArray {
                                                        items.forEach { add(it) }
                                                    })
                                                })
                                            })
                                        })
                                    })
                                })
                            })
                        })
                    })
                })
            })
        })
    }

    /** The full-page response shape: actions[].updateChannelSwitcherPageAction... */
    private fun pageResponse(vararg items: JsonObject): JsonObject = buildJsonObject {
        put("actions", buildJsonArray {
            add(buildJsonObject {
                put("updateChannelSwitcherPageAction", buildJsonObject {
                    put("page", buildJsonObject {
                        put("channelSwitcherPageRenderer", buildJsonObject {
                            put("contents", buildJsonArray {
                                items.forEach { add(it) }
                            })
                        })
                    })
                })
            })
        })
    }

    // ---- Tests --------------------------------------------------------------

    @Test
    fun popupShapeYieldsEveryChannel() {
        // The user's account: one personal channel + two brand channels.
        val response = popupResponse(
            accountItem("accountItem", name = "Personal", handle = "@personal",
                avatarUrl = "https://img/personal.jpg", isSelected = true,
                dataSyncId = "user-123"),
            accountItem("accountItem", name = "Brand One", handle = "@brandone",
                avatarUrl = "https://img/brand1.jpg",
                pageId = "page-brand-1", dataSyncId = "user-123||brand-1"),
            accountItem("accountItem", name = "Brand Two", handle = "@brandtwo",
                avatarUrl = "https://img/brand2.jpg",
                pageId = "page-brand-2", dataSyncId = "user-123||brand-2"),
        )
        val profiles = InnertubeParser.parseAccountsList(response)
        assertEquals(3, profiles.size)
        assertEquals(listOf("Personal", "Brand One", "Brand Two"), profiles.map { it.name })
    }

    @Test
    fun pageShapeYieldsEveryChannel() {
        val response = pageResponse(
            accountItem("accountItemRenderer", name = "Personal", handle = "@personal",
                isSelected = true, dataSyncId = "user-123"),
            accountItem("accountItemRenderer", name = "Brand One", handle = "@brandone",
                pageId = "page-brand-1", dataSyncId = "user-123||brand-1"),
            accountItem("accountItemRenderer", name = "Brand Two", handle = "@brandtwo",
                pageId = "page-brand-2", dataSyncId = "user-123||brand-2"),
        )
        val profiles = InnertubeParser.parseAccountsList(response)
        assertEquals(3, profiles.size)
        assertEquals(listOf("Personal", "Brand One", "Brand Two"), profiles.map { it.name })
    }

    @Test
    fun handlesAndAvatarsAreExtracted() {
        val response = popupResponse(
            accountItem("accountItem", name = "Personal", handle = "@personal",
                avatarUrl = "https://img/personal.jpg", dataSyncId = "user-123"),
            accountItem("accountItem", name = "Brand One", handle = "@brandone",
                avatarUrl = "https://img/brand1.jpg",
                pageId = "page-brand-1", dataSyncId = "user-123||brand-1"),
        )
        val profiles = InnertubeParser.parseAccountsList(response)
        assertEquals("@personal", profiles[0].handle)
        assertEquals("https://img/personal.jpg", profiles[0].avatar)
        assertEquals("@brandone", profiles[1].handle)
        assertEquals("https://img/brand1.jpg", profiles[1].avatar)
    }

    @Test
    fun brandChannelsAreFlaggedByThePresenceOfAPageId() {
        // A delegated page id is what makes a channel a brand channel; the
        // personal channel has none.
        val response = popupResponse(
            accountItem("accountItem", name = "Personal", dataSyncId = "user-123"),
            accountItem("accountItem", name = "Brand One",
                pageId = "page-brand-1", dataSyncId = "user-123||brand-1"),
        )
        val profiles = InnertubeParser.parseAccountsList(response)
        assertFalse(profiles[0].isBrandAccount)
        assertTrue(profiles[1].isBrandAccount)
    }

    @Test
    fun pageIdAndDataSyncIdAreExtractedFromSupportedTokens() {
        val response = popupResponse(
            accountItem("accountItem", name = "Brand One",
                pageId = "page-brand-1", dataSyncId = "user-123||brand-1"),
        )
        val profile = InnertubeParser.parseAccountsList(response).first()
        assertEquals("page-brand-1", profile.pageId)
        // The delegated dataSyncId is normalised to its active half.
        assertEquals("brand-1", profile.dataSyncId)
    }

    @Test
    fun aPlainDataSyncIdIsKeptAsIs() {
        val response = popupResponse(
            accountItem("accountItem", name = "Personal", dataSyncId = "user-123"),
        )
        val profile = InnertubeParser.parseAccountsList(response).first()
        assertEquals("user-123", profile.dataSyncId)
        assertNull(profile.pageId)
    }

    @Test
    fun profileIdsAreDistinctAcrossChannels() {
        // Two brand channels must not collide on a name digest — they have
        // real page ids, so those win.
        val response = popupResponse(
            accountItem("accountItem", name = "Personal", dataSyncId = "user-123"),
            accountItem("accountItem", name = "Brand One",
                pageId = "page-brand-1", dataSyncId = "user-123||brand-1"),
            accountItem("accountItem", name = "Brand Two",
                pageId = "page-brand-2", dataSyncId = "user-123||brand-2"),
        )
        val profiles = InnertubeParser.parseAccountsList(response)
        val ids = profiles.map { it.profileId }.toSet()
        assertEquals(3, ids.size)
        assertEquals("page-brand-1", profiles[1].profileId)
        assertEquals("page-brand-2", profiles[2].profileId)
    }

    @Test
    fun authUserIsLeftNullForTheCallerToFillFromTheSession() {
        // A brand channel sits under the same Google account, so the shell's
        // own session index applies. Only a channel of a *different* signed-in
        // Google account would carry its own authUser.
        val response = popupResponse(
            accountItem("accountItem", name = "Brand One",
                pageId = "page-brand-1", dataSyncId = "user-123||brand-1"),
        )
        val profile = InnertubeParser.parseAccountsList(response).first()
        assertNull(profile.authUser)
    }

    @Test
    fun anEntryWithNoNameIsDropped() {
        val response = popupResponse(
            accountItem("accountItem", name = "", dataSyncId = "user-123"),
            accountItem("accountItem", name = "Personal", dataSyncId = "user-123"),
        )
        val profiles = InnertubeParser.parseAccountsList(response)
        assertEquals(1, profiles.size)
        assertEquals("Personal", profiles[0].name)
    }

    @Test
    fun duplicateEntriesAreCollapsedByProfileId() {
        // Both shapes can appear in one response; the same channel arriving
        // twice must not produce two profiles.
        val item = accountItem("accountItem", name = "Personal", dataSyncId = "user-123")
        val response = buildJsonObject {
            put("actions", buildJsonArray {
                add(buildJsonObject {
                    put("getMultiPageMenuAction", buildJsonObject {
                        put("menu", buildJsonObject {
                            put("multiPageMenuRenderer", buildJsonObject {
                                put("sections", buildJsonArray {
                                    add(buildJsonObject {
                                        put("accountSectionListRenderer", buildJsonObject {
                                            put("contents", buildJsonArray {
                                                add(buildJsonObject {
                                                    put("accountItemSectionRenderer", buildJsonObject {
                                                        put("contents", buildJsonArray { add(item) })
                                                    })
                                                })
                                            })
                                        })
                                    })
                                })
                            })
                        })
                    })
                })
                add(buildJsonObject {
                    put("updateChannelSwitcherPageAction", buildJsonObject {
                        put("page", buildJsonObject {
                            put("channelSwitcherPageRenderer", buildJsonObject {
                                put("contents", buildJsonArray {
                                    add(accountItem("accountItemRenderer", name = "Personal",
                                        dataSyncId = "user-123"))
                                })
                            })
                        })
                    })
                })
            })
        }
        val profiles = InnertubeParser.parseAccountsList(response)
        assertEquals(1, profiles.size)
        assertEquals("Personal", profiles[0].name)
    }

    @Test
    fun anEmptyResponseYieldsNothingRatherThanThrowing() {
        val profiles = InnertubeParser.parseAccountsList(buildJsonObject {})
        assertEquals(emptyList(), profiles)
    }

    @Test
    fun anEntryWithNoServiceEndpointStillParses() {
        // A channel the server lists without switch tokens is still a channel
        // worth showing; it just cannot be switched to by id.
        val response = buildJsonObject {
            put("actions", buildJsonArray {
                add(buildJsonObject {
                    put("getMultiPageMenuAction", buildJsonObject {
                        put("menu", buildJsonObject {
                            put("multiPageMenuRenderer", buildJsonObject {
                                put("sections", buildJsonArray {
                                    add(buildJsonObject {
                                        put("accountSectionListRenderer", buildJsonObject {
                                            put("contents", buildJsonArray {
                                                add(buildJsonObject {
                                                    put("accountItemSectionRenderer", buildJsonObject {
                                                        put("contents", buildJsonArray {
                                                            add(buildJsonObject {
                                                                put("accountItem", buildJsonObject {
                                                                    put("accountName", runs("Personal"))
                                                                })
                                                            })
                                                        })
                                                    })
                                                })
                                            })
                                        })
                                    })
                                })
                            })
                        })
                    })
                })
            })
        }
        val profiles = InnertubeParser.parseAccountsList(response)
        assertEquals(1, profiles.size)
        assertEquals("Personal", profiles[0].name)
        assertNull(profiles[0].pageId)
        assertNull(profiles[0].dataSyncId)
        assertFalse(profiles[0].isBrandAccount)
    }

    @Test
    fun theLargestAvatarThumbnailIsTaken() {
        // Same convention as every other thumbnail read in this parser: the
        // last entry is the largest.
        val item = buildJsonObject {
            put("accountItem", buildJsonObject {
                put("accountName", runs("Personal"))
                put("accountPhoto", buildJsonObject {
                    put("thumbnails", buildJsonArray {
                        add(buildJsonObject { put("url", JsonPrimitive("https://img/small.jpg")) })
                        add(buildJsonObject { put("url", JsonPrimitive("https://img/large.jpg")) })
                    })
                })
            })
        }
        val response = popupResponse(item)
        val profile = InnertubeParser.parseAccountsList(response).first()
        assertEquals("https://img/large.jpg", profile.avatar)
    }
}
