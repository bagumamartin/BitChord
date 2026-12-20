package com.music.bitchord.data.canvas

import kotlin.test.*

/**
 * Tests for the expanded candidate title gate ([titlesMatchForCanvas]) and
 * the candidate metadata carried on [CanvasArtworkDto]. The gate must let
 * feat./remaster/version-suffixed candidates through to the Swift-side
 * confidence matcher without letting plainly different titles collide.
 */
class CanvasTitleMatchTest {

    @Test fun exactTitleMatches() {
        assertTrue(titlesMatchForCanvas("Starboy", "Starboy"))
    }

    @Test fun featCreditIsStripped() {
        assertTrue(titlesMatchForCanvas("Song (feat. Guest)", "Song"))
        assertTrue(titlesMatchForCanvas("Song feat. Guest", "Song"))
    }

    @Test fun versionSuffixExtendsTitle() {
        assertTrue(titlesMatchForCanvas("Song (Live at Wembley)", "Song"))
        assertTrue(titlesMatchForCanvas("Song - Live at Wembley", "Song (Live)"))
        assertTrue(titlesMatchForCanvas("Song (2011 Remaster)", "Song"))
        assertTrue(titlesMatchForCanvas("Song (Deluxe)", "Song"))
    }

    @Test fun plainContinuationDoesNotMatch() {
        assertFalse(titlesMatchForCanvas("I Live More", "I Live"),
            "An ordinary word extending the title is a different song")
        assertFalse(titlesMatchForCanvas("Song Two", "Song One"))
        assertFalse(titlesMatchForCanvas("Love Story", "Love"))
    }

    @Test fun titleStartingWithVersionWordSurvives() {
        assertTrue(titlesMatchForCanvas("Live Your Life", "Live Your Life"))
        assertFalse(titlesMatchForCanvas("Live Your Life", "Live"))
    }

    @Test fun dtoMatchGateUsesExpandedTitleKey() {
        val dto = CanvasArtworkDto(
            url = "https://video.invalid/loop.mp4",
            title = "Song (feat. Guest)",
            artist = "Primary, Guest",
            source = "apple",
        )
        assertTrue(dto.matches("Song", "Primary", null),
            "A feat.-suffixed candidate must reach the Swift-side matcher")
    }

    @Test fun dtoMatchGateStillRejectsDifferentTitles() {
        val dto = CanvasArtworkDto(
            url = "https://video.invalid/loop.mp4",
            title = "Different Song",
            artist = "Primary",
            source = "apple",
        )
        assertFalse(dto.matches("Song", "Primary", null))
    }

    @Test fun candidateMetadataDefaultsToNull() {
        val dto = CanvasArtworkDto(url = "https://video.invalid/loop.mp4", source = "SPOTIFY")
        assertNull(dto.durationMs)
        assertNull(dto.trackId)
    }
}
