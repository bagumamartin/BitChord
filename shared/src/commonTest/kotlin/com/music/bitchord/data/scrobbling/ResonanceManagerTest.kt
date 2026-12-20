package com.music.bitchord.data.scrobbling

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.time.Clock
import kotlin.time.ExperimentalTime

/**
 * Port of upstream's `ResonanceManagerTest`: the pure parts of the Resonance
 * service — server normalisation, URL shape, JSON escaping, the RFC 3339
 * timestamp and the scrobble threshold arithmetic. The network calls
 * themselves are exercised by the durable-queue tests with a scripted sender.
 */
@OptIn(ExperimentalTime::class)
class ResonanceManagerTest {

    @Test
    fun normalizeServerLeavesEmptyUnconfigured() {
        assertEquals("", ResonanceManager.normalizeServer(null))
        assertEquals("", ResonanceManager.normalizeServer(""))
        assertEquals("", ResonanceManager.normalizeServer("   "))
    }

    @Test
    fun normalizeServerAddsHttpsAndStripsTrailingSlash() {
        assertEquals("https://resonance.env.pm", ResonanceManager.normalizeServer("resonance.env.pm"))
        assertEquals("https://resonance.env.pm", ResonanceManager.normalizeServer("https://resonance.env.pm/"))
        assertEquals("http://localhost:8080", ResonanceManager.normalizeServer("http://localhost:8080"))
    }

    @Test
    fun normalizeServerRejectsNonHttpSchemesAndPaths() {
        assertEquals("", ResonanceManager.normalizeServer("ftp://example.com"))
        assertEquals("", ResonanceManager.normalizeServer("https://example.com/api/v1"))
        assertEquals("", ResonanceManager.normalizeServer("https://exa mple.com"))
    }

    @Test
    fun isConfiguredNeedsAllThree() {
        assertFalse(ResonanceManager.isConfigured("", "knucklehead", "key"))
        assertFalse(ResonanceManager.isConfigured("https://resonance.env.pm", "", "key"))
        assertFalse(ResonanceManager.isConfigured("https://resonance.env.pm", "knucklehead", ""))
        assertTrue(ResonanceManager.isConfigured("resonance.env.pm", "knucklehead", "key"))
    }

    @Test
    fun listensUrlCarriesTheUsername() {
        assertEquals(
            "https://resonance.env.pm/api/v1/users/knucklehead/listens",
            ResonanceManager.listensUrl("https://resonance.env.pm/", "knucklehead"),
        )
    }

    @Test
    fun usernamePathSegmentIsEncoded() {
        assertEquals(
            "https://resonance.env.pm/api/v1/users/a+b/listens",
            ResonanceManager.listensUrl("resonance.env.pm", "a b"),
        )
    }

    @Test
    fun controlCharactersSurviveJsonEscaping() {
        val value = "line1\rline2\tTabbed\\path\"quoted\"\u0001"
        val parsed = Json.parseToJsonElement(
            "{\"track\":\"${ResonanceManager.escapeJson(value)}\"}",
        ).jsonObject.getValue("track").jsonPrimitive.content
        assertEquals(value, parsed)
    }

    @Test
    fun listenedAtIsRfc3339() {
        assertEquals("2026-01-01T00:00:00Z", ResonanceManager.listenedAtIso(1_767_225_600L))
    }

    @Test
    fun iso8601MatchesKnownInstants() {
        // Vectors cross-checked against the platform date libraries, including
        // the 2000 leap day and a pre-2005 instant the clamp would replace.
        assertEquals("1970-01-01T00:00:00Z", ResonanceManager.iso8601Utc(0L))
        assertEquals("2000-02-29T00:00:00Z", ResonanceManager.iso8601Utc(951_782_400L))
        assertEquals("2002-10-01T00:00:00Z", ResonanceManager.iso8601Utc(1_033_430_400L))
        assertEquals("2023-11-14T22:13:20Z", ResonanceManager.iso8601Utc(1_700_000_000L))
        assertEquals("2026-01-02T01:01:01Z", ResonanceManager.iso8601Utc(1_767_315_661L))
    }

    @Test
    fun implausibleTimestampsClampToNow() {
        // Deterministic half: the caller-supplied clock is used verbatim.
        assertEquals(
            "2026-01-01T00:00:00Z",
            ResonanceManager.listenedAtIso(0L, nowSeconds = 1_767_225_600L),
        )
        // Real-clock half: within a couple of seconds of the wall clock.
        val before = Clock.System.now().epochSeconds
        val iso = ResonanceManager.listenedAtIso(0L)
        val after = Clock.System.now().epochSeconds
        val candidates = (before - 1..after + 1).map { ResonanceManager.iso8601Utc(it) }.toSet()
        assertTrue(iso in candidates, "clamped listened_at $iso not near now ($before..$after)")
    }

    @Test
    fun thresholdDefaultsTo45Percent() {
        assertEquals(100_800L, ResonanceManager.thresholdMs(224_000L, 45))
    }

    @Test
    fun thresholdHonorsTheChosenPercent() {
        assertEquals(200_000L, ResonanceManager.thresholdMs(200_000L, 100))
        assertEquals(20_000L, ResonanceManager.thresholdMs(200_000L, 10))
    }

    @Test
    fun thresholdClampsOutOfRangePercents() {
        assertEquals(200_000L, ResonanceManager.thresholdMs(200_000L, 150))
        assertEquals(2_000L, ResonanceManager.thresholdMs(200_000L, 0))
    }

    @Test
    fun thresholdIsUnknownWithoutADuration() {
        assertEquals(-1L, ResonanceManager.thresholdMs(0L, 45))
        assertEquals(-1L, ResonanceManager.thresholdMs(-5L, 45))
    }
}
