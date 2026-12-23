package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.SearchResult
import com.music.bitchord.data.settings.AppSettings
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.putJsonObject
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/**
 * Language-safe parsing: the same response shape with translated text must
 * recognise songs, videos, albums and artists exactly as the English original
 * does.
 *
 * The structural signals — `pageType` on browse endpoints, `musicVideoType` on
 * watch endpoints, linked runs in the subtitle — are language-independent, so
 * a German or Japanese response parses the same as an English one. The English
 * word lists (TYPE_WORDS, TALLY, VIDEO_WORD) are secondary: they add signal
 * when the text happens to be English and stay silent otherwise.
 *
 * Fixtures are built with `buildJsonObject` so a shape change is a compile
 * error, not a test that quietly asserts nothing. `collectRenderers` walks the
 * whole tree, so fixtures nest renderers directly rather than reproducing
 * YouTube's full page hierarchy.
 */
class LanguageSafeParsingTest {

    /** With it off, videos are left out of search by choice, whatever the language. */
    @BeforeTest
    fun videosAreListed() = AppSettings.setConvertVideoToAudio(true)

    // ---- Fixture builders ---------------------------------------------------

    private fun runs(vararg text: String): JsonObject = buildJsonObject {
        put("runs", buildJsonArray {
            text.forEach { add(buildJsonObject { put("text", JsonPrimitive(it)) }) }
        })
    }

    /** A subtitle run that links to an artist or album page. */
    private fun linkedRun(text: String, browseId: String, pageType: String): JsonObject =
        buildJsonObject {
            put("text", JsonPrimitive(text))
            putJsonObject("navigationEndpoint") {
                putJsonObject("browseEndpoint") {
                    put("browseId", JsonPrimitive(browseId))
                    putJsonObject("browseEndpointContextSupportedConfigs") {
                        putJsonObject("browseEndpointContextMusicConfig") {
                            put("pageType", JsonPrimitive(pageType))
                        }
                    }
                }
            }
        }

    private fun thumbnail(): JsonObject = buildJsonObject {
        putJsonObject("musicThumbnailRenderer") {
            putJsonObject("thumbnail") {
                put("thumbnails", buildJsonArray {
                    add(buildJsonObject {
                        put("url", JsonPrimitive("https://example.invalid/thumb.jpg"))
                        put("width", JsonPrimitive(544))
                        put("height", JsonPrimitive(544))
                    })
                })
            }
        }
    }

    private fun flexColumn(runs: List<JsonObject>): JsonObject = buildJsonObject {
        putJsonObject("musicResponsiveListItemFlexColumnRenderer") {
            put("text", buildJsonObject {
                put("runs", buildJsonArray { runs.forEach { add(it) } })
            })
        }
    }

    private fun textRun(text: String): JsonObject = buildJsonObject {
        put("text", JsonPrimitive(text))
    }

    /** The play button over a row's art, which is where YouTube states the kind of upload. */
    private fun playButton(videoId: String, type: String): JsonObject = buildJsonObject {
        putJsonObject("musicItemThumbnailOverlayRenderer") {
            putJsonObject("content") {
                putJsonObject("musicPlayButtonRenderer") {
                    putJsonObject("playNavigationEndpoint") {
                        putJsonObject("watchEndpoint") {
                            put("videoId", JsonPrimitive(videoId))
                            putJsonObject("watchEndpointMusicSupportedConfigs") {
                                putJsonObject("watchEndpointMusicConfig") {
                                    put("musicVideoType", JsonPrimitive(type))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /**
     * A `musicResponsiveListItemRenderer` track row, in the shape
     * [parseResponsiveListItem] reads: `playlistItemData.videoId`,
     * `flexColumns` for title and subtitle, `thumbnail`, and optionally
     * `musicVideoType` on the watch endpoint config.
     */
    private fun trackRow(
        videoId: String,
        title: String,
        subtitleRuns: List<JsonObject>,
        musicVideoType: String? = null,
    ): JsonObject = buildJsonObject {
        putJsonObject("musicResponsiveListItemRenderer") {
            putJsonObject("playlistItemData") {
                put("videoId", JsonPrimitive(videoId))
            }
            put("flexColumns", buildJsonArray {
                add(flexColumn(listOf(textRun(title))))
                add(flexColumn(subtitleRuns))
            })
            put("thumbnail", thumbnail())
            musicVideoType?.let { type ->
                put("overlay", playButton(videoId, type))
            }
        }
    }

    /**
     * A `musicResponsiveListItemRenderer` browse row (album, artist, playlist),
     * in the shape [parseBrowseItem] reads: `navigationEndpoint.browseEndpoint`
     * with `browseId` and `pageType`.
     */
    private fun browseRow(
        title: String,
        subtitle: String,
        browseId: String,
        pageType: String,
    ): JsonObject = buildJsonObject {
        putJsonObject("musicResponsiveListItemRenderer") {
            put("flexColumns", buildJsonArray {
                add(flexColumn(listOf(textRun(title))))
                add(flexColumn(listOf(textRun(subtitle))))
            })
            put("thumbnail", thumbnail())
            putJsonObject("navigationEndpoint") {
                putJsonObject("browseEndpoint") {
                    put("browseId", JsonPrimitive(browseId))
                    putJsonObject("browseEndpointContextSupportedConfigs") {
                        putJsonObject("browseEndpointContextMusicConfig") {
                            put("pageType", JsonPrimitive(pageType))
                        }
                    }
                }
            }
        }
    }

    /** Wraps renderers in a minimal document; `collectRenderers` finds them. */
    private fun page(vararg renderers: JsonObject): JsonObject = buildJsonObject {
        put("contents", buildJsonArray { renderers.forEach { add(it) } })
    }

    // ---- Artist credit: linked run, not English word filtering --------------

    @Test
    fun `german track row credits artist from linked run`() {
        // The artist name is in a run linking to an artist page. The pageType
        // is structural — "ARTIST" is an enum value, not translated text.
        val row = trackRow(
            videoId = "deTrack001",
            title = "Nie genug",
            subtitleRuns = listOf(
                linkedRun("Die Künstlerin", "UCdeArtist1", "MUSIC_PAGE_TYPE_ARTIST"),
                textRun(" • "),
                textRun("Das Album"),
                textRun(" • "),
                textRun("2024"),
            ),
            musicVideoType = "MUSIC_VIDEO_TYPE_ATV",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val track = results.filterIsInstance<SearchResult.Track>().firstOrNull()
        assertNotNull(track, "German track row should parse")
        assertEquals("Die Künstlerin", track!!.song.artist)
        assertEquals("UCdeArtist1", track.song.artistId)
        assertFalse(track.song.isVideo, "ATV means audio track")
    }

    @Test
    fun `japanese track row credits artist from linked run`() {
        val row = trackRow(
            videoId = "jaTrack001",
            title = "夜のドライブ",
            subtitleRuns = listOf(
                linkedRun("アーティスト名", "UCjaArtist1", "MUSIC_PAGE_TYPE_ARTIST"),
                textRun(" • "),
                textRun("アルバム"),
                textRun(" • "),
                textRun("2024"),
            ),
            musicVideoType = "MUSIC_VIDEO_TYPE_ATV",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val track = results.filterIsInstance<SearchResult.Track>().firstOrNull()
        assertNotNull(track, "Japanese track row should parse")
        assertEquals("アーティスト名", track!!.song.artist)
        assertEquals("UCjaArtist1", track.song.artistId)
        assertFalse(track.song.isVideo)
    }

    @Test
    fun `korean track row credits artist from linked run`() {
        val row = trackRow(
            videoId = "koTrack001",
            title = "밤의 드라이브",
            subtitleRuns = listOf(
                linkedRun("아티스트", "UCkoArtist1", "MUSIC_PAGE_TYPE_ARTIST"),
                textRun(" • "),
                textRun("앨범"),
            ),
            musicVideoType = "MUSIC_VIDEO_TYPE_ATV",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val track = results.filterIsInstance<SearchResult.Track>().firstOrNull()
        assertNotNull(track, "Korean track row should parse")
        assertEquals("아티스트", track!!.song.artist)
        assertFalse(track.song.isVideo)
    }

    @Test
    fun `arabic script track row credits artist from linked run`() {
        val row = trackRow(
            videoId = "arTrack001",
            title = "ليلة قيادة",
            subtitleRuns = listOf(
                linkedRun("الفنان", "UCarArtist1", "MUSIC_PAGE_TYPE_ARTIST"),
                textRun(" • "),
                textRun("الألبوم"),
            ),
            musicVideoType = "MUSIC_VIDEO_TYPE_ATV",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val track = results.filterIsInstance<SearchResult.Track>().firstOrNull()
        assertNotNull(track, "Arabic track row should parse")
        assertEquals("الفنان", track!!.song.artist)
        assertFalse(track.song.isVideo)
    }

    @Test
    fun `chinese track row credits artist from linked run`() {
        val row = trackRow(
            videoId = "zhTrack001",
            title = "夜间驾驶",
            subtitleRuns = listOf(
                linkedRun("艺术家", "UCzhArtist1", "MUSIC_PAGE_TYPE_ARTIST"),
                textRun(" • "),
                textRun("专辑"),
            ),
            musicVideoType = "MUSIC_VIDEO_TYPE_ATV",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val track = results.filterIsInstance<SearchResult.Track>().firstOrNull()
        assertNotNull(track, "Chinese track row should parse")
        assertEquals("艺术家", track!!.song.artist)
        assertFalse(track.song.isVideo)
    }

    // ---- isVideo: structural musicVideoType, not the word "views" -----------

    @Test
    fun `music video recognised by structural type in german`() {
        val row = trackRow(
            videoId = "deVideo01",
            title = "Das Video",
            subtitleRuns = listOf(
                linkedRun("Der Künstler", "UCdeArtist2", "MUSIC_PAGE_TYPE_ARTIST"),
                textRun(" • "),
                textRun("1,2 Mio. Aufrufe"),
            ),
            musicVideoType = "MUSIC_VIDEO_TYPE_OMV",
        )
        val results = InnertubeParser.parseSearchPage(page(row), includeVideos = true)
        val track = results.filterIsInstance<SearchResult.Track>().firstOrNull()
        assertNotNull(track, "German video row should parse")
        assertTrue(track!!.song.isVideo, "OMV musicVideoType means video, regardless of language")
    }

    @Test
    fun `music video recognised by structural type in japanese`() {
        val row = trackRow(
            videoId = "jaVideo01",
            title = "ビデオ",
            subtitleRuns = listOf(
                linkedRun("アーティスト", "UCjaArtist2", "MUSIC_PAGE_TYPE_ARTIST"),
                textRun(" • "),
                textRun("417万回再生"),
            ),
            musicVideoType = "MUSIC_VIDEO_TYPE_OMV",
        )
        val results = InnertubeParser.parseSearchPage(page(row), includeVideos = true)
        val track = results.filterIsInstance<SearchResult.Track>().firstOrNull()
        assertNotNull(track, "Japanese video row should parse")
        assertTrue(track!!.song.isVideo)
    }

    @Test
    fun `audio track not video in any language`() {
        // ATV = audio track. The byline has no English "views" word.
        val row = trackRow(
            videoId = "deAudio01",
            title = "Der Song",
            subtitleRuns = listOf(
                linkedRun("Die Band", "UCdeBand01", "MUSIC_PAGE_TYPE_ARTIST"),
                textRun(" • "),
                textRun("Das Album"),
                textRun(" • "),
                textRun("2024"),
            ),
            musicVideoType = "MUSIC_VIDEO_TYPE_ATV",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val track = results.filterIsInstance<SearchResult.Track>().firstOrNull()
        assertNotNull(track)
        assertFalse(track!!.song.isVideo, "ATV means audio, not video")
    }

    // ---- Browse items: pageType, not translated type words ------------------

    @Test
    fun `album recognised by pageType in german`() {
        val row = browseRow(
            title = "Das Album",
            subtitle = "Die Künstlerin",
            browseId = "MPREb_deAlbum1",
            pageType = "MUSIC_PAGE_TYPE_ALBUM",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val browse = results.filterIsInstance<SearchResult.Browse>().firstOrNull()
        assertNotNull(browse, "German album row should parse as browse item")
        assertEquals("MPREb_deAlbum1", browse!!.item.browseId)
    }

    @Test
    fun `artist recognised by pageType in japanese`() {
        val row = browseRow(
            title = "アーティスト名",
            subtitle = "",
            browseId = "UCjaArtist3",
            pageType = "MUSIC_PAGE_TYPE_ARTIST",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val browse = results.filterIsInstance<SearchResult.Browse>().firstOrNull()
        assertNotNull(browse, "Japanese artist row should parse as browse item")
        assertEquals("UCjaArtist3", browse!!.item.browseId)
    }

    @Test
    fun `playlist recognised by pageType in korean`() {
        val row = browseRow(
            title = "재생목록",
            subtitle = "",
            browseId = "VLPLkoList1",
            pageType = "MUSIC_PAGE_TYPE_PLAYLIST",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val browse = results.filterIsInstance<SearchResult.Browse>().firstOrNull()
        assertNotNull(browse, "Korean playlist row should parse as browse item")
        assertEquals("VLPLkoList1", browse!!.item.browseId)
    }

    @Test
    fun `english row still parses identically`() {
        // Control: the same structural shape with English text.
        val row = trackRow(
            videoId = "enTrack001",
            title = "Shape of You",
            subtitleRuns = listOf(
                linkedRun("Ed Sheeran", "UCenArtist1", "MUSIC_PAGE_TYPE_ARTIST"),
                textRun(" • "),
                textRun("÷"),
                textRun(" • "),
                textRun("2017"),
            ),
            musicVideoType = "MUSIC_VIDEO_TYPE_ATV",
        )
        val results = InnertubeParser.parseSearchPage(page(row))
        val track = results.filterIsInstance<SearchResult.Track>().firstOrNull()
        assertNotNull(track)
        assertEquals("Ed Sheeran", track!!.song.artist)
        assertEquals("UCenArtist1", track.song.artistId)
        assertFalse(track.song.isVideo)
    }
}
