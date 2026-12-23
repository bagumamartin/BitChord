package com.music.bitchord.data.innertube

import com.music.bitchord.data.auth.YouTubeProfile
import com.music.bitchord.data.auth.profileIdOf
import com.music.bitchord.data.model.Account
import com.music.bitchord.data.model.ArtistSubscriptionState
import com.music.bitchord.data.model.BrowseItem
import com.music.bitchord.data.model.BrowseType
import com.music.bitchord.data.model.HomeChip
import com.music.bitchord.data.model.HomeShelf
import com.music.bitchord.data.model.LibraryState
import com.music.bitchord.data.model.LikeStatus
import com.music.bitchord.data.model.MoodGenre
import com.music.bitchord.data.model.MoodGenreSection
import com.music.bitchord.data.model.RecapBadge
import com.music.bitchord.data.model.RecapEntry
import com.music.bitchord.data.model.RecapPage
import com.music.bitchord.data.model.SearchFilter
import com.music.bitchord.data.model.SearchResult
import com.music.bitchord.data.model.ShelfItem
import com.music.bitchord.data.model.Song
import com.music.bitchord.data.model.SongMenu
import com.music.bitchord.data.model.UserPlaylist
import com.music.bitchord.data.model.shelfLayoutFor
import com.music.bitchord.data.settings.AppSettings
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.booleanOrNull

/**
 * Port of upstream `data/innertube/InnertubeParser.kt` — the search subset.
 * Search results are heterogeneous: songs carry a videoId, albums/artists/
 * playlists carry a browseId plus a page type, both arriving as
 * `musicResponsiveListItemRenderer`, so each row is classified on the way out.
 */
object InnertubeParser {

    fun parseSearchSongs(response: JsonObject): List<Song> =
        parseSearch(response).filterIsInstance<SearchResult.Track>().map { it.song }

    /**
     * A whole search page: the promoted card first, then the ordinary rows.
     *
     * Split from [parseSearch] because only the unfiltered "All" tab has a card,
     * and because the card has to be read *before* the rows rather than picked out
     * of them — its song is often absent from the list entirely, and when it is
     * present it is the same object the walk below will find, so it has to be
     * claimed first or it appears twice.
     *
     * @param includeVideos whether this is the Videos tab. The mixed page is
     *   music-only, and a music-video upload belongs exclusively to Videos — so
     *   the card is not even read there, rather than read and then filtered.
     */
    fun parseSearchPage(
        response: JsonObject,
        includeVideos: Boolean = false,
    ): List<SearchResult> {
        val topResults: List<SearchResult> = if (includeVideos) emptyList() else {
            collectRenderers(response, "musicCardShelfRenderer").mapNotNull { card ->
                parseCardShelfSong(card)?.let { SearchResult.TopTrack(it) }
                    ?: parseCardShelfBrowse(card)?.let { SearchResult.Browse(it) }
            }
        }
        val rows = collectRenderers(response, "musicResponsiveListItemRenderer")
        val cardCredits: List<Pair<JsonObject, Credits>> = if (includeVideos) emptyList() else {
            collectRenderers(response, "musicCardShelfRenderer").flatMap { card ->
                val credit = cardShelfCredit(card) ?: return@flatMap emptyList()
                collectRenderers(card, "musicResponsiveListItemRenderer").map { it to credit }
            }
        }
        val seen = HashSet<String>()
        return buildList {
            topResults.forEach { result ->
                when (result) {
                    is SearchResult.TopTrack ->
                        if (!result.song.isVideo && seen.add("v:${result.song.videoId}")) {
                            add(result)
                        }
                    is SearchResult.Browse ->
                        if (seen.add("b:${result.item.browseId}")) add(result)
                    is SearchResult.Track -> Unit
                }
            }
            rows.forEach { renderer ->
                val browse = parseBrowseItem(renderer)
                if (browse != null) {
                    if (seen.add("b:${browse.browseId}")) add(SearchResult.Browse(browse))
                } else {
                    val fallback = cardCredits.firstOrNull { it.first === renderer }?.second
                    parseResponsiveListItem(renderer, fallback ?: Credits())?.let { song ->
                        if (song.isVideo && !AppSettings.convertVideoToAudio.value) return@let
                        if (song.isVideo == includeVideos && seen.add("v:${song.videoId}")) {
                            add(SearchResult.Track(song))
                        }
                    }
                }
            }
        }
    }

    fun parseSearch(response: JsonObject): List<SearchResult> =
        parseSearchPage(response)

    fun parseSearchSuggestions(response: JsonObject): List<String> =
        collectRenderers(response, "searchSuggestionRenderer")
            .mapNotNull { renderer ->
                val query = renderer.o("navigationEndpoint").o("searchEndpoint").s("query")
                    ?: renderer.o("suggestion").runs()
                query.takeIf { it.isNotBlank() }
            }
            .distinct()

    /** Depth-first collection of a named renderer, preserving document order. */
    private fun collectRenderers(root: JsonElement, name: String): List<JsonObject> {
        val out = mutableListOf<JsonObject>()
        fun walk(node: JsonElement) {
            when (node) {
                is JsonObject -> {
                    (node[name] as? JsonObject)?.let(out::add)
                    node.values.forEach(::walk)
                }
                is JsonArray -> node.forEach(::walk)
                else -> Unit
            }
        }
        walk(root)
        return out
    }

    private fun parseBrowseItem(renderer: JsonObject): BrowseItem? {
        val endpoint = renderer.o("navigationEndpoint").o("browseEndpoint") ?: return null
        val browseId = endpoint.s("browseId") ?: return null
        val pageType = endpoint.o("browseEndpointContextSupportedConfigs")
            .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()

        val columns = renderer.a("flexColumns").orEmpty()
        val title = columns.getOrNull(0)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").runs()
        if (title.isBlank()) return null
        val subtitle = columns.getOrNull(1)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").runs()
        if (PageWords.mentionsVideo(title) || PageWords.mentionsVideo(subtitle)) return null

        return BrowseItem(
            browseId = browseId,
            title = title,
            subtitle = subtitle,
            thumbnailUrl = renderer.o("thumbnail").o("musicThumbnailRenderer")
                .o("thumbnail").a("thumbnails").best(),
            type = when {
                "ALBUM" in pageType -> BrowseType.ALBUM
                "ARTIST" in pageType -> BrowseType.ARTIST
                "PLAYLIST" in pageType -> BrowseType.PLAYLIST
                else -> BrowseType.OTHER
            },
        )
    }

    /**
     * One track row. [fallback] is what the page it came from is billed to —
     * see [pageCredit] — and is used only where the row itself says nothing.
     */
    private fun parseResponsiveListItem(
        renderer: JsonObject?,
        fallback: Credits = Credits(),
    ): Song? {
        if (renderer == null) return null
        val videoId = renderer.o("playlistItemData").s("videoId")
            ?: renderer.o("overlay")
                .o("musicItemThumbnailOverlayRenderer").o("content")
                .o("musicPlayButtonRenderer").o("playNavigationEndpoint")
                .o("watchEndpoint").s("videoId")
            ?: return null

        val columns = renderer.a("flexColumns").orEmpty()
        val title = columns.getOrNull(0)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").runs()
        if (title.isBlank()) return null

        val subtitleRuns = columns.getOrNull(1)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").a("runs").orEmpty()
        val subtitle = subtitleRuns.joinToString("") { it.s("text").orEmpty() }
        val parts = subtitle.split(" • ").filter { it.isNotBlank() }
        val duration = parts.lastOrNull()?.takeIf { it.matches(DURATION) }
            ?: renderer.a("fixedColumns").orEmpty().firstNotNullOfOrNull { column ->
                column.o("musicResponsiveListItemFixedColumnRenderer")
                    .o("text").runs().takeIf { it.matches(DURATION) }
            }
        val rowType = parts.firstOrNull()?.let(PageWords::kind)
        // A track row on an album lists its play count where a search row
        // lists the artist, so a segment that reads as a tally is no credit.
        val artist = creditIn(parts)

        // The artist/album names in the subtitle carry browse endpoints; pull
        // them out so rows know where their pages are.
        val credits = creditsOf(
            columns.flatMap {
                it.o("musicResponsiveListItemFlexColumnRenderer").o("text").a("runs").orEmpty()
            },
        )
        val creditedArtists = artistNamesFromRuns(subtitleRuns)

        val thumbnails = renderer.o("thumbnail").o("musicThumbnailRenderer")
            .o("thumbnail").a("thumbnails")
        // The row type word is the clean signal when present ("All" tab).
        // YouTube also states the kind on the play endpoint, and that is
        // the one to trust over art: a music video can carry a square
        // thumbnail, while a catalogue track can carry a widescreen one.
        // Art is only the fallback for a row that says neither.
        val videoType = renderer.musicVideoType().asVideoOrNull()

        return Song(
            videoId = videoId,
            title = title,
            // The run that links to an artist page is the authoritative
            // credit; the "All" tab often lists only "Song • 4:30" otherwise,
            // and an album's own rows carry no credit at all — the release is
            // billed once, in the header the row hangs under.
            artist = creditedArtists
                ?: credits.artistName?.takeIf { it.isNotBlank() }
                ?: artist
                ?: fallback.artistName
                ?: "Unknown artist",
            thumbnailUrl = thumbnails.best(),
            durationText = duration,
            artistId = credits.artistId ?: fallback.artistId,
            albumId = credits.albumId ?: fallback.albumId,
            albumName = credits.albumName ?: fallback.albumName,
            // Only playlist rows carry one — absent on an album or search hit.
            setVideoId = renderer.o("playlistItemData").s("playlistSetVideoId"),
            isVideo = rowType == "video" || (videoType ?: thumbnails.isNotSquare()),
            isExplicit = renderer.hasExplicitBadge(),
            // The "Remove from history" feedback token on a history row's menu.
            feedbackToken = extractFeedbackToken(renderer),
        )
    }

    /**
     * The "Remove from history" feedback token on a history row's menu, or
     * null. Only accepts items with icon type REMOVE_FROM_HISTORY or DELETE.
     * Port of upstream's `extractFeedbackToken`.
     */
    private fun extractFeedbackToken(renderer: JsonObject): String? {
        val items = renderer.o("menu")?.o("menuRenderer")?.a("items") ?: return null

        for (item in items) {
            val rendererKey = (item as? JsonObject)?.keys?.firstOrNull() ?: continue
            // Skip toggle items (like, dislike, library add/remove, etc.)
            if (rendererKey == "toggleMenuServiceItemRenderer") continue

            val service = item.o("menuServiceItemRenderer") ?: continue

            // Check icon type — accept both the old DELETE and the current REMOVE_FROM_HISTORY.
            val iconType = service.o("icon")?.s("iconType")
                ?: service.o("defaultIcon")?.s("iconType")
            if (iconType != "DELETE" && iconType != "REMOVE_FROM_HISTORY") continue

            // Find the token at any depth inside this item's subtree.
            return findFeedbackTokenInSubtree(service)
        }

        return null
    }

    /**
     * Search [root]'s subtree for a `feedbackEndpoint.feedbackToken` string
     * at any depth. JSON trees have no cycles, so unbounded recursion is safe.
     */
    private fun findFeedbackTokenInSubtree(root: JsonElement?): String? {
        if (root == null) return null
        if (root is JsonObject) {
            val fe = root["feedbackEndpoint"] as? JsonObject ?: let {
                for (value in root.values) {
                    findFeedbackTokenInSubtree(value)?.let { return it }
                }
                return null
            }
            val token = fe["feedbackToken"] as? JsonPrimitive ?: return null
            return token.contentOrNull?.takeIf { it.isNotBlank() }
        }
        if (root is JsonArray) {
            for (element in root) {
                findFeedbackTokenInSubtree(element)?.let { return it }
            }
        }
        return null
    }

    /** The artist / album pages a run list links out to, and their names. */
    internal data class Credits(
        val artistId: String? = null,
        val artistName: String? = null,
        val albumId: String? = null,
        val albumName: String? = null,
    )

    private fun creditsOf(runs: List<JsonElement>): Credits {
        var credits = Credits()
        runs.forEach { run ->
            val browse = run.o("navigationEndpoint").o("browseEndpoint")
            val id = browse.s("browseId") ?: return@forEach
            val pageType = browse.o("browseEndpointContextSupportedConfigs")
                .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()
            credits = when {
                "ARTIST" in pageType && credits.artistId == null ->
                    credits.copy(artistId = id, artistName = run.s("text"))
                "ALBUM" in pageType && credits.albumId == null ->
                    credits.copy(albumId = id, albumName = run.s("text"))
                else -> credits
            }
        }
        return credits
    }

    /**
     * Who a release page is billed to, off its own header. An album or single
     * doesn't repeat the credit on every track — it says "Single • Artist"
     * once at the top and then lists bare titles, so every row read on its
     * own comes back as "Unknown artist". Only releases, never playlists: a
     * playlist's header names whoever put it together, which is not what its
     * tracks are by.
     */
    private fun pageCredit(root: JsonElement): Credits {
        val header = HEADER_RENDERERS.firstNotNullOfOrNull {
            collectRenderers(root, it).firstOrNull()
        } ?: return Credits()
        // The current header hangs the artist off a strapline above the
        // title; the older one packs it into the subtitle,
        // "Album • Artist • 2024". Split per line, not across them.
        val lines = HEADER_CREDIT_LINES.map { header.o(it).a("runs").orEmpty() }
        val parts = lines.flatMap { line ->
            line.joinToString("") { it.s("text").orEmpty() }.split(" • ").map(String::trim)
        }
        if (parts.none(PageWords::isRelease)) return Credits()

        val credits = creditsOf(lines.flatten())
        if (credits.artistName?.isNotBlank() == true) return credits
        // An artist YouTube has no page for is named in the same line
        // without a link to follow, leaving the name as the only lead.
        val name = parts.firstOrNull {
            it.isNotBlank() && PageWords.kind(it) == null && !PageWords.isTally(it) &&
                !PageWords.isYear(it) && !it.matches(DURATION)
        }
        return credits.copy(artistName = name)
    }

    // ---- Home feed ----------------------------------------------------------

    /**
     * Shelves off a browse page (Home, Explore, charts, new releases all
     * arrive through `browse`). Upstream's `parseHome` verbatim.
     */
    fun parseHomeChips(response: JsonObject): List<HomeChip> {
        val contents = response.o("contents")
        val two = contents.o("twoColumnBrowseResultsRenderer")
        val sections = sequenceOf(
            contents.o("singleColumnBrowseResultsRenderer").a("tabs")?.firstOrNull()
                .o("tabRenderer").o("content").o("sectionListRenderer"),
            two.o("primaryContents").o("sectionListRenderer"),
            two.a("tabs")?.firstOrNull().o("tabRenderer").o("content").o("sectionListRenderer"),
            two.o("secondaryContents").o("sectionListRenderer"),
        )
        return sections.flatMap { it.o("header").o("chipCloudRenderer").a("chips").orEmpty() }
            .mapNotNull { chip ->
                val renderer = chip.o("chipCloudChipRenderer") ?: return@mapNotNull null
                val endpoint = renderer.o("navigationEndpoint").o("browseEndpoint") ?: return@mapNotNull null
                if (endpoint.s("browseId") != "FEmusic_home") return@mapNotNull null
                val params = endpoint.s("params")?.takeIf { it.isNotBlank() } ?: return@mapNotNull null
                val title = renderer.o("text").runs().trim().takeIf { it.isNotEmpty() } ?: return@mapNotNull null
                HomeChip(title, params)
            }
            .distinctBy { it.title }
            .distinctBy { it.params }
            .toList()
    }

    fun parseHome(response: JsonObject): List<HomeShelf> {
        val sections = homeSectionContents(response)
        val fromColumn = sections.mapNotNull { section ->
            section.o("musicCarouselShelfRenderer")?.let(::carouselShelf)
                ?: section.o("musicShelfRenderer")?.let(::plainShelf)
        }
        if (fromColumn.isNotEmpty()) return fromColumn
        // Signed-in WEB_REMIX often serves twoColumnBrowseResultsRenderer;
        // walk the tree the same way continuations do.
        return parseHomeContinuation(response)
    }

    /** Show all can return a grid, responsive rows, or continuation actions.
     * Keep browse cards and playable cards in their original order. */
    fun collectionItems(root: JsonElement): List<ShelfItem> {
        val cards = linkedMapOf<String, ShelfItem>()
        fun walk(node: JsonElement) {
            when (node) {
                is JsonArray -> node.forEach(::walk)
                is JsonObject -> {
                    val two = node.o("musicTwoRowItemRenderer")
                    val row = node.o("musicResponsiveListItemRenderer")
                    val item = when {
                        two != null -> parseTwoRowItem(two)
                        row != null -> parseResponsiveListItem(row)?.let {
                            ShelfItem(it.title, it.artist, it.thumbnailUrl, it.videoId, null, it.isExplicit, it.isVideo)
                        } ?: parseArtistRow(row) ?: parseBrowseItem(row)?.let {
                            ShelfItem(it.title, it.subtitle, it.thumbnailUrl, null, it.browseId)
                        }
                        else -> {
                            node.values.forEach(::walk)
                            return
                        }
                    } ?: return
                    val key = item.videoId ?: item.browseId ?: return
                    if (key.isNotBlank()) cards.getOrPut(key) { item }
                }
                else -> Unit
            }
        }
        walk(root)
        return cards.values.toList()
    }

    private fun homeSectionContents(response: JsonObject): List<JsonElement> {
        val contents = response.o("contents")
        contents.o("singleColumnBrowseResultsRenderer")
            .a("tabs")?.firstOrNull()
            .o("tabRenderer").o("content").o("sectionListRenderer").a("contents")
            ?.takeIf { it.isNotEmpty() }
            ?.let { return it }
        val two = contents.o("twoColumnBrowseResultsRenderer")
        sequenceOf(
            two.o("primaryContents").o("sectionListRenderer").a("contents"),
            two.o("secondaryContents").o("sectionListRenderer").a("contents"),
            two.a("tabs")?.firstOrNull()
                .o("tabRenderer").o("content").o("sectionListRenderer").a("contents"),
        ).firstOrNull { !it.isNullOrEmpty() }?.let { return it }
        return emptyList()
    }

    /**
     * More Home shelves off a continuation (or a two-column first page).
     * Walks carousel/plain shelves wherever they land.
     */
    fun parseHomeContinuation(root: JsonElement): List<HomeShelf> {
        val out = mutableListOf<HomeShelf>()
        fun walk(node: JsonElement) {
            when (node) {
                is JsonObject -> {
                    (node["musicCarouselShelfRenderer"] as? JsonObject)
                        ?.let(::carouselShelf)?.let(out::add)
                    (node["musicShelfRenderer"] as? JsonObject)
                        ?.let(::plainShelf)?.let(out::add)
                    node.values.forEach(::walk)
                }
                is JsonArray -> node.forEach(::walk)
                else -> Unit
            }
        }
        walk(root)
        return out
    }

    /**
     * The listener's own Recaps page (`FErecap_landing` on www.youtube.com).
     *
     * The page carries three groups, told apart by structure and artwork
     * address rather than by words — every text on it is in the listener's
     * language:
     *
     *  - a `horizontalShelfViewModel` of `lockupViewModel`s whose artwork is
     *    served from `gstatic.com/music/listening_review/`: the listener's own
     *    Recaps (the year, the seasons, past years);
     *  - a `horizontalShelfViewModel` of `trophyViewModel`s: the monthly
     *    "Top Listener" badges;
     *  - a `gridShelfViewModel` of `lockupViewModel`s with artwork on ytimg:
     *    the public playlists YouTube puts beside them.
     *
     * A listener with nothing gets a page without the first group, and the
     * result is simply empty. YouTube's order is kept; duplicates are dropped
     * by browse id.
     */
    fun parseRecap(response: JsonObject): RecapPage {
        val recaps = mutableListOf<RecapEntry>()
        val badges = mutableListOf<RecapBadge>()
        val popular = mutableListOf<ShelfItem>()

        fun walk(node: JsonElement) {
            when (node) {
                is JsonObject -> {
                    node.o("horizontalShelfViewModel")?.a("items")?.forEach { item ->
                        item.o("lockupViewModel")?.let { lockup ->
                            recapEntry(lockup)?.let(recaps::add)
                        }
                        item.o("trophyViewModel")?.let { trophy ->
                            recapBadge(trophy)?.let(badges::add)
                        }
                    }
                    node.o("gridShelfViewModel")?.a("contents")?.forEach { item ->
                        item.o("lockupViewModel")?.let { lockup ->
                            popularItem(lockup)?.let(popular::add)
                        }
                    }
                    node.values.forEach(::walk)
                }
                is JsonArray -> node.forEach(::walk)
                else -> Unit
            }
        }
        walk(response)

        return RecapPage(
            recaps = recaps.distinctBy { it.browseId },
            badges = badges,
            popular = popular.distinctBy { it.browseId ?: it.title },
        )
    }

    /** The artwork host that marks a lockup as one of the listener's own Recaps. */
    private const val RECAP_ART_HOST = "gstatic.com/music/listening_review/"

    private fun recapEntry(lockup: JsonObject): RecapEntry? {
        val thumbnail = lockup.o("contentImage")
            ?.o("collectionThumbnailViewModel")
            ?.o("primaryThumbnail")
            ?.o("thumbnailViewModel")
        val coverUrl = thumbnail?.o("image")?.a("sources")?.best()
        // Only lockups whose artwork YouTube serves from the listening-review
        // host are the listener's own Recaps; the same lockup shape with ytimg
        // artwork is a public playlist and belongs to [popularItem].
        if (coverUrl?.contains(RECAP_ART_HOST) != true) return null
        val metadata = lockup.o("metadata")?.o("lockupMetadataViewModel")
        val title = metadata?.o("title")?.s("content").orEmpty()
        val browseId = recapBrowseId(lockup, metadata) ?: return null
        val songCount = thumbnail?.a("overlays")
            ?.firstNotNullOfOrNull { overlay ->
                overlay.o("thumbnailOverlayBadgeViewModel")?.a("thumbnailBadges")
                    ?.firstOrNull()?.o("thumbnailBadgeViewModel")?.s("text")
            }
            ?.let { text -> Regex("""\d+""").find(text)?.value?.toIntOrNull() }
        val color = thumbnail?.o("backgroundColor")?.s("lightTheme")?.toLongOrNull()
        val artName = coverUrl.substringAfterLast('/')
        val yearly = artName.startsWith("YEARLY_REVIEW")
        val year = recapYear(artName, title)
        return RecapEntry(
            title = title,
            browseId = browseId,
            coverUrl = coverUrl,
            songCount = songCount,
            year = year,
            yearly = yearly,
            color = color,
        )
    }

    /**
     * The playlist browse id behind a lockup: the "View full playlist" row's
     * browse endpoint when the response carries one, else the content id with
     * the playlist prefix.
     */
    private fun recapBrowseId(lockup: JsonObject, metadata: JsonObject?): String? {
        val rows = metadata?.o("metadata")?.o("contentMetadataViewModel")?.a("metadataRows").orEmpty()
        for (row in rows) {
            for (part in row.a("metadataParts").orEmpty()) {
                for (run in part.o("text")?.a("commandRuns").orEmpty()) {
                    val id = run.o("onTap")?.o("innertubeCommand")
                        ?.o("browseEndpoint")?.s("browseId")
                    // The author's line links to a channel, which is not the playlist.
                    if (id != null && id.startsWith("VL")) return id
                }
            }
        }
        return lockup.s("contentId")?.takeIf { it.isNotBlank() }?.let { "VL$it" }
    }

    /**
     * The year a Recap belongs to: the `_20dd` segment in the artwork's file
     * name first (YEARLY_REVIEW_2026_… → 2026), then a four-digit year or a
     * `'dd` in the title, and null when neither names one.
     */
    private fun recapYear(artName: String, title: String): Int? {
        Regex("""_((?:19|20)\d{2})(?:_|\.)""").find(artName)?.let {
            it.groupValues[1].toIntOrNull()?.let { year -> return year }
        }
        Regex("""\b((?:19|20)\d{2})\b""").find(title)?.let {
            it.groupValues[1].toIntOrNull()?.let { year -> return year }
        }
        Regex("""'(\d{2})\b""").find(title)?.let {
            it.groupValues[1].toIntOrNull()?.let { dd -> return 2000 + dd }
        }
        return null
    }

    private fun recapBadge(trophy: JsonObject): RecapBadge? {
        val data = trophy.o("trophyData") ?: return null
        val title = data.o("title")?.s("content").orEmpty()
        if (title.isBlank()) return null
        val detail = data.o("subtitle")?.s("content").orEmpty()
        val date = data.o("earnTime")?.s("content").orEmpty()
        val imageUrl = data.o("lightThemedTrophyImage")?.a("sources")?.best()
            ?: data.o("darkThemedTrophyImage")?.a("sources")?.best()
        val badgeUrl = data.o("secondaryImage")?.a("sources")?.best()
        // The artist channel link, when the response carries one — looked for
        // by structure (a browse endpoint with a channel id), never by words.
        val artistBrowseId = findChannelBrowseId(trophy)
        return RecapBadge(
            title = title,
            detail = detail,
            date = date,
            imageUrl = imageUrl,
            badgeUrl = badgeUrl,
            artistBrowseId = artistBrowseId,
        )
    }

    /** The first `UC…` browse id anywhere in the subtree, if there is one. */
    private fun findChannelBrowseId(root: JsonElement?): String? {
        if (root is JsonObject) {
            val direct = root.o("browseEndpoint")?.s("browseId")
            if (direct != null && direct.startsWith("UC")) return direct
            for (value in root.values) {
                val found = findChannelBrowseId(value)
                if (found != null) return found
            }
        } else if (root is JsonArray) {
            for (value in root) {
                val found = findChannelBrowseId(value)
                if (found != null) return found
            }
        }
        return null
    }

    /** A public playlist from the page's grid shelf, as an ordinary shelf card. */
    private fun popularItem(lockup: JsonObject): ShelfItem? {
        val thumbnail = lockup.o("contentImage")
            ?.o("collectionThumbnailViewModel")
            ?.o("primaryThumbnail")
            ?.o("thumbnailViewModel")
        val coverUrl = thumbnail?.o("image")?.a("sources")?.best()
        val metadata = lockup.o("metadata")?.o("lockupMetadataViewModel")
        val title = metadata?.o("title")?.s("content").orEmpty()
        if (title.isBlank()) return null
        val browseId = recapBrowseId(lockup, metadata)
        val subtitle = metadata?.o("metadata")?.o("contentMetadataViewModel")
            ?.a("metadataRows")?.firstOrNull()
            ?.a("metadataParts")?.firstOrNull()
            ?.o("text")?.s("content").orEmpty()
        return ShelfItem(
            title = title,
            subtitle = subtitle,
            thumbnailUrl = coverUrl,
            browseId = browseId,
        )
    }

    /**
     * The server-defined mood and genre categories behind Explore.
     *
     * A fixed path rather than a walk, because these are `gridRenderer`
     * sections of `musicNavigationButtonRenderer` and nothing else on a browse
     * response has that shape — a walk would pick up any nested grid and call it
     * a mood, which is how a page ends up offering "for you" as a category.
     *
     * A section with no heading or no buttons is dropped rather than rendered
     * empty: an empty grid is a hole in the page, and the heading is what makes
     * the buttons mean anything ("Moods" and "Genres" are different sets).
     */
    fun parseMoodAndGenres(response: JsonObject): List<MoodGenreSection> {
        val sections = response.o("contents")
            .o("singleColumnBrowseResultsRenderer").a("tabs")?.firstOrNull()
            .o("tabRenderer").o("content").o("sectionListRenderer").a("contents")
            .orEmpty()
        val parsed = sections.mapNotNull { section ->
            val grid = section.o("gridRenderer") ?: return@mapNotNull null
            val title = grid.o("header").o("gridHeaderRenderer").o("title").runs()
            val items = grid.a("items").orEmpty().mapNotNull { item ->
                val button = item.o("musicNavigationButtonRenderer") ?: return@mapNotNull null
                // `clickCommand` is what the button was built to do; the bare
                // `navigationEndpoint` is the fallback for a response that only
                // carries the one. A button with neither is not navigable, so
                // there is nothing to represent.
                val endpoint = button.o("clickCommand").o("browseEndpoint")
                    ?: button.o("navigationEndpoint").o("browseEndpoint")
                    ?: return@mapNotNull null
                val browseId = endpoint.s("browseId") ?: return@mapNotNull null
                val label = button.o("buttonText").runs().takeIf { it.isNotBlank() }
                    ?: return@mapNotNull null
                MoodGenre(
                    title = label,
                    browseId = browseId,
                    params = endpoint.s("params"),
                    stripeColor = button.o("solid").s("leftStripeColor")?.toLongOrNull(),
                )
            }
            if (title.isBlank() || items.isEmpty()) null else MoodGenreSection(title, items)
        }
        // A signed-in page leads with a personalised "For you" grid, which is
        // only shortcuts to buttons the Moods and Genres grids already hold.
        // Dropped: Explore shows the full set once, not a second copy of a
        // few. The heading is localised, so it is recognised by repeating a
        // later section's button, with the English title as a backstop.
        return parsed.filterIndexed { index, section ->
            val later = parsed.drop(index + 1)
                .flatMapTo(HashSet()) { it.items.map { item -> item.browseId to item.params } }
            val shortcuts = section.items.any { (it.browseId to it.params) in later }
            !shortcuts && !section.title.equals("For you", ignoreCase = true)
        }
    }

    /**
     * The token for the next page of a browse feed, null once exhausted.
     *
     * Two formats are in circulation (upstream #816): the command directly on
     * the endpoint, and — newer — wrapped in a `commandExecutorCommand` next to
     * a playlist-voting popup. Only the first renderer's endpoint is read, at
     * exactly those two depths: a page with several shelves carries several
     * renderers, and a token found deeper may page a different shelf.
     */
    fun continuationToken(root: JsonElement): String? {
        val endpoint = collectRenderers(root, "continuationItemRenderer").firstOrNull()
            .o("continuationEndpoint")
        (endpoint.o("continuationCommand")
            ?: endpoint.o("commandExecutorCommand").a("commands")
                ?.firstNotNullOfOrNull { it.o("continuationCommand") })
            .s("token")
            ?.let { return it }
        return collectRenderers(root, "nextContinuationData").firstOrNull().s("continuation")
    }

    private fun carouselShelf(carousel: JsonObject): HomeShelf? {
        val header = carousel.o("header").o("musicCarouselShelfBasicHeaderRenderer")
        val title = header.o("title").runs()
        val strapline = header.o("strapline").runs()
        val contents = carousel.a("contents").orEmpty()
        val parsed = contents.mapNotNull { item ->
            parseTwoRowItem(item.o("musicTwoRowItemRenderer"))
                ?: parseResponsiveListItem(item.o("musicResponsiveListItemRenderer"))
                    ?.let { song ->
                        ShelfItem(song.title, song.artist, song.thumbnailUrl, song.videoId, null, song.isExplicit, song.isVideo)
                    }
                // A chart row with nothing to play — "Top artists" lists the
                // artist alone, no track — falls through parseResponsiveListItem
                // (it demands a videoId) and would drop the whole shelf.
                ?: parseArtistRow(item.o("musicResponsiveListItemRenderer"))
        }
        // A shelf billed as videos ("Video charts", "Recommended music videos")
        // keeps the videos it can play and loses the video compilations, which
        // open onto pages with nothing on them.
        val items = if (PageWords.mentionsVideo(title)) parsed.filter { it.videoId != null } else parsed
        if (items.isEmpty()) return null
        val shelfTitle = title.ifBlank { "For you" }
        val fromList = contents.firstOrNull().o("musicResponsiveListItemRenderer") != null
        // The "More" button's browse target, when the header carries one.
        val moreEndpoint = shelfMoreEndpoint(header)
        val moreBrowseId = moreEndpoint?.s("browseId")
        val moreParams = moreEndpoint?.s("params")
        return HomeShelf(
            title = shelfTitle,
            items = items,
            subtitle = strapline,
            layout = shelfLayoutFor(shelfTitle, items, fromList),
            moreBrowseId = moreBrowseId,
            moreParams = moreParams,
        )
    }

    /**
     * The endpoint behind a shelf's "More"/"Show all" control. Carousel headers
     * and plain shelves carry it in slightly different places; all of them are
     * checked here so the Swift layer gets one contract for both.
     */
    private fun shelfMoreEndpoint(vararg nodes: JsonObject?): JsonObject? {
        nodes.forEach { node ->
            if (node == null) return@forEach
            node.o("title").a("runs")?.firstNotNullOfOrNull {
                it.o("navigationEndpoint").o("browseEndpoint")
            }?.let { return it }
            node.o("moreContentButton")?.let { more ->
                more.o("buttonRenderer").o("navigationEndpoint").o("browseEndpoint")?.let { return it }
                more.o("musicMoreContentButtonRenderer").o("navigationEndpoint").o("browseEndpoint")?.let { return it }
                more.o("navigationEndpoint").o("browseEndpoint")?.let { return it }
            }
            node.a("endIcons")?.firstNotNullOfOrNull {
                it.o("musicNavigationButtonRenderer").o("clickCommand").o("browseEndpoint")
                    ?: it.o("musicNavigationButtonRenderer").o("navigationEndpoint").o("browseEndpoint")
            }?.let { return it }
            node.o("navigationEndpoint").o("browseEndpoint")?.let { return it }
            node.o("moreEndpoint").o("browseEndpoint")?.let { return it }
            node.o("moreButton").o("buttonRenderer").o("navigationEndpoint").o("browseEndpoint")?.let { return it }
        }
        return null
    }

    private fun plainShelf(shelf: JsonObject): HomeShelf? {
        val title = shelf.o("title").runs()
        val items = shelf.a("contents").orEmpty().mapNotNull {
            parseResponsiveListItem(it.o("musicResponsiveListItemRenderer"))
        }.map { ShelfItem(it.title, it.artist, it.thumbnailUrl, it.videoId, null, it.isExplicit, it.isVideo) }
        if (items.isEmpty()) return null
        val shelfTitle = title.ifBlank { "For you" }
        val moreEndpoint = shelfMoreEndpoint(shelf, shelf.o("header"))
        return HomeShelf(
            title = shelfTitle,
            items = items,
            layout = shelfLayoutFor(shelfTitle, items, fromList = true),
            moreBrowseId = moreEndpoint?.s("browseId"),
            moreParams = moreEndpoint?.s("params"),
        )
    }

    /**
     * Cards on a library feed — saved playlists, albums, artists.
     * Grid view is `musicTwoRowItemRenderer`; list view is responsive rows.
     */
    fun parseLibraryItems(root: JsonElement): List<ShelfItem> {
        val out = LinkedHashMap<String, ShelfItem>()
        collectRenderers(root, "musicTwoRowItemRenderer").forEach { renderer ->
            val item = parseTwoRowItem(renderer) ?: return@forEach
            item.browseId?.let { id -> out.getOrPut(id) { item } }
        }
        collectRenderers(root, "musicResponsiveListItemRenderer").forEach { renderer ->
            val item = parseBrowseItem(renderer) ?: return@forEach
            out.getOrPut(item.browseId) {
                ShelfItem(item.title, item.subtitle, item.thumbnailUrl, null, item.browseId)
            }
        }
        return out.values.toList()
    }

    /**
     * A chart row with no playable track — "Top artists" lists the artist
     * alone. The browseId is read off the row's own navigationEndpoint (the
     * flex columns carry only the name and a tally).
     */
    private fun parseArtistRow(renderer: JsonObject?): ShelfItem? {
        if (renderer == null) return null
        val endpoint = renderer.o("navigationEndpoint").o("browseEndpoint")
        val pageType = endpoint.o("browseEndpointContextSupportedConfigs")
            .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()
        if ("ARTIST" !in pageType) return null
        val browseId = endpoint.s("browseId") ?: return null

        val columns = renderer.a("flexColumns").orEmpty()
        val title = columns.getOrNull(0)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").runs()
        if (title.isBlank()) return null
        val subtitle = columns.getOrNull(1)
            .o("musicResponsiveListItemFlexColumnRenderer").o("text").runs()

        val thumbnails = renderer.o("thumbnail").o("musicThumbnailRenderer")
            .o("thumbnail").a("thumbnails")
        return ShelfItem(
            title = title,
            subtitle = subtitle,
            thumbnailUrl = thumbnails.best(),
            videoId = null,
            browseId = browseId,
        )
    }

    /**
     * A shelf card: album/playlist/artist (browseId) or a playable track
     * (videoId). Upstream's `parseTwoRowItem` verbatim, including the MPED
     * non-music-audio unwrap and the video-compilation dead-end drops.
     */
    private fun parseTwoRowItem(renderer: JsonObject?): ShelfItem? {
        if (renderer == null) return null
        val title = renderer.o("title").runs()
        if (title.isBlank()) return null
        val endpoint = renderer.o("navigationEndpoint")
        val browseId = endpoint.o("browseEndpoint").s("browseId")
        // History/"Listen again" cards for tracks YouTube never catalogued
        // as a proper Song carry no watchEndpoint at all — just a browseId
        // to a "non-music audio track page" prefixed MPED<videoId>. That's
        // the actual video id, not a real browsable page.
        val videoId = endpoint.o("watchEndpoint").s("videoId")
            ?: browseId?.takeIf { it.startsWith("MPED") }?.removePrefix("MPED")
        val resolvedBrowseId = browseId?.takeUnless { it.startsWith("MPED") }
        val thumbnails = renderer.o("thumbnailRenderer").o("musicThumbnailRenderer")
            .o("thumbnail").a("thumbnails")
        val subtitle = renderer.o("subtitle").runs()
        // A card with no browse target is a playable track, not an album,
        // playlist or artist. YouTube's own video type wins over art here,
        // because a music video's thumbnail is not always widescreen; the
        // card's aspect ratio and the art are fallbacks for older responses
        // that do not state a type.
        val videoType = renderer.musicVideoType().asVideoOrNull()
        val widescreen = thumbnails.isNotSquare() ||
            renderer.s("aspectRatio")?.contains("16_9") == true
        val isVideo = resolvedBrowseId == null && videoId != null && (videoType ?: widescreen)
        // An album/playlist billed as a video chart/compilation — "N videos"
        // in the subtitle, or "video" in the card's own title (e.g. "Daily
        // Top Music Videos") — is the same dead-end as in parseBrowseItem.
        // A plain track card is exempt: a song can legitimately be titled
        // "Video Games" without being a music-video upload. Browsable pages
        // (playlists, albums, artists) are exempt too: their rows are read
        // when the page opens, not from this card.
        if (resolvedBrowseId != null &&
            !resolvedBrowseId.startsWith("VL") &&
            !resolvedBrowseId.startsWith("PL") &&
            !resolvedBrowseId.startsWith("MPRE") &&
            !resolvedBrowseId.startsWith("UC") &&
            (PageWords.mentionsVideo(title) || PageWords.mentionsVideo(subtitle))
        ) {
            return null
        }
        return ShelfItem(
            title = title,
            subtitle = subtitle,
            thumbnailUrl = thumbnails.best(),
            videoId = videoId,
            browseId = resolvedBrowseId,
            isExplicit = renderer.hasExplicitBadge(),
            isVideo = isVideo,
        )
    }

    // ---- Detail pages -------------------------------------------------------

    /** An artist page: top songs, the release/carousel shelves below, and the
     *  header's own picture, name and stats. */
    data class ArtistPage(
        val songs: List<Song>,
        val sections: List<HomeShelf>,
        val thumbnailUrl: String?,
        val name: String?,
        val description: String?,
        val subscriberCountText: String?,
        val monthlyListenerCount: String?,
        val subscription: ArtistSubscriptionState?,
    )

    /**
     * Port of upstream's `parseArtistPage`. The first `musicShelfRenderer`
     * holds the top songs; carousels below become browsable sections. Rows
     * are credited to the artist by the page they sit on.
     */
    fun parseArtistPage(response: JsonObject): ArtistPage {
        val sections = response.o("contents")
            .o("singleColumnBrowseResultsRenderer").a("tabs")?.firstOrNull()
            .o("tabRenderer").o("content").o("sectionListRenderer").a("contents")
            .orEmpty()

        val songs = mutableListOf<Song>()
        val shelves = mutableListOf<HomeShelf>()
        val header = response["header"]
        // "Top songs" rows are billed by the page they sit on: the subtitle
        // beside them counts plays where a search row names the artist.
        val credit = Credits(artistName = artistName(header))

        sections.forEach { section ->
            section.o("musicShelfRenderer")?.let { shelf ->
                shelf.a("contents").orEmpty().forEach { row ->
                    parseResponsiveListItem(row.o("musicResponsiveListItemRenderer"), credit)
                        ?.let(songs::add)
                }
            }
            section.o("musicCarouselShelfRenderer")?.let { carousel ->
                val carouselHeader = carousel.o("header").o("musicCarouselShelfBasicHeaderRenderer")
                val title = carouselHeader.o("title").runs()
                // Releases and playlists open their pages; the Videos shelf's
                // cards play, now that the player can show them.
                val items = carousel.a("contents").orEmpty().mapNotNull {
                    parseTwoRowItem(it.o("musicTwoRowItemRenderer"))
                }.filter { it.browseId != null || it.isVideo }
                val moreEndpoint = carouselHeader.o("title").a("runs")?.firstNotNullOfOrNull {
                    it.o("navigationEndpoint").o("browseEndpoint")
                }
                    ?: carouselHeader.o("moreContentButton").o("buttonRenderer")
                        .o("navigationEndpoint").o("browseEndpoint")
                    ?: carouselHeader.o("moreContentButton").o("musicMoreContentButtonRenderer")
                        .o("navigationEndpoint").o("browseEndpoint")
                    ?: carouselHeader.a("endIcons")?.firstNotNullOfOrNull {
                        it.o("musicNavigationButtonRenderer").o("clickCommand").o("browseEndpoint")
                            ?: it.o("musicNavigationButtonRenderer").o("navigationEndpoint").o("browseEndpoint")
                    }
                    ?: carouselHeader.o("navigationEndpoint").o("browseEndpoint")
                val moreBrowseId = moreEndpoint?.s("browseId")
                val moreParams = moreEndpoint?.s("params")
                if (title.isNotBlank() && items.isNotEmpty()) {
                    shelves += HomeShelf(
                        title = title,
                        items = items,
                        moreBrowseId = moreBrowseId,
                        moreParams = moreParams,
                        layout = shelfLayoutFor(title, items, fromList = false),
                    )
                }
            }
        }
        return ArtistPage(
            songs = songs,
            sections = shelves,
            thumbnailUrl = artistThumbnail(header),
            name = credit.artistName,
            description = parseDescription(response),
            subscriberCountText = subscriberCount(header),
            monthlyListenerCount = monthlyListeners(header),
            subscription = subscription(header),
        )
    }

    /** Read current signed-in subscribe state and target channel from the header action. */
    private fun subscription(header: JsonElement?): ArtistSubscriptionState? {
        val immersive = header.o("musicImmersiveHeaderRenderer") ?: return null
        val buttons = listOfNotNull(
            immersive.o("subscriptionButton2").o("subscribeButtonRenderer"),
            immersive.o("subscriptionButton").o("subscribeButtonRenderer"),
        )
        return buttons.firstNotNullOfOrNull { button ->
            val subscribed = (button["subscribed"] as? JsonPrimitive)?.booleanOrNull
                ?: return@firstNotNullOfOrNull null
            val channelId = button.s("channelId")
                ?: button.a("serviceEndpoints")?.firstNotNullOfOrNull { endpoint ->
                    endpoint.o("subscribeEndpoint").a("channelIds")
                        ?.firstOrNull().let { (it as? JsonPrimitive)?.contentOrNull }
                }
                ?: return@firstNotNullOfOrNull null
            ArtistSubscriptionState(channelId = channelId, subscribed = subscribed)
        }
    }

    /**
     * "1.2M subscribers" off the artist header's subscribe button — YouTube
     * ships two shapes of it, and the button carries the count under one of
     * three different keys across those shapes.
     */
    private fun subscriberCount(header: JsonElement?): String? {
        val immersive = header.o("musicImmersiveHeaderRenderer") ?: return null
        val button2 = immersive.o("subscriptionButton2").o("subscribeButtonRenderer")
        val button1 = immersive.o("subscriptionButton").o("subscribeButtonRenderer")
        return button2.o("subscriberCountWithSubscribeText").firstRunText()
            ?: button1.o("longSubscriberCountText").firstRunText()
            ?: button1.o("shortSubscriberCountText").firstRunText()
    }

    /** "3.4M monthly listeners", off the same header as [subscriberCount]. */
    private fun monthlyListeners(header: JsonElement?): String? =
        header.o("musicImmersiveHeaderRenderer").o("monthlyListenerCount").firstRunText()

    /** The name the page bills itself under. */
    private fun artistName(header: JsonElement?): String? {
        val renderer = header.o("musicImmersiveHeaderRenderer")
            ?: header.o("musicVisualHeaderRenderer")
            ?: return null
        return renderer.o("title").runs().takeIf { it.isNotBlank() }
    }

    /**
     * The artist's own picture, off whichever header shape came back — the
     * immersive header serves it as `thumbnail`, the visual header as
     * `foregroundThumbnail` over a banner.
     */
    private fun artistThumbnail(header: JsonElement?): String? {
        if (header == null) return null
        val immersive = header.o("musicImmersiveHeaderRenderer")
        val visual = header.o("musicVisualHeaderRenderer")
        val renderer = (
            immersive.o("thumbnail")
                ?: visual.o("foregroundThumbnail")
                ?: visual.o("thumbnail")
            ).o("musicThumbnailRenderer")
            // Header shapes drift; fall back to the first image anywhere
            // under the header rather than to the caller's album art.
            ?: collectRenderers(header, "musicThumbnailRenderer").firstOrNull()
        return renderer.o("thumbnail").a("thumbnails").best()
    }

    /**
     * Walks the whole response collecting any `musicResponsiveListItemRenderer`
     * that carries a videoId. Layout-agnostic, so it survives the differences
     * between playlist and album pages.
     */
    fun collectSongsDeep(root: JsonElement): List<Song> {
        val out = LinkedHashMap<String, Song>()
        // A release's own rows are credited by its header, not one by one.
        val pageCredit = pageCredit(root)
        fun walk(node: JsonElement) {
            when (node) {
                is JsonObject -> {
                    node["musicResponsiveListItemRenderer"]?.let { renderer ->
                        parseResponsiveListItem(renderer as? JsonObject, pageCredit)
                            ?.let { out[it.videoId] = it }
                    }
                    node.values.forEach(::walk)
                }
                is JsonArray -> node.forEach(::walk)
                else -> Unit
            }
        }
        walk(root)
        return out.values.toList()
    }

    /** A playlist page's own tracks, plus suggested rows and the token for the rest. */
    data class PlaylistShelfPage(
        val songs: List<Song>,
        val continuation: String?,
        val suggested: List<Song> = emptyList(),
    )

    /**
     * A playlist page's own track list, scoped rather than walked: only a row
     * carrying a `playlistSetVideoId` inside `playlistItemData` is actually
     * in the playlist — the suggestion rows YouTube offers alongside are
     * structurally identical otherwise. Returns null off a page with nothing
     * playlist-shaped in scope (an album), so callers fall back to the
     * generic walk.
     */
    fun parsePlaylistShelf(root: JsonElement): PlaylistShelfPage? {
        val scope: JsonElement = root.o("continuationContents")
            ?: root.o("contents").o("twoColumnBrowseResultsRenderer").o("secondaryContents")
            ?: return null
        val looksLikePlaylist = collectRenderers(scope, "musicPlaylistShelfRenderer").isNotEmpty() ||
            scope.o("musicPlaylistShelfContinuation") != null
        if (!looksLikePlaylist) return null

        val pageCredit = pageCredit(root)
        val parsed = collectRenderers(scope, "musicResponsiveListItemRenderer")
            .mapNotNull { parseResponsiveListItem(it, pageCredit) }
            .distinctBy { it.videoId }
        val songs = parsed.filter { it.setVideoId != null }
        val suggested = parsed.filter { it.setVideoId == null }
        val token = continuationToken(scope)
        return PlaylistShelfPage(songs, token, suggested)
    }

    /** How an album or playlist page bills itself, off its own header. */
    data class BrowseHeader(
        val title: String,
        /** The line under it — "Album • Artist • 2024", or a playlist's blurb. */
        val subtitle: String,
        val thumbnailUrl: String?,
        /** Whether the header carries an explicit-content badge. */
        val isExplicit: Boolean? = null,
    )

    /** The title/credit/cover a release or playlist page calls itself by. */
    fun parseBrowseHeader(root: JsonElement): BrowseHeader? {
        val header = HEADER_RENDERERS.firstNotNullOfOrNull {
            collectRenderers(root, it).firstOrNull()
        } ?: return null
        val title = header.o("title").runs()
        if (title.isBlank()) return null
        val subtitle = header.o("straplineTextOne").runs()
            .ifBlank { header.o("subtitle").runs() }
        return BrowseHeader(
            title = title,
            subtitle = subtitle,
            thumbnailUrl = collectRenderers(header, "musicThumbnailRenderer").firstOrNull()
                .o("thumbnail").a("thumbnails").best(),
            isExplicit = header.hasExplicitBadge(),
        )
    }

    /** Whether a playlist or album page is there at all: its header, or its rows. */
    fun hasCollection(root: JsonElement): Boolean =
        parsePlaylistShelf(root) != null || parseBrowseHeader(root) != null || collectSongsDeep(root).isNotEmpty()

    /** What a page is made of, by the names of its parts and nothing it says. */
    fun outline(root: JsonElement): String {
        val names = LinkedHashSet<String>()
        fun walk(node: JsonElement) {
            when (node) {
                is JsonObject -> node.forEach { (name, value) ->
                    if (name.endsWith("Renderer") || name.endsWith("ViewModel") || name.endsWith("Action")) names += name
                    walk(value)
                }
                is JsonArray -> node.forEach(::walk)
                else -> Unit
            }
        }
        walk(root)
        return names.take(24).joinToString(",")
    }

    /**
     * The editorial blurb YouTube Music writes for a release or an artist —
     * "About the album" / "About the artist". Arrives as its own shelf
     * (`musicDescriptionShelfRenderer`) on a current-layout page, but also
     * turns up directly on the header itself on some responses.
     */
    fun parseDescription(root: JsonElement): String? {
        val shelf = collectRenderers(root, "musicDescriptionShelfRenderer")
            .firstOrNull()?.o("description").runs()
        if (shelf.isNotBlank()) return shelf
        return (HEADER_RENDERERS + "musicImmersiveHeaderRenderer")
            .firstNotNullOfOrNull { name ->
                collectRenderers(root, name).firstOrNull()
                    ?.o("description").runs().takeIf { it.isNotBlank() }
            }
    }

    // ---- Watch queue (AutoPlay radio) ---------------------------------------

    /** Tracks of a watch queue (`next` response) — the AutoPlay radio mix. */
    fun parseWatchQueue(root: JsonElement): List<Song> {
        val out = LinkedHashMap<String, Song>()
        collectRenderers(root, "playlistPanelVideoRenderer").forEach { renderer ->
            val videoId = renderer.s("videoId") ?: return@forEach
            val title = renderer.o("title").runs()
            if (title.isBlank()) return@forEach
            // The byline packs artist, views and likes into one run list;
            // only the leading runs before the first bullet are the credit.
            val bylineRuns = renderer.o("longBylineText").a("runs").orEmpty()
            val byline = bylineRuns.map { it.s("text").orEmpty() }
            val artist = byline.takeWhile { !it.contains("•") }.joinToString("").trim()
            val credits = creditsOf(bylineRuns)
            out[videoId] = Song(
                videoId = videoId,
                title = title,
                artist = artist.ifBlank { "Unknown artist" },
                thumbnailUrl = renderer.o("thumbnail").a("thumbnails").best(),
                durationText = renderer.o("lengthText").runs().takeIf { it.isNotBlank() },
                artistId = credits.artistId,
                albumId = credits.albumId,
                albumName = credits.albumName,
                // A catalogue track is credited "Artist • Album • Year"; the
                // matching music video is "Artist • 417M views • 2.4M likes".
                // The byline only decides where YouTube states no type.
                isVideo = renderer.musicVideoType().asVideoOrNull()
                    ?: byline.any(PageWords::isTally),
                isExplicit = renderer.hasExplicitBadge(),
            )
        }
        return out.values.toList()
    }

    // ---- Account ------------------------------------------------------------

    /**
     * The account header buried in the `account_menu` popup. Not every client
     * gets an `email` back — some return only the @handle — so whichever is
     * present is used as the secondary line.
     */
    fun parseAccount(response: JsonElement): Account? {
        val header = collectRenderers(response, "activeAccountHeaderRenderer").firstOrNull()
            ?: return null
        val name = header.o("accountName").runs()
        if (name.isBlank()) return null
        val email = header.o("email").runs()
            .ifBlank { header.o("email").s("simpleText").orEmpty() }
            .ifBlank { header.o("channelHandle").runs() }
        return Account(
            name = name,
            email = email,
            photoUrl = header.o("accountPhoto").a("thumbnails").best(),
        )
    }

    /**
     * Every YouTube identity under the signed-in Google account, off the
     * `account/accounts_list` response — the personal channel and any brand
     * channels, as the channel switcher lists them.
     *
     * The response arrives in one of two shapes depending on what the client
     * asked for: a popup menu (`getMultiPageMenuAction`) where each channel is
     * an `accountItem` inside section renderers, or a full page
     * (`updateChannelSwitcherPageAction`) where each channel is an
     * `accountItemRenderer`. Both carry the same fields; both are read here.
     *
     * Each entry's `serviceEndpoint.selectActiveIdentityEndpoint.supportedTokens`
     * holds the ids that make the channel switchable: `pageIdToken.pageId` is
     * the delegated page id (sent as `X-Goog-PageId`), and
     * `datasyncIdToken.datasyncIdToken` is the `onBehalfOfUser` value. A entry
     * with a page id is a brand channel — the personal channel has no delegated
     * page — so `isBrandAccount` is read off that rather than guessed from the
     * name.
     *
     * [authUser] is left null on every profile: a brand channel sits under the
     * same Google account as the personal one, so the shell's own session index
     * applies and [Innertube.authUserFor] falls back to it. Only a channel
     * belonging to a *different* signed-in Google account would need its own.
     */
    fun parseAccountsList(response: JsonElement): List<YouTubeProfile> {
        val items = mutableListOf<JsonObject>()
        // Shape 1: popup menu — actions[].getMultiPageMenuAction.menu...
        collectRenderers(response, "accountItem").forEach { items += it }
        // Shape 2: full page — actions[].updateChannelSwitcherPageAction.page...
        collectRenderers(response, "accountItemRenderer").forEach { items += it }
        return items.mapNotNull { item -> parseAccountItem(item) }.distinctBy { it.profileId }
    }

    /** One channel entry from the accounts list, or null when it has no name. */
    private fun parseAccountItem(item: JsonObject): YouTubeProfile? {
        val name = item.o("accountName").runs().ifBlank { item.o("accountName").s("simpleText").orEmpty() }
        if (name.isBlank()) return null
        val handle = item.o("channelHandle").runs().ifBlank { item.o("channelHandle").s("simpleText").orEmpty() }
        val avatar = item.o("accountPhoto").a("thumbnails").best()
        val tokens = item.o("serviceEndpoint")
            .o("selectActiveIdentityEndpoint")
            .a("supportedTokens").orEmpty()
        val pageId = tokens.firstNotNullOfOrNull { it.o("pageIdToken")?.s("pageId") }
            ?.takeIf { it.isNotBlank() }
        val dataSyncId = tokens.firstNotNullOfOrNull { it.o("datasyncIdToken")?.s("datasyncIdToken") }
            ?.takeIf { it.isNotBlank() }
            ?.let { Innertube.normalizeDataSyncId(it) }
        return YouTubeProfile(
            profileId = profileIdOf(pageId, dataSyncId, name),
            name = name,
            handle = handle,
            avatar = avatar,
            pageId = pageId,
            dataSyncId = dataSyncId,
            authUser = null,
            isBrandAccount = pageId != null,
        )
    }

    fun parseSongMenu(root: JsonElement, videoId: String): SongMenu? {
        val row = collectRenderers(root, "playlistPanelVideoRenderer")
            .firstOrNull { it.s("videoId") == videoId }
            ?: return null
        val likeStatus = when (
            collectRenderers(row, "likeButtonRenderer").firstOrNull().s("likeStatus")
        ) {
            "LIKE" -> LikeStatus.LIKE
            "DISLIKE" -> LikeStatus.DISLIKE
            "INDIFFERENT" -> LikeStatus.INDIFFERENT
            else -> null
        }
        val toggle = collectRenderers(row, "toggleMenuServiceItemRenderer")
            .firstOrNull { it.feedbackToken("defaultServiceEndpoint") != null && it.isLibraryToggle }
        val defaultAdds = toggle.o("defaultIcon").s("iconType") == "LIBRARY_ADD"
        val defaultToken = toggle.feedbackToken("defaultServiceEndpoint")
        val toggledToken = toggle.feedbackToken("toggledServiceEndpoint")
        return SongMenu(
            likeStatus = likeStatus?.name,
            inLibrary = toggle != null && !defaultAdds,
            addToLibraryToken = if (defaultAdds) defaultToken else toggledToken,
            removeFromLibraryToken = if (defaultAdds) toggledToken else defaultToken,
        )
    }

    private fun JsonElement?.feedbackToken(endpoint: String): String? =
        this.o(endpoint).o("feedbackEndpoint").s("feedbackToken")

    private val JsonElement?.isLibraryToggle: Boolean
        get() = LIBRARY_ICONS.any {
            o("defaultIcon").s("iconType") == it || o("toggledIcon").s("iconType") == it
        }

    private val LIBRARY_ICONS = setOf("LIBRARY_ADD", "LIBRARY_REMOVE", "LIBRARY_SAVED")

    fun parseLibraryState(root: JsonElement): LibraryState? {
        val buttons = collectRenderers(root, "musicResponsiveHeaderRenderer")
            .firstOrNull()
            .a("buttons")
            .orEmpty()
        val save = buttons.firstNotNullOfOrNull {
            it.o("toggleButtonRenderer")?.takeIf { b -> b.isSaveToggle }
        } ?: return null
        if (save.s("isDisabled") == "true") return null
        val play = buttons.firstNotNullOfOrNull {
            it.o("musicPlayButtonRenderer").o("playNavigationEndpoint")
        }
        return LibraryState(
            playlistId = play.o("watchPlaylistEndpoint").s("playlistId")
                ?: play.o("watchEndpoint").s("playlistId")
                ?: return null,
            saved = save.s("isToggled") == "true",
        )
    }

    private val JsonElement?.isSaveToggle: Boolean
        get() = o("defaultIcon").s("iconType") == "BOOKMARK_BORDER" ||
            o("toggledIcon").s("iconType") == "BOOKMARK"

    fun parsePlaylistOwned(root: JsonElement): Boolean? {
        if (collectRenderers(root, "musicEditablePlaylistDetailHeaderRenderer").isNotEmpty()) {
            return true
        }
        val header = collectRenderers(root, "musicResponsiveHeaderRenderer").firstOrNull()
            ?: return null
        if (collectRenderers(header, "menuNavigationItemRenderer")
                .any { it.o("icon").s("iconType") in OWNER_ICONS }
        ) {
            return true
        }
        return header.a("buttons").orEmpty().none { it.o("toggleButtonRenderer").isSaveToggle }
    }

    private val OWNER_ICONS = setOf("DELETE", "EDIT")

    fun parseUserPlaylists(root: JsonElement): List<UserPlaylist> =
        parseLibraryItems(root).mapNotNull { item ->
            val browseId = item.browseId ?: return@mapNotNull null
            if (!browseId.startsWith("VL")) return@mapNotNull null
            if (NOT_EDITABLE.any { browseId.startsWith("VL$it") }) return@mapNotNull null
            UserPlaylist(
                playlistId = browseId.removePrefix("VL"),
                title = item.title,
                subtitle = item.subtitle,
                thumbnailUrl = item.thumbnailUrl,
            )
        }

    private val NOT_EDITABLE = listOf("LM", "SE", "RD", "OLAK", "MPRE")

    // ---- Filter scope -------------------------------------------------------

    /** Serialized params for a search scope, from the shared model's table. */
    /**
     * The search parameters for one filter, or null for the mixed page.
     *
     * Null is meaningful rather than a fallback: it is what asks for YouTube
     * Music's unfiltered page, which is the only page that promotes a card and the
     * only one that carries artists and playlists at all. Defaulting an unknown
     * name to Songs would quietly turn a "Videos" search into a Songs one, which
     * looks like the filter having no effect.
     */
    fun paramsFor(scope: String): String? = when (scope.lowercase()) {
        "all" -> SearchFilter.ALL.params
        "albums" -> SearchFilter.ALBUMS.params
        "artists" -> SearchFilter.ARTISTS.params
        "playlists" -> SearchFilter.PLAYLISTS.params
        "videos" -> SearchFilter.VIDEOS.params
        "songs" -> SearchFilter.SONGS.params
        else -> SearchFilter.ALL.params
    }

    private val DURATION = Regex("""\d+:\d{2}""")

    // ---- Promoted search cards ---------------------------------------------

    /**
     * A promoted card that is a track.
     *
     * Reads the same fields as [parseResponsiveListItem] but from a different
     * shape, because a card is a header with its own title rather than a
     * two-column row. The two cannot be one function: the card's title is a bare
     * `title` and its credits hang off the subtitle's runs, where a row's are in
     * `flexColumns`.
     */
    private fun parseCardShelfSong(renderer: JsonObject): Song? {
        val videoId = renderer.o("onTap").o("watchEndpoint").s("videoId") ?: return null
        val title = renderer.o("title").runs()
        if (title.isBlank()) return null

        val subtitleRuns = renderer.o("subtitle").a("runs").orEmpty()
        val subtitle = subtitleRuns.joinToString("") { it.s("text").orEmpty() }
        val parts = subtitle.split(" • ").filter { it.isNotBlank() }
        val duration = parts.lastOrNull()?.takeIf { it.matches(DURATION) }
        val rowType = parts.firstOrNull()?.let(PageWords::kind)
        val credits = creditsOf(subtitleRuns)
        val creditedArtists = artistNamesFromRuns(subtitleRuns)
        val artist = creditIn(parts)
        val thumbnails = renderer.o("thumbnail").o("musicThumbnailRenderer")
            .o("thumbnail").a("thumbnails")

        return Song(
            videoId = videoId,
            title = title,
            artist = creditedArtists
                ?: credits.artistName?.takeIf { it.isNotBlank() }
                ?: artist
                ?: "Unknown artist",
            thumbnailUrl = thumbnails.best(),
            durationText = duration,
            artistId = credits.artistId,
            albumId = credits.albumId,
            albumName = credits.albumName,
            // A card whose artwork is not square is a video's, and the mixed page
            // is music-only.
            isVideo = rowType == "video" || thumbnails.isNotSquare(),
            isExplicit = renderer.hasExplicitBadge(),
        )
    }

    /**
     * Who the rows inside a promoted card are by, or null when the card is not one
     * that bills them.
     *
     * An artist card is a header with a track list under it: searching "mc stan"
     * promotes the artist and hangs three of their songs off the card, and those
     * rows say only "Song • 3:16" — the credit is on the card, stated once, so
     * every row read on its own came back as "Unknown artist".
     *
     * Only artist cards, which is why this reads `onTap` rather than the subtitle.
     * A song or video card's rows are *related* uploads rather than its own —
     * "Shape of You" promotes the track and lists a dance cover and a
     * choreography video under it, by other people entirely — so lending them the
     * card's credit would put the wrong name on rows that were not missing one.
     */
    private fun cardShelfCredit(card: JsonObject): Credits? {
        val endpoint = card.o("onTap").o("browseEndpoint") ?: return null
        val pageType = endpoint.o("browseEndpointContextSupportedConfigs")
            .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()
        if ("ARTIST" !in pageType) return null
        val name = card.o("title").runs().takeIf { it.isNotBlank() } ?: return null
        // Deliberately no album: the card says who the song is by and nothing about
        // which release it came off, and a guess there would show up as a wrong
        // "go to album" in the row's own long-press menu.
        return Credits(artistId = endpoint.s("browseId"), artistName = name)
    }

    /**
     * An artist, album or playlist card, which uses the same promoted-search
     * container as a song.
     */
    private fun parseCardShelfBrowse(renderer: JsonObject): BrowseItem? {
        val endpoint = renderer.o("onTap").o("browseEndpoint") ?: return null
        val browseId = endpoint.s("browseId") ?: return null
        val pageType = endpoint.o("browseEndpointContextSupportedConfigs")
            .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()
        val title = renderer.o("title").runs()
        if (title.isBlank()) return null
        val subtitle = renderer.o("subtitle").runs()
        // A card whose own title or subtitle says "video" is a video, and the
        // mixed page is music-only.
        if (PageWords.mentionsVideo(title) || PageWords.mentionsVideo(subtitle)) return null
        return BrowseItem(
            browseId = browseId,
            title = title,
            subtitle = subtitle,
            thumbnailUrl = renderer.o("thumbnail").o("musicThumbnailRenderer")
                .o("thumbnail").a("thumbnails").best(),
            type = browseTypeOf(pageType),
        )
    }

    /**
     * Every name in the artist segment, including names without a browse link.
     * YouTube alternates name and separator runs inside a bullet-delimited
     * segment, but only some names are guaranteed to carry an artist endpoint.
     */
    private fun artistNamesFromRuns(runs: List<JsonElement>): String? {
        val groups = mutableListOf<MutableList<JsonElement>>(mutableListOf())
        runs.forEach { run ->
            if (run.s("text")?.trim() == "•") {
                groups += mutableListOf<JsonElement>()
            } else {
                groups.last() += run
            }
        }
        val artistGroup = groups.firstOrNull { group ->
            group.any { run ->
                val pageType = run.o("navigationEndpoint").o("browseEndpoint")
                    .o("browseEndpointContextSupportedConfigs")
                    .o("browseEndpointContextMusicConfig").s("pageType").orEmpty()
                "ARTIST" in pageType
            }
        } ?: return null
        return artistGroup.mapIndexedNotNull { index, run ->
            if (index % 2 != 0) return@mapIndexedNotNull null
            run.s("text")?.trim()?.takeIf { it.isNotBlank() }
        }.distinct().joinToString(", ").ifBlank { null }
    }

    /**
     * The credit out of a shelf card's subtitle, which reads "Song • Chelsea
     * Wolfe" rather than just the artist. Same split as [parseResponsiveListItem]'s
     * subtitle, so a "Song" or "Single" heading drops out the same way.
     */
    fun artistFromSubtitle(subtitle: String): String {
        val parts = subtitle.split(" • ").map(String::trim).filter { it.isNotBlank() }
        return creditIn(parts) ?: subtitle
    }

    /**
     * The first segment that can be a name. The kind of row ("Song") is only
     * ever the first one, so an artist called "Film" further along is kept.
     */
    private fun creditIn(parts: List<String>): String? {
        val afterKind = if (parts.firstOrNull()?.let(PageWords::kind) != null) parts.drop(1) else parts
        return afterKind.firstOrNull { !it.matches(DURATION) && !PageWords.isTally(it) }
    }

    private fun browseTypeOf(pageType: String): BrowseType = when {
        "ALBUM" in pageType -> BrowseType.ALBUM
        "PLAYLIST" in pageType -> BrowseType.PLAYLIST
        "ARTIST" in pageType -> BrowseType.ARTIST
        else -> BrowseType.OTHER
    }

    /**
     * Whether this element carries an explicit-content badge, or null if it says
     * nothing either way.
     *
     * Tri-state, and null is the common answer: a promoted card often carries no
     * badge row at all, which is not the same as a badge that says "clean". The
     * cross-source matcher distinguishes the two — it rejects a candidate whose
     * stated edition contradicts the target's and accepts one that has simply made
     * no claim — so reading a missing badge as "clean" would have it refuse
     * matches it should accept.
     */
    private fun JsonElement?.hasExplicitBadge(): Boolean? {
        val badges: List<JsonElement> = when (val element = this) {
            is JsonArray -> element
            is JsonObject -> element.a("badges").orEmpty() + element.a("subtitleBadges").orEmpty()
            else -> return null
        }
        if (badges.isEmpty()) return null
        val explicit = badges.any { badge ->
            val inline = badge.o("musicInlineBadgeRenderer")
            val iconType = inline.o("icon").s("iconType")
                ?: inline.s("icon")
            if (iconType?.contains("EXPLICIT", ignoreCase = true) == true) return@any true
            val label = inline.o("accessibilityData").o("accessibilityData").s("label")
            label?.equals("Explicit", ignoreCase = true) == true
        }
        return if (explicit) true else null
    }
    private val HEADER_RENDERERS = listOf(
        "musicResponsiveHeaderRenderer",
        "musicDetailHeaderRenderer",
    )

    /** Header lines that name the artist, in either header shape. */
    private val HEADER_CREDIT_LINES = listOf("straplineTextOne", "subtitle")

    /**
     * The kind YouTube says this row is, where it says so.
     *
     * A track row states it on the play button's watch endpoint rather than on
     * a top-level `navigationEndpoint`, so both placements are read. Null means
     * the response did not say, and callers fall back to the art's shape.
     */
    private fun JsonObject.musicVideoType(): String? =
        o("navigationEndpoint").o("watchEndpoint").watchMusicVideoType()
            ?: o("overlay").o("musicItemThumbnailOverlayRenderer").o("content")
                .o("musicPlayButtonRenderer").o("playNavigationEndpoint")
                .o("watchEndpoint").watchMusicVideoType()

    private fun JsonElement?.watchMusicVideoType(): String? =
        o("watchEndpointMusicSupportedConfigs").o("watchEndpointMusicConfig").s("musicVideoType")

    /** True for a video upload, false for a catalogue track, null when unstated. */
    private fun String?.asVideoOrNull(): Boolean? = when (this) {
        MUSIC_VIDEO_TYPE_ATV -> false
        MUSIC_VIDEO_TYPE_OMV, MUSIC_VIDEO_TYPE_UGC -> true
        else -> null
    }

    private const val MUSIC_VIDEO_TYPE_ATV = "MUSIC_VIDEO_TYPE_ATV"
    private const val MUSIC_VIDEO_TYPE_OMV = "MUSIC_VIDEO_TYPE_OMV"
    private const val MUSIC_VIDEO_TYPE_UGC = "MUSIC_VIDEO_TYPE_UGC"
}

// ---- Tiny JSON navigation helpers (null-safe, never throw) ------------------

internal fun JsonElement?.o(key: String): JsonObject? =
    (this as? JsonObject)?.get(key) as? JsonObject

internal fun JsonElement?.a(key: String): JsonArray? =
    (this as? JsonObject)?.get(key) as? JsonArray

internal fun JsonElement?.s(key: String): String? =
    ((this as? JsonObject)?.get(key) as? JsonPrimitive)?.contentOrNull

internal fun JsonElement?.runs(): String =
    this.a("runs")?.joinToString("") { it.s("text").orEmpty() }.orEmpty()

/** The first run's text, or null when there are no runs at all. */
internal fun JsonElement?.firstRunText(): String? =
    this.a("runs")?.firstOrNull().s("text")

/** Last thumbnail is the largest, taken exactly as offered — sizing happens
 *  where the image is drawn ([com.music.bitchord.data.model.artworkAt]). */
internal fun JsonArray?.best(): String? = this?.lastOrNull().s("url")

internal fun JsonArray?.isNotSquare(): Boolean {
    val last = this?.lastOrNull()
    val width = last.s("width")?.toDoubleOrNull() ?: return false
    val height = last.s("height")?.toDoubleOrNull() ?: return false
    if (width <= 0 || height <= 0) return false
    return width / height !in 0.85..1.15
}
