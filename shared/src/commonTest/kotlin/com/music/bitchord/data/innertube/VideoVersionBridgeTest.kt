package com.music.bitchord.data.innertube

import com.music.bitchord.data.model.Song
import com.music.bitchord.data.sources.TrackMatcher
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.assertFalse

class VideoVersionBridgeTest {
    @Test
    fun readsOnlyTheCounterpartOnTheMatchingQueueRow() {
        val fixture = Json.parseToJsonElement(
            """
            {
              "queue": [
                {
                  "playlistPanelVideoWrapperRenderer": {
                    "primaryRenderer": {"playlistPanelVideoRenderer": {"videoId": "other-song"}},
                    "counterpart": [{"counterpartRenderer": {"playlistPanelVideoRenderer": {"videoId": "wrong-video"}}}]
                  }
                },
                {
                  "playlistPanelVideoWrapperRenderer": {
                    "primaryRenderer": {
                      "playlistPanelVideoRenderer": {
                        "videoId": "source-song",
                        "title": {"runs": [{"text": "Down"}]}
                      }
                    },
                    "counterpart": [
                      {"counterpartRenderer": {"playlistPanelVideoRenderer": {
                        "videoId": "paired-video",
                        "title": {"runs": [{"text": "Down (Official Video)"}]},
                        "lengthText": {"simpleText": "3:12"},
                        "navigationEndpoint": {"watchEndpoint": {
                          "videoId": "paired-video",
                          "watchEndpointMusicSupportedConfigs": {"watchEndpointMusicConfig": {
                            "musicVideoType": "MUSIC_VIDEO_TYPE_OMV"
                          }}
                        }}
                      }}}
                    ]
                  }
                }
              ]
            }
            """.trimIndent(),
        ).jsonObject

        val candidate = VideoVersionBridge.parseCounterpart(fixture, "source-song")

        assertEquals("paired-video", candidate?.videoId)
        assertEquals("Down (Official Video)", candidate?.title)
        assertEquals("3:12", candidate?.durationText)
        assertEquals("MUSIC_VIDEO_TYPE_OMV", candidate?.type)
        assertEquals("counterpart", candidate?.source)
        assertNull(VideoVersionBridge.parseCounterpart(fixture, "missing-song"))
    }

    @Test
    fun searchRejectsWholeWordUploadMarkersAndUnrequestedLiveVersions() {
        listOf(
            "Down (Lyrics)",
            "Down - letra official video",
            "Down visualiser",
            "Down: Official Audio",
            "Down fan-made video",
            "Down AMV",
            "Down (LIVE at Wembley)",
        ).forEach { title ->
            assertTrue(VideoVersionBridge.isExcludedSearchTitle(title, "Down"), title)
        }
        assertFalse(VideoVersionBridge.isExcludedSearchTitle("Downward (Official Video)", "Down"))
        assertFalse(VideoVersionBridge.isExcludedSearchTitle("Down (Live)", "Down Live"))
    }

    private fun row(title: String, channel: String, length: String = "3:31") =
        Song(videoId = "$title|$channel", title = title, artist = channel, durationText = length)

    private fun claimed(songTitle: String, artist: String, vararg rows: Song): List<String> =
        TrackMatcher.claimedOfficialVideos(
            rows.filterNot { VideoVersionBridge.isExcludedSearchTitle(it.title, songTitle) },
            TrackMatcher.targetOf(Song(videoId = "song", title = songTitle, artist = artist, durationText = "3:28")),
        ).map { it.title }

    @Test
    fun aLabelsOfficialUploadIsFoundThoughYouTubeDoesNotCallItOne() {
        assertEquals(
            listOf("Irene Ntale - Nzenna Nzenna (Official Music Video)"),
            claimed(
                "Nzenna Nzenna", "Irene Ntale",
                row("Irene Ntale - Nzenna Nzenna (Official Music Video)", "Swangz Avenue • 670K views"),
                row("NZENNA NZENNA - IRENE NTALE", "Baravikoula Production"),
                row("Irene Ntale - Kabugo (Official Music Video)", "Swangz Avenue"),
                row("Nzenna Nzenna (Official Music Video)", "Somebody Else"),
                row("Irene Ntale - Nzenna Nzenna Official Dance Video", "Dancers"),
                row("Irene Ntale - Nzenna Nzenna (Official Lyric Video)", "Swangz Avenue"),
                row("Irene Ntale - Nzenna Nzenna (Official Remix Video)", "DJ Someone"),
            ),
        )
        assertEquals(
            listOf("Jay Sean - Deep End Official Music Video"),
            claimed("Deep End", "Jay Sean", row("Jay Sean - Deep End Official Music Video", "RayJay"),
                row("Jay Sean - Deep End (Lyrics)", "Gowri"), row("Fousheé - Deep End (Official Video)", "Fousheé")),
        )
        // The artist's own channel needs no claim; "Clip Officiel" is one.
        assertEquals(2, claimed("Papaoutai", "Stromae", row("Papaoutai", "Stromae"),
            row("Stromae - Papaoutai (Clip Officiel)", "Fan 9000"), row("Papaoutai", "Fan 9000")).size)
    }

    @Test
    fun officialVideosMayPrintTheTitleDifferentlyButNotNameAnotherTake() {
        fun ranked(songTitle: String, artist: String, vararg rows: Song) = TrackMatcher.rankedOfficialVideos(
            rows.toList(), TrackMatcher.targetOf(Song(videoId = "s", title = songTitle, artist = artist, durationText = "3:28")),
        ).map { it.title }
        assertEquals(
            listOf("Down (Album Version)", "Down (Official Video)"),
            ranked("Down", "Jay Sean", row("Down (Album Version)", "Jay Sean • 3M views"),
                row("Down (Official Video)", "Jay Sean"), row("Down (Remix)", "Jay Sean"), row("Down", "Shayne Ward")),
        )
        assertEquals(
            listOf("Turn Around (5, 4, 3, 2, 1) (Official Video)"),
            ranked("Turn Around", "Flo Rida", row("Turn Around (5, 4, 3, 2, 1) (Official Video)", "Flo Rida"),
                row("Whistle", "Flo Rida")),
        )
        assertEquals(emptyList(), ranked("Down (R3hab Remix)", "Jay Sean", row("Down", "Jay Sean")))
    }
}
