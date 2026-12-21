package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.ShelfLayout
import com.music.bitchord.data.model.ShelfItem
import com.music.bitchord.data.model.shelfLayoutFor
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
 * Home feed parity with the Android vendor's `InnertubeParser`.
 *
 * The Apple KMP parser was dropping every shelf with "video" in its title and
 * filtering video items out of the rest, which removed Music Videos, Listen
 * together, New Music, Trending songs for you, Mixed for you, Covers and
 * remixes, Your daily discover and Forgotten favourites from the feed. These
 * fixtures pin the decisions the parser now makes: video shelves survive,
 * video cards carry `isVideo`, and every shelf carries its `layout` metadata.
 *
 * Built with `buildJsonObject` rather than written as JSON text, so a fixture
 * change is a type change and a typo is a compile error rather than a test
 * that quietly asserts nothing.
 */
class HomeFeedParityTest {

    // ---- Fixture builders ---------------------------------------------------

    private fun runs(vararg text: String): JsonObject = buildJsonObject {
        put("runs", buildJsonArray { text.forEach { add(buildJsonObject { put("text", JsonPrimitive(it)) }) } })
    }

    /** The inside of a `musicThumbnailRenderer` — one thumbnail entry. */
    private fun thumb(width: Int, height: Int): JsonObject = buildJsonObject {
        put("thumbnail", buildJsonObject {
            put("thumbnails", buildJsonArray {
                add(buildJsonObject {
                    put("url", JsonPrimitive("https://img.example.com/art.jpg"))
                    put("width", JsonPrimitive(width))
                    put("height", JsonPrimitive(height))
                })
            })
        })
    }

    /** A `musicTwoRowItemRenderer` card. */
    private fun twoRowItem(
        title: String,
        subtitle: String = "Artist",
        browseId: String? = null,
        videoId: String? = null,
        width: Int = 480,
        height: Int = 480,
        musicVideoType: String? = null,
        aspectRatio: String? = null,
    ): JsonObject = buildJsonObject {
        put("musicTwoRowItemRenderer", buildJsonObject {
            put("title", runs(title))
            put("subtitle", runs(subtitle))
            put("thumbnailRenderer", buildJsonObject {
                put("musicThumbnailRenderer", thumb(width, height))
            })
            aspectRatio?.let { put("aspectRatio", JsonPrimitive(it)) }
            put("navigationEndpoint", buildJsonObject {
                if (browseId != null) {
                    put("browseEndpoint", buildJsonObject { put("browseId", JsonPrimitive(browseId)) })
                }
                if (videoId != null) {
                    put("watchEndpoint", buildJsonObject {
                        put("videoId", JsonPrimitive(videoId))
                        if (musicVideoType != null) {
                            put("watchEndpointMusicSupportedConfigs", buildJsonObject {
                                put("watchEndpointMusicConfig", buildJsonObject {
                                    put("musicVideoType", JsonPrimitive(musicVideoType))
                                })
                            })
                        }
                    })
                }
            })
        })
    }

    /** A `musicResponsiveListItemRenderer` row. */
    private fun responsiveRow(
        title: String,
        subtitle: String = "Artist",
        videoId: String = "vid-123",
        width: Int = 480,
        height: Int = 480,
        musicVideoType: String? = null,
        rowTypeWord: String? = null,
    ): JsonObject {
        val subtitleText = if (rowTypeWord != null) "$rowTypeWord • $subtitle" else subtitle
        return buildJsonObject {
            put("musicResponsiveListItemRenderer", buildJsonObject {
                put("playlistItemData", buildJsonObject { put("videoId", JsonPrimitive(videoId)) })
                put("flexColumns", buildJsonArray {
                    add(buildJsonObject {
                        put("musicResponsiveListItemFlexColumnRenderer", buildJsonObject {
                            put("text", runs(title))
                        })
                    })
                    add(buildJsonObject {
                        put("musicResponsiveListItemFlexColumnRenderer", buildJsonObject {
                            put("text", runs(subtitleText))
                        })
                    })
                })
                put("thumbnail", buildJsonObject {
                    put("musicThumbnailRenderer", thumb(width, height))
                })
                if (musicVideoType != null) {
                    put("overlay", buildJsonObject {
                        put("musicItemThumbnailOverlayRenderer", buildJsonObject {
                            put("content", buildJsonObject {
                                put("musicPlayButtonRenderer", buildJsonObject {
                                    put("playNavigationEndpoint", buildJsonObject {
                                        put("watchEndpoint", buildJsonObject {
                                            put("videoId", JsonPrimitive(videoId))
                                            put("watchEndpointMusicSupportedConfigs", buildJsonObject {
                                                put("watchEndpointMusicConfig", buildJsonObject {
                                                    put("musicVideoType", JsonPrimitive(musicVideoType))
                                                })
                                            })
                                        })
                                    })
                                })
                            })
                        })
                    })
                }
            })
        }
    }

    /** A `musicCarouselShelfRenderer` section. */
    private fun carousel(
        title: String,
        vararg items: JsonObject,
        strapline: String = "",
        moreBrowseId: String? = null,
        moreParams: String? = null,
    ): JsonObject = buildJsonObject {
        put("musicCarouselShelfRenderer", buildJsonObject {
            put("header", buildJsonObject {
                put("musicCarouselShelfBasicHeaderRenderer", buildJsonObject {
                    put("title", runs(title))
                    if (strapline.isNotEmpty()) put("strapline", runs(strapline))
                    if (moreBrowseId != null) {
                        put("moreContentButton", buildJsonObject {
                            put("buttonRenderer", buildJsonObject {
                                put("navigationEndpoint", buildJsonObject {
                                    put("browseEndpoint", buildJsonObject {
                                        put("browseId", JsonPrimitive(moreBrowseId))
                                        moreParams?.let { put("params", JsonPrimitive(it)) }
                                    })
                                })
                            })
                        })
                    }
                })
            })
            put("contents", buildJsonArray { items.forEach { add(it) } })
        })
    }

    /** A `musicShelfRenderer` section (plain list shelf). */
    private fun plainShelf(title: String, vararg items: JsonObject): JsonObject = buildJsonObject {
        put("musicShelfRenderer", buildJsonObject {
            put("title", runs(title))
            put("contents", buildJsonArray { items.forEach { add(it) } })
        })
    }

    /** A full browse response wrapping the given sections. */
    private fun homeResponse(vararg sections: JsonObject): JsonObject = buildJsonObject {
        put("contents", buildJsonObject {
            put("singleColumnBrowseResultsRenderer", buildJsonObject {
                put("tabs", buildJsonArray {
                    add(buildJsonObject {
                        put("tabRenderer", buildJsonObject {
                            put("content", buildJsonObject {
                                put("sectionListRenderer", buildJsonObject {
                                    put("contents", buildJsonArray { sections.forEach { add(it) } })
                                })
                            })
                        })
                    })
                })
            })
        })
    }

    // ---- shelfLayoutFor -----------------------------------------------------

    @Test
    fun shelfLayoutFor_returns_cards_for_empty_items() {
        assertEquals(ShelfLayout.CARDS, shelfLayoutFor("Anything", emptyList(), fromList = false))
    }

    @Test
    fun shelfLayoutFor_returns_list_when_from_list_and_first_has_video_id() {
        val items = listOf(ShelfItem("Song", "Artist", null, videoId = "v1"))
        assertEquals(ShelfLayout.LIST, shelfLayoutFor("Quick picks", items, fromList = true))
    }

    @Test
    fun shelfLayoutFor_returns_list_for_listen_again_regardless_of_source() {
        val items = listOf(ShelfItem("Song", "Artist", null, videoId = "v1"))
        assertEquals(ShelfLayout.LIST, shelfLayoutFor("Listen again", items, fromList = false))
        assertEquals(ShelfLayout.LIST, shelfLayoutFor("listen AGAIN", items, fromList = true))
    }

    @Test
    fun shelfLayoutFor_returns_video_when_majority_are_videos() {
        val items = listOf(
            ShelfItem("Video 1", "Artist", null, videoId = "v1", isVideo = true),
            ShelfItem("Video 2", "Artist", null, videoId = "v2", isVideo = true),
            ShelfItem("Song", "Artist", null, videoId = "v3", isVideo = false),
        )
        assertEquals(ShelfLayout.VIDEO, shelfLayoutFor("Mixed", items, fromList = false))
    }

    @Test
    fun shelfLayoutFor_returns_cards_when_videos_are_not_the_majority() {
        val items = listOf(
            ShelfItem("Video", "Artist", null, videoId = "v1", isVideo = true),
            ShelfItem("Song 1", "Artist", null, videoId = "v2"),
            ShelfItem("Song 2", "Artist", null, videoId = "v3"),
        )
        assertEquals(ShelfLayout.CARDS, shelfLayoutFor("Mixed", items, fromList = false))
    }

    @Test
    fun shelfLayoutFor_returns_cards_for_browse_only_items() {
        val items = listOf(ShelfItem("Album", "Artist", null, browseId = "MPRE-123"))
        assertEquals(ShelfLayout.CARDS, shelfLayoutFor("Albums", items, fromList = false))
    }

    // ---- parseTwoRowItem: isVideo detection ----------------------------------

    @Test
    fun two_row_item_with_widescreen_art_and_video_id_is_marked_as_video() {
        // A music-video upload: no browse target, widescreen art.
        val response = homeResponse(
            carousel("Music Videos", twoRowItem("Official Video", videoId = "v1", width = 480, height = 270)),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        val item = shelves[0].items[0]
        assertTrue(item.isVideo)
        assertEquals("v1", item.videoId)
        assertNull(item.browseId)
    }

    @Test
    fun two_row_item_with_square_art_and_video_id_is_not_a_video() {
        // A catalogue track: square cover art.
        val response = homeResponse(
            carousel("Quick picks", twoRowItem("Song Title", videoId = "v1", width = 480, height = 480)),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertFalse(shelves[0].items[0].isVideo)
    }

    @Test
    fun two_row_item_with_atv_music_video_type_is_not_a_video() {
        // YouTube says this is a catalogue track (ATV), even with widescreen art.
        val response = homeResponse(
            carousel("Quick picks", twoRowItem(
                "Song Title", videoId = "v1", width = 480, height = 270,
                musicVideoType = "MUSIC_VIDEO_TYPE_ATV",
            )),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertFalse(shelves[0].items[0].isVideo)
    }

    @Test
    fun two_row_item_with_omv_music_video_type_is_a_video() {
        // YouTube says this is an official music video (OMV), even with square art.
        val response = homeResponse(
            carousel("Music Videos", twoRowItem(
                "Official Video", videoId = "v1", width = 480, height = 480,
                musicVideoType = "MUSIC_VIDEO_TYPE_OMV",
            )),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertTrue(shelves[0].items[0].isVideo)
    }

    @Test
    fun two_row_item_with_ugc_music_video_type_is_a_video() {
        val response = homeResponse(
            carousel("Music Videos", twoRowItem(
                "Fan Upload", videoId = "v1", width = 480, height = 480,
                musicVideoType = "MUSIC_VIDEO_TYPE_UGC",
            )),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertTrue(shelves[0].items[0].isVideo)
    }

    @Test
    fun two_row_item_with_16_9_aspect_ratio_is_a_video() {
        val response = homeResponse(
            carousel("Music Videos", twoRowItem(
                "Official Video", videoId = "v1", width = 480, height = 480,
                aspectRatio = "MUSIC_TWO_ROW_ITEM_THUMBNAIL_ASPECT_RATIO_16_9",
            )),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertTrue(shelves[0].items[0].isVideo)
    }

    // ---- parseTwoRowItem: browseId prefix exemptions -------------------------

    @Test
    fun two_row_item_with_vl_browse_id_and_video_word_is_kept() {
        // A playlist card billed as a video playlist is not a dead-end.
        val response = homeResponse(
            carousel("Playlists", twoRowItem(
                "Daily Top Music Videos", browseId = "VLPL123", width = 480, height = 480,
            )),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals(1, shelves[0].items.size)
        assertEquals("VLPL123", shelves[0].items[0].browseId)
    }

    @Test
    fun two_row_item_with_pl_browse_id_and_video_word_is_kept() {
        val response = homeResponse(
            carousel("Playlists", twoRowItem(
                "Music Videos", browseId = "PL123", width = 480, height = 480,
            )),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals("PL123", shelves[0].items[0].browseId)
    }

    @Test
    fun two_row_item_with_mpre_browse_id_and_video_word_is_kept() {
        val response = homeResponse(
            carousel("Albums", twoRowItem(
                "Video Album", browseId = "MPREb_123", width = 480, height = 480,
            )),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals("MPREb_123", shelves[0].items[0].browseId)
    }

    @Test
    fun two_row_item_with_uc_browse_id_and_video_word_is_kept() {
        val response = homeResponse(
            carousel("Artists", twoRowItem(
                "Video Artist", browseId = "UC123", width = 480, height = 480,
            )),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals("UC123", shelves[0].items[0].browseId)
    }

    @Test
    fun two_row_item_with_unknown_browse_id_and_video_word_is_dropped() {
        // A non-browsable page billed as a video compilation is a dead-end.
        // The card is dropped; a shelf with a surviving card keeps the rest.
        val response = homeResponse(
            carousel("Compilations",
                twoRowItem("Daily Top Music Videos", browseId = "FEmusic_videos", width = 480, height = 480),
                twoRowItem("Valid Album", browseId = "MPREb_valid", width = 480, height = 480),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals(1, shelves[0].items.size)
        assertEquals("MPREb_valid", shelves[0].items[0].browseId)
    }

    // ---- carouselShelf: video shelves are kept -------------------------------

    @Test
    fun carousel_with_video_in_title_is_not_dropped() {
        // "Music Videos" was previously dropped outright.
        val response = homeResponse(
            carousel("Music Videos",
                twoRowItem("Video 1", videoId = "v1", width = 480, height = 270),
                twoRowItem("Video 2", videoId = "v2", width = 480, height = 270),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals("Music Videos", shelves[0].title)
        assertEquals(2, shelves[0].items.size)
    }

    @Test
    fun carousel_with_video_in_title_keeps_only_playable_items() {
        // Video compilations (browseId-only cards) are dropped from video shelves;
        // playable videos are kept.
        val response = homeResponse(
            carousel("Recommended music videos",
                twoRowItem("Playable Video", videoId = "v1", width = 480, height = 270),
                twoRowItem("Compilation", browseId = "FEmusic_compilation", width = 480, height = 480),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        // Only the playable video survives; the compilation card is filtered.
        assertTrue(shelves[0].items.all { it.videoId != null })
    }

    @Test
    fun carousel_with_mixed_content_keeps_all_items() {
        // A non-video shelf keeps both browse cards and track cards.
        val response = homeResponse(
            carousel("Mixed for you",
                twoRowItem("My Supermix", browseId = "VLPLmix1", width = 480, height = 480),
                twoRowItem("Discover Mix", browseId = "VLPLmix2", width = 480, height = 480),
                twoRowItem("Song", videoId = "v1", width = 480, height = 480),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals(3, shelves[0].items.size)
    }

    // ---- carouselShelf: layout metadata ---------------------------------------

    @Test
    fun carousel_with_majority_videos_gets_video_layout() {
        val response = homeResponse(
            carousel("Music Videos",
                twoRowItem("Video 1", videoId = "v1", width = 480, height = 270),
                twoRowItem("Video 2", videoId = "v2", width = 480, height = 270),
                twoRowItem("Song", videoId = "v3", width = 480, height = 480),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(ShelfLayout.VIDEO, shelves[0].layout)
    }

    @Test
    fun carousel_with_square_cards_gets_cards_layout() {
        val response = homeResponse(
            carousel("New Music",
                twoRowItem("Album 1", browseId = "MPREb_1", width = 480, height = 480),
                twoRowItem("Album 2", browseId = "MPREb_2", width = 480, height = 480),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(ShelfLayout.CARDS, shelves[0].layout)
    }

    @Test
    fun carousel_with_responsive_rows_gets_list_layout() {
        // When the carousel's contents are responsive list rows (not two-row
        // cards), the shelf is a list.
        val response = homeResponse(
            carousel("Trending songs for you",
                responsiveRow("Song 1", videoId = "v1"),
                responsiveRow("Song 2", videoId = "v2"),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals(ShelfLayout.LIST, shelves[0].layout)
    }

    @Test
    fun carousel_listen_again_gets_list_layout() {
        val response = homeResponse(
            carousel("Listen again",
                twoRowItem("Song 1", videoId = "v1", width = 480, height = 480),
                twoRowItem("Song 2", videoId = "v2", width = 480, height = 480),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(ShelfLayout.LIST, shelves[0].layout)
    }

    // ---- carouselShelf: moreBrowseId / moreParams -----------------------------

    @Test
    fun carousel_extracts_more_browse_id_and_params() {
        val response = homeResponse(
            carousel("Mixed for you",
                moreBrowseId = "FEmusic_mixed_for_you",
                moreParams = "ggMIEg",
                items = arrayOf(
                    twoRowItem("My Supermix", browseId = "VLPLmix1", width = 480, height = 480),
                ),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals("FEmusic_mixed_for_you", shelves[0].moreBrowseId)
        assertEquals("ggMIEg", shelves[0].moreParams)
    }

    @Test
    fun carousel_without_more_button_has_null_more_fields() {
        val response = homeResponse(
            carousel("Quick picks",
                twoRowItem("Song", videoId = "v1", width = 480, height = 480),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertNull(shelves[0].moreBrowseId)
        assertNull(shelves[0].moreParams)
    }

    // ---- carouselShelf: strapline ---------------------------------------------

    @Test
    fun carousel_keeps_strapline_as_subtitle() {
        val response = homeResponse(
            carousel("Your daily discover",
                twoRowItem("Song", videoId = "v1", width = 480, height = 480),
                strapline = "New music picked for you",
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals("New music picked for you", shelves[0].subtitle)
    }

    // ---- plainShelf: video content is kept ------------------------------------

    @Test
    fun plain_shelf_with_video_in_title_is_not_dropped() {
        val response = homeResponse(
            plainShelf("Music Videos",
                responsiveRow("Video 1", videoId = "v1", width = 480, height = 270),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals("Music Videos", shelves[0].title)
    }

    @Test
    fun plain_shelf_keeps_video_items_with_is_video_flag() {
        val response = homeResponse(
            plainShelf("Covers and remixes",
                responsiveRow("Cover Song", videoId = "v1", width = 480, height = 270),
                responsiveRow("Original", videoId = "v2", width = 480, height = 480),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals(2, shelves[0].items.size)
        assertTrue(shelves[0].items[0].isVideo)
        assertFalse(shelves[0].items[1].isVideo)
    }

    @Test
    fun plain_shelf_gets_list_layout() {
        // Plain shelves are always list-shaped: their contents are rows.
        val response = homeResponse(
            plainShelf("Forgotten favourites",
                responsiveRow("Song 1", videoId = "v1"),
                responsiveRow("Song 2", videoId = "v2"),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals(ShelfLayout.LIST, shelves[0].layout)
    }

    // ---- parseResponsiveListItem: musicVideoType-based isVideo -----------------

    @Test
    fun responsive_row_with_atv_type_is_not_video_even_with_widescreen_art() {
        val response = homeResponse(
            carousel("Quick picks",
                responsiveRow("Song", videoId = "v1", width = 480, height = 270,
                    musicVideoType = "MUSIC_VIDEO_TYPE_ATV"),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertFalse(shelves[0].items[0].isVideo)
    }

    @Test
    fun responsive_row_with_omv_type_is_video_even_with_square_art() {
        val response = homeResponse(
            carousel("Music Videos",
                responsiveRow("Official Video", videoId = "v1", width = 480, height = 480,
                    musicVideoType = "MUSIC_VIDEO_TYPE_OMV"),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertTrue(shelves[0].items[0].isVideo)
    }

    @Test
    fun responsive_row_with_video_row_type_word_is_video() {
        val response = homeResponse(
            carousel("Trending songs for you",
                responsiveRow("Song", videoId = "v1", width = 480, height = 480,
                    rowTypeWord = "Video"),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertTrue(shelves[0].items[0].isVideo)
    }

    // ---- Missing shelves: the full parity scenario -----------------------------

    @Test
    fun all_previously_missing_shelves_are_now_present() {
        // These are the shelves the Apple KMP parser was dropping. Each one
        // must survive parsing with its items and layout metadata intact.
        val response = homeResponse(
            carousel("Music Videos",
                twoRowItem("Video 1", videoId = "v1", width = 480, height = 270),
            ),
            carousel("Listen together",
                twoRowItem("Party Mix", browseId = "VLPLparty", width = 480, height = 480),
            ),
            carousel("New Music",
                twoRowItem("Album 1", browseId = "MPREb_1", width = 480, height = 480),
            ),
            carousel("Trending songs for you",
                responsiveRow("Song 1", videoId = "v1"),
                responsiveRow("Song 2", videoId = "v2"),
            ),
            carousel("Mixed for you",
                twoRowItem("My Supermix", browseId = "VLPLmix1", width = 480, height = 480),
            ),
            carousel("Covers and remixes",
                twoRowItem("Cover 1", videoId = "v1", width = 480, height = 480),
            ),
            carousel("Your daily discover",
                twoRowItem("Song 1", videoId = "v1", width = 480, height = 480),
            ),
            plainShelf("Forgotten favourites",
                responsiveRow("Old Song", videoId = "v1"),
            ),
        )
        val shelves = InnertubeParser.parseHome(response)
        val titles = shelves.map { it.title }
        assertEquals(8, shelves.size)
        assertTrue("Music Videos" in titles)
        assertTrue("Listen together" in titles)
        assertTrue("New Music" in titles)
        assertTrue("Trending songs for you" in titles)
        assertTrue("Mixed for you" in titles)
        assertTrue("Covers and remixes" in titles)
        assertTrue("Your daily discover" in titles)
        assertTrue("Forgotten favourites" in titles)
        // Every shelf carries a layout.
        shelves.forEach { shelf ->
            assertNotNull(shelf.layout, "Shelf '${shelf.title}' has no layout")
        }
    }

    @Test
    fun shelves_keep_the_order_the_server_sent_them_in() {
        val response = homeResponse(
            carousel("First shelf", twoRowItem("A", browseId = "MPREb_1", width = 480, height = 480)),
            carousel("Second shelf", twoRowItem("B", browseId = "MPREb_2", width = 480, height = 480)),
            plainShelf("Third shelf", responsiveRow("C", videoId = "v1")),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(listOf("First shelf", "Second shelf", "Third shelf"), shelves.map { it.title })
    }

    @Test
    fun blank_titled_shelf_falls_back_to_for_you() {
        val response = homeResponse(
            carousel("", twoRowItem("Song", videoId = "v1", width = 480, height = 480)),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals("For you", shelves[0].title)
    }

    @Test
    fun empty_shelf_is_dropped() {
        val response = homeResponse(
            carousel("Empty shelf"),
            carousel("Has items", twoRowItem("Song", videoId = "v1", width = 480, height = 480)),
        )
        val shelves = InnertubeParser.parseHome(response)
        assertEquals(1, shelves.size)
        assertEquals("Has items", shelves[0].title)
    }
}
