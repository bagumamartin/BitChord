package com.music.bitchord.data.scrobbling

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNull

/**
 * The retry decision tables of [ScrobbleRetry]: which failures are worth
 * waiting for and which are not. Pure functions of a status code, so they are
 * tested directly rather than through a scripted network.
 *
 * The tables are upstream's, and the reasoning is the part worth pinning: a
 * rejected credential can never be fixed by retrying, while a rate limit, a
 * timeout or a service outage can.
 */
class ScrobbleRetryClassifyTest {

    // ── Last.fm ───────────────────────────────────────────────────────────

    @Test
    fun lastFmSuccessIsSent() {
        assertIs<ScrobbleDelivery.Sent>(ScrobbleRetry.classifyLastFm(200))
    }

    @Test
    fun lastFmTransportFailureIsTransient() {
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyLastFm(LastFM.HTTP_TRANSPORT_FAILURE))
    }

    @Test
    fun lastFmRateLimitBacksOffFifteenMinutes() {
        val delivery = ScrobbleRetry.classifyLastFm(29)
        assertIs<ScrobbleDelivery.Transient>(delivery)
        assertEquals(15 * 60 * 1000L, delivery.retryAfterMs)
        assertEquals(15 * 60 * 1000L, (ScrobbleRetry.classifyLastFm(429) as ScrobbleDelivery.Transient).retryAfterMs)
    }

    @Test
    fun lastFmServerErrorsAreTransient() {
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyLastFm(408))
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyLastFm(500))
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyLastFm(503))
    }

    @Test
    fun lastFmTemporaryErrorCodesAreTransient() {
        // 8 operation failed, 11 service offline, 16 temporary error.
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyLastFm(8))
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyLastFm(11))
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyLastFm(16))
    }

    @Test
    fun lastFmAuthAndPermissionCodesArePermanent() {
        // 4 authentication failed, 9 invalid session key, 10 invalid API key,
        // 13 invalid method signature, 26 suspended API key.
        listOf(4, 9, 10, 13, 26).forEach { code ->
            assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyLastFm(code), "code $code")
        }
    }

    @Test
    fun lastFmOtherClientErrorsArePermanent() {
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyLastFm(400))
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyLastFm(403))
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyLastFm(404))
    }

    // ── ListenBrainz ──────────────────────────────────────────────────────

    @Test
    fun listenBrainzSuccessIsSent() {
        assertIs<ScrobbleDelivery.Sent>(ScrobbleRetry.classifyListenBrainz(200))
        assertIs<ScrobbleDelivery.Sent>(ScrobbleRetry.classifyListenBrainz(204))
    }

    @Test
    fun listenBrainzTransportFailureIsTransient() {
        assertIs<ScrobbleDelivery.Transient>(
            ScrobbleRetry.classifyListenBrainz(ListenBrainz.HTTP_TRANSPORT_FAILURE),
        )
    }

    @Test
    fun listenBrainzRateLimitBacksOffFifteenMinutes() {
        val delivery = ScrobbleRetry.classifyListenBrainz(429)
        assertIs<ScrobbleDelivery.Transient>(delivery)
        assertEquals(15 * 60 * 1000L, delivery.retryAfterMs)
    }

    @Test
    fun listenBrainzRejectedTokenIsPermanent() {
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyListenBrainz(401))
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyListenBrainz(403))
    }

    @Test
    fun listenBrainzServerErrorsAreTransient() {
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyListenBrainz(408))
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyListenBrainz(500))
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyListenBrainz(503))
    }

    @Test
    fun listenBrainzOtherClientErrorsArePermanent() {
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyListenBrainz(400))
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyListenBrainz(404))
    }

    @Test
    fun listenBrainzUnexpectedStatusesAreTransient() {
        // A redirect or an odd 2xx-adjacent answer says nothing about the
        // credential, so waiting is the safe reading.
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyListenBrainz(302))
    }

    // ── Resonance ─────────────────────────────────────────────────────────

    @Test
    fun resonanceSuccessIsSent() {
        assertIs<ScrobbleDelivery.Sent>(ScrobbleRetry.classifyResonance(200))
        assertIs<ScrobbleDelivery.Sent>(ScrobbleRetry.classifyResonance(201))
    }

    @Test
    fun resonanceTransportFailureIsTransient() {
        assertIs<ScrobbleDelivery.Transient>(
            ScrobbleRetry.classifyResonance(ResonanceManager.HTTP_TRANSPORT_FAILURE),
        )
    }

    @Test
    fun resonanceRateLimitBacksOffFifteenMinutes() {
        val delivery = ScrobbleRetry.classifyResonance(429)
        assertIs<ScrobbleDelivery.Transient>(delivery)
        assertEquals(15 * 60 * 1000L, delivery.retryAfterMs)
    }

    @Test
    fun resonanceRejectedCredentialsArePermanent() {
        // 401/403/404 all mean the server, username or API key is wrong —
        // retrying the same request cannot help.
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyResonance(401))
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyResonance(403))
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyResonance(404))
    }

    @Test
    fun resonanceMalformedListenIsPermanent() {
        assertIs<ScrobbleDelivery.Permanent>(ScrobbleRetry.classifyResonance(400))
    }

    @Test
    fun resonanceServerErrorsAreTransient() {
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyResonance(408))
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyResonance(500))
        assertIs<ScrobbleDelivery.Transient>(ScrobbleRetry.classifyResonance(503))
    }

    @Test
    fun transientDeliveriesCarryNoRetryAfterUnlessTheServiceNamedOne() {
        val delivery = ScrobbleRetry.classifyResonance(500)
        assertIs<ScrobbleDelivery.Transient>(delivery)
        assertNull(delivery.retryAfterMs)
    }
}
