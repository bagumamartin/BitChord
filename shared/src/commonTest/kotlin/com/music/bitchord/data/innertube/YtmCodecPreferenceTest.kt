package com.music.bitchord.data.innertube

import com.music.bitchord.data.settings.YtmCodecPreference
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertTrue

/**
 * Issue 25: the Auto/Opus/AAC codec preference for YouTube Music renditions.
 *
 * The preference reshapes how [StreamResolver.rankForPlayback] orders the
 * formats a player response carried, without ever widening the connection's
 * data budget. The resolver's cache key carries the preference so two
 * listeners (or one listener after a settings change) never share a URL minted
 * under a different codec choice.
 */
class YtmCodecPreferenceTest {

    /** A response with both codec families at several bitrates, like a Premium account sees. */
    private val premiumResponse = Json.parseToJsonElement("""
        {"streamingData":{"adaptiveFormats":[
          {"itag":140,"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"url":"https://example.com/aac-128"},
          {"itag":141,"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":256000,"url":"https://example.com/aac-256"},
          {"itag":250,"mimeType":"audio/webm; codecs=\"opus\"","bitrate":70000,"url":"https://example.com/opus-70"},
          {"itag":251,"mimeType":"audio/webm; codecs=\"opus\"","bitrate":160000,"url":"https://example.com/opus-160"}
        ]}}
    """).jsonObject

    // ── Ranking ──────────────────────────────────────────────────────────

    @Test fun autoPrefersHighestBitrateWithinBudget() {
        val ranked = StreamResolver.rankForPlayback(premiumResponse, Int.MAX_VALUE,
            signatureBroken = false, codecPreference = YtmCodecPreference.AUTO)
        assertEquals("https://example.com/aac-256", ranked.first().url)
    }

    @Test fun autoPrefersOpusOnlyWhenBitratesTie() {
        val tied = Json.parseToJsonElement("""
            {"streamingData":{"adaptiveFormats":[
              {"itag":141,"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":256000,"url":"https://example.com/aac-256"},
              {"itag":251,"mimeType":"audio/webm; codecs=\"opus\"","bitrate":256000,"url":"https://example.com/opus-256"}
            ]}}
        """).jsonObject
        val ranked = StreamResolver.rankForPlayback(tied, Int.MAX_VALUE,
            signatureBroken = false, codecPreference = YtmCodecPreference.AUTO)
        assertEquals("https://example.com/opus-256", ranked.first().url)
    }

    @Test fun opusPreferencePutsOpusFirstRegardlessOfBitrate() {
        val ranked = StreamResolver.rankForPlayback(premiumResponse, Int.MAX_VALUE,
            signatureBroken = false, codecPreference = YtmCodecPreference.OPUS)
        assertTrue(ranked.first().mimeType.contains("opus", ignoreCase = true))
        // Among Opus, highest bitrate first.
        assertEquals("https://example.com/opus-160", ranked.first().url)
    }

    @Test fun aacPreferencePutsAacFirstRegardlessOfBitrate() {
        val ranked = StreamResolver.rankForPlayback(premiumResponse, Int.MAX_VALUE,
            signatureBroken = false, codecPreference = YtmCodecPreference.AAC)
        assertTrue(ranked.first().mimeType.contains("mp4a", ignoreCase = true))
        // Among AAC, highest bitrate first.
        assertEquals("https://example.com/aac-256", ranked.first().url)
    }

    @Test fun codecPreferenceNeverWidensTheDataBudget() {
        // A 64kbps ceiling excludes everything here regardless of codec preference.
        for (pref in YtmCodecPreference.entries) {
            assertTrue(StreamResolver.rankForPlayback(premiumResponse, 64,
                signatureBroken = false, codecPreference = pref).isEmpty(),
                "$pref must not authorize an over-budget stream")
        }
        // A 128kbps ceiling admits only the 128 AAC and 70 Opus.
        val opusRanked = StreamResolver.rankForPlayback(premiumResponse, 128,
            signatureBroken = false, codecPreference = YtmCodecPreference.OPUS)
        assertEquals("https://example.com/opus-70", opusRanked.first().url)
        val aacRanked = StreamResolver.rankForPlayback(premiumResponse, 128,
            signatureBroken = false, codecPreference = YtmCodecPreference.AAC)
        assertEquals("https://example.com/aac-128", aacRanked.first().url)
    }

    @Test fun budgetUsesExactBitrateInsteadOfTruncatedKbps() {
        val edge = Json.parseToJsonElement("""
            {"streamingData":{"adaptiveFormats":[
              {"itag":141,"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128001,"url":"https://example.com/aac-over"},
              {"itag":251,"mimeType":"audio/webm; codecs=\"opus\"","bitrate":128000,"url":"https://example.com/opus-exact"}
            ]}}
        """).jsonObject
        val ranked = StreamResolver.rankForPlayback(edge, 128,
            signatureBroken = false, codecPreference = YtmCodecPreference.AUTO)
        assertEquals(listOf("https://example.com/opus-exact"), ranked.map { it.url })
        assertTrue(StreamResolver.rankForPlayback(edge, 127,
            signatureBroken = false, codecPreference = YtmCodecPreference.AUTO).isEmpty())
    }

    @Test fun opusPreferenceFallsBackToAacWhenNoOpusIsWithinBudget() {
        // Only AAC formats within a 200kbps ceiling that excludes all Opus.
        val aacOnly = Json.parseToJsonElement("""
            {"streamingData":{"adaptiveFormats":[
              {"itag":140,"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"url":"https://example.com/aac-128"},
              {"itag":141,"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":256000,"url":"https://example.com/aac-256"}
            ]}}
        """).jsonObject
        val ranked = StreamResolver.rankForPlayback(aacOnly, 200,
            signatureBroken = false, codecPreference = YtmCodecPreference.OPUS)
        assertEquals("https://example.com/aac-128", ranked.first().url)
    }

    @Test fun brokenCipherSolverStillPrefersUncipheredWithinBudget() {
        val ciphered = Json.parseToJsonElement("""
            {"streamingData":{"adaptiveFormats":[
              {"itag":251,"mimeType":"audio/webm; codecs=\"opus\"","bitrate":160000,"signatureCipher":"abc"},
              {"itag":140,"mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":128000,"url":"https://example.com/aac-128"}
            ]}}
        """).jsonObject
        // With a broken solver the unciphered AAC wins even under an Opus preference,
        // because the ciphered Opus cannot be unlocked.
        val ranked = StreamResolver.rankForPlayback(ciphered, Int.MAX_VALUE,
            signatureBroken = true, codecPreference = YtmCodecPreference.OPUS)
        assertEquals("https://example.com/aac-128", ranked.first().url)
    }

    // ── Cache key carries the preference ─────────────────────────────────

    @Test fun cacheKeySeparatesCodecPreferences() = runTest {
        val extract = StreamResolver.extraction
        val rebuild = StreamResolver.rebuild
        try {
            StreamResolver.rebuild = {}
            Innertube.cookie = null
            StreamResolver.onSessionChanged()
            val seen = mutableListOf<YtmCodecPreference>()
            StreamResolver.extraction = { id, _, codec ->
                seen += codec
                StreamResolver.ResolvedStream("https://media.invalid/$id-$codec", 128, "audio/mp4", emptyMap())
            }
            val auto = StreamResolver.resolve("track", Int.MAX_VALUE, YtmCodecPreference.AUTO)!!
            val opus = StreamResolver.resolve("track", Int.MAX_VALUE, YtmCodecPreference.OPUS)!!
            val aac = StreamResolver.resolve("track", Int.MAX_VALUE, YtmCodecPreference.AAC)!!
            assertNotEquals(auto.url, opus.url)
            assertNotEquals(opus.url, aac.url)
            assertEquals(listOf(YtmCodecPreference.AUTO, YtmCodecPreference.OPUS, YtmCodecPreference.AAC), seen)
            // Each preference caches independently: asking again does not re-extract.
            StreamResolver.resolve("track", Int.MAX_VALUE, YtmCodecPreference.AUTO)
            StreamResolver.resolve("track", Int.MAX_VALUE, YtmCodecPreference.OPUS)
            assertEquals(3, seen.size)
        } finally {
            StreamResolver.extraction = extract
            StreamResolver.rebuild = rebuild
            Innertube.cookie = null
            StreamResolver.onSessionChanged()
        }
    }

    @Test fun samePreferenceAndCeilingSharesOneExtraction() = runTest {
        val extract = StreamResolver.extraction
        val rebuild = StreamResolver.rebuild
        try {
            StreamResolver.rebuild = {}
            Innertube.cookie = null
            StreamResolver.onSessionChanged()
            var requests = 0
            StreamResolver.extraction = { id, _, _ ->
                requests++
                StreamResolver.ResolvedStream("https://media.invalid/$id", 128, "audio/mp4", emptyMap())
            }
            StreamResolver.resolve("track", 128, YtmCodecPreference.OPUS)
            StreamResolver.resolve("track", 128, YtmCodecPreference.OPUS)
            assertEquals(1, requests)
            // A different ceiling is a different question, as before.
            StreamResolver.resolve("track", 64, YtmCodecPreference.OPUS)
            assertEquals(2, requests)
        } finally {
            StreamResolver.extraction = extract
            StreamResolver.rebuild = rebuild
            Innertube.cookie = null
            StreamResolver.onSessionChanged()
        }
    }
}
