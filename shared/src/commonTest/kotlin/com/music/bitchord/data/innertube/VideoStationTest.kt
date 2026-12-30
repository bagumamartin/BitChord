package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.Song
import com.music.bitchord.data.settings.YtmCodecPreference
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class VideoStationTest {
    private fun row(id: String, video: Boolean) =
        Song(videoId = id, title = id, artist = "A", thumbnailUrl = null, isVideo = video)

    private val rows = listOf(row("seedV", true), row("seedS", false), row("oneV", true), row("oneS", false))

    private fun ids(seed: String, follows: Boolean, from: List<Song> = rows) =
        AutoPlayBridge.station(from, seed, follows).map { it.videoId }

    @Test
    fun aVideosStationStaysOnVideos() = assertEquals(listOf("seedV", "oneV"), ids("seedV", true))

    @Test
    fun aSongsStationStaysOnSongs() = assertEquals(listOf("seedS", "oneS"), ids("seedS", true))

    @Test
    fun videosAreLeftOutUnlessAskedFor() = assertEquals(listOf("seedS", "oneS"), ids("seedV", false))

    @Test
    fun songsStandInWhenTheSeedIsTheOnlyVideo() =
        assertEquals(listOf("s"), ids("v", true, listOf(row("v", true), row("s", false))))

    @Test
    fun premiumIsAskedForOnlyWhereItCanHelp() {
        fun route(premium: Boolean = true, signedIn: Boolean = true, kbps: Int = Int.MAX_VALUE, codec: YtmCodecPreference = YtmCodecPreference.AUTO) =
            UpstreamPlaybackExtractor.premiumRoute(premium, signedIn, kbps, codec)
        assertTrue(route())
        assertTrue(route(codec = YtmCodecPreference.OPUS))
        assertFalse(route(premium = false))
        assertFalse(route(signedIn = false))
        assertFalse(route(kbps = 128))
        assertFalse(route(codec = YtmCodecPreference.AAC))
    }
}
