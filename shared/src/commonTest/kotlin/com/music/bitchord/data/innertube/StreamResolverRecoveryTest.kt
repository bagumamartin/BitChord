package com.music.bitchord.data.innertube

import kotlinx.coroutines.*
import kotlinx.coroutines.test.runTest
import com.music.bitchord.data.http.Http
import com.music.bitchord.data.http.ProbeResult
import com.music.bitchord.data.http.RawHttpBytes
import kotlin.test.*

/** The production resolver shell around upstream extraction, with synthetic media. */
class StreamResolverRecoveryTest {
    private suspend fun fixture(body: suspend () -> Unit) {
        val extract = StreamResolver.extraction
        val rebuild = StreamResolver.rebuild
        val probe = StreamResolver.sustainedProbe
        try {
            StreamResolver.rebuild = {}
            StreamResolver.sustainedProbe = { url, headers -> Http.probe(url, headers) }
            StreamResolver.resetSustainedTrustForTest()
            UpstreamPlaybackExtractor.resetRefusalsForTest()
            Innertube.cookie = null
            StreamResolver.onSessionChanged()
            body()
        } finally {
            StreamResolver.extraction = extract
            StreamResolver.rebuild = rebuild
            StreamResolver.sustainedProbe = probe
            StreamResolver.resetSustainedTrustForTest()
            UpstreamPlaybackExtractor.resetRefusalsForTest()
            Innertube.cookie = null; StreamResolver.onSessionChanged()
        }
    }
    private fun stream(id: String) = StreamResolver.ResolvedStream(
        "https://media.invalid/$id", 128, "audio/mp4", mapOf("User-Agent" to "synthetic-profile"))

    @Test
    fun webmRequiresSegmentAtDeclaredHeaderEnd() {
        val bytes = ByteArray(MIN_FIRST_RANGE_BYTES)
        val response = RawHttpBytes(206, bytes, "audio/webm")
        assertFailsWith<InvalidFirstMediaRangeException> { validateFirstMediaRange(response) }
        byteArrayOf(0x1a, 0x45, 0xdf.toByte(), 0xa3.toByte(), 0x40, 2, 0, 0,
            0x18, 0x53, 0x80.toByte(), 0x67).copyInto(bytes)
        assertContentEquals(bytes, validateFirstMediaRange(response))
        bytes[5] = 3
        assertFailsWith<InvalidFirstMediaRangeException> { validateFirstMediaRange(response) }
        bytes[4] = 0x01
        bytes[5] = 0xff.toByte()
        assertFailsWith<InvalidFirstMediaRangeException> { validateFirstMediaRange(response) }
    }

    @Test fun openingRangeMustBePartialMediaAndCannotAcceptTruncatedFullBody() {
        val bytes = ByteArray(MIN_FIRST_RANGE_BYTES) { 7 }
        assertContentEquals(bytes, validateFirstMediaRange(RawHttpBytes(206, bytes, "audio/mp4")))
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(403, bytes, "text/html"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, bytes, "text/html"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, bytes, "application/json"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, bytes, "video/mp4"), "audio/mp4")
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, null, "audio/mp4"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, ByteArray(0), "audio/mp4"))
        }
        assertFailsWith<InvalidFirstMediaRangeException> {
            validateFirstMediaRange(RawHttpBytes(206, ByteArray(1_024), "audio/mp4"))
        }
    }

    @Test fun aFailedTrackIsAskedForAgainOnlyOnARebuiltSessionAndRebuildsAreSpaced() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            var attempts = 0; var rebuilds = 0
            StreamResolver.extraction = { _, _, _ -> attempts++; throw IllegalStateException("refused") }
            StreamResolver.rebuild = { rebuilds++ }
            repeat(3) { assertFailsWith<IllegalStateException> { StreamResolver.resolve("track") } }
            assertEquals(1, attempts)
            StreamResolver.rebuildSession("track")
            repeat(3) { assertFailsWith<IllegalStateException> { StreamResolver.resolve("track") } }
            assertEquals(2, attempts)
            StreamResolver.rebuildSession("track")
            assertFailsWith<IllegalStateException> { StreamResolver.resolve("track") }
            assertEquals(2, attempts)
            assertEquals(1, rebuilds)
            // Another track is its own question.
            assertFailsWith<IllegalStateException> { StreamResolver.resolve("other") }
            assertEquals(3, attempts)
        }
    }

    @Test fun resolutionReturnsUrlWithoutASeparateMediaProbe() = runTest {
        fixture {
            var attempts = 0
            StreamResolver.extraction = { _, _, _ -> attempts++; stream("direct") }
            val first = StreamResolver.resolve("track")!!
            val cached = StreamResolver.resolve("track")!!
            assertEquals("https://media.invalid/direct", first.url)
            assertEquals(first, cached)
            assertEquals(1, attempts)
        }
    }
    @Test fun distinctTracksResolveIndependently() = runTest {
        fixture {
            var attempts = 0
            StreamResolver.extraction = { id, _, _ -> attempts++; stream(id) }
            assertNotNull(StreamResolver.resolve("bad"))
            assertEquals(1, attempts)
            assertNotNull(StreamResolver.resolve("good"))
            assertEquals(2, attempts)
        }
    }
    @Test fun duplicateRequestsShareOneExtraction() = runTest {
        fixture {
            var requests = 0
            val entered = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
            StreamResolver.extraction = { id, _, _ -> requests++; entered.complete(Unit); release.await(); stream(id) }
            val first = async { StreamResolver.resolve("shared") }
            entered.await()
            val second = async { StreamResolver.resolve("shared") }
            yield(); release.complete(Unit)
            assertEquals(first.await(), second.await()); assertEquals(1, requests)
        }
    }
    @Test fun cancellingOneListenerDoesNotCancelAnother() = runTest {
        fixture {
            val entered = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
            StreamResolver.extraction = { id, _, _ -> entered.complete(Unit); release.await(); stream(id) }
            val first = async { StreamResolver.resolve("shared") }; entered.await()
            val second = async { StreamResolver.resolve("shared") }; yield()
            first.cancelAndJoin(); release.complete(Unit)
            assertNotNull(second.await())
        }
    }
    @Test fun abandonedSelectionCancelsItsExtraction() = runTest {
        fixture {
            val entered = CompletableDeferred<Unit>(); val cancelled = CompletableDeferred<Unit>()
            StreamResolver.extraction = { _, _, _ ->
                try { entered.complete(Unit); awaitCancellation() }
                finally { cancelled.complete(Unit) }
            }
            val selection = async { StreamResolver.resolve("abandoned") }; entered.await()
            selection.cancelAndJoin(); withContext(Dispatchers.Default) { withTimeout(3000) { cancelled.await() } }
        }
    }
    @Test fun accountSwitchRejectsObsoleteResponseAndDoesNotRetainIt() = runTest {
        fixture {
            StreamResolver.extraction = { id, _, _ ->
                Innertube.cookie = "SAPISID=synthetic-new-account"; stream(id)
            }
            assertFailsWith<CancellationException> { StreamResolver.resolve("switch") }
            StreamResolver.extraction = { id, _, _ -> stream("new-$id") }
            assertTrue(StreamResolver.resolve("switch")!!.url.endsWith("new-switch"))
        }
    }
    @Test fun tailRefusalInvalidatesOnlyIssuedTrackUrl() = runTest {
        fixture {
            var reads = 0
            StreamResolver.extraction = { id, _, _ -> stream("$id-${++reads}") }
            val original = StreamResolver.resolve("track")!!
            val other = StreamResolver.resolve("other")!!
            StreamResolver.onPlaybackRefused(original.url, 403)
            assertEquals(other, StreamResolver.resolve("other"))
            assertNotEquals(original.url, StreamResolver.resolve("track")!!.url)
            assertEquals(3, reads)
        }
    }

    @Test fun sustainedRangeRefusalSetsProfileAsideAndRetriesAnother() = runTest {
        fixture {
            val refusedUrl = "https://rr1---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_VR"
            val goodUrl = "https://rr2---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_MUSIC"
            var reads = 0
            StreamResolver.extraction = { _, _, _ ->
                val url = if (++reads == 1) refusedUrl else goodUrl
                StreamResolver.ResolvedStream(url, 128, "audio/mp4", emptyMap(), clientName = "PROFILE_$reads")
            }
            UpstreamPlaybackExtractor.rememberIssued(refusedUrl, "track", "ANDROID_VR")
            UpstreamPlaybackExtractor.rememberIssued(goodUrl, "track", "ANDROID_MUSIC")
            var probes = 0
            StreamResolver.sustainedProbe = { url, _ ->
                probes++
                if (url == refusedUrl) ProbeResult(403, "text/html", false)
                else ProbeResult(206, "audio/mp4", true)
            }
            val resolved = StreamResolver.resolve("track")!!
            assertEquals(goodUrl, resolved.url)
            assertEquals(2, reads)
            assertEquals(2, probes)
            assertTrue(UpstreamPlaybackExtractor.isExcludedForTest("track", "ANDROID_VR"))
        }
    }

    @Test fun sustainedRangeSuccessIsTrustedPerProfileAndNotProbedAgain() = runTest {
        fixture {
            val urlA = "https://rr1---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_MUSIC"
            val urlB = "https://rr2---sn.googlevideo.com/videoplayback?itag=251&clen=2000000&c=ANDROID_MUSIC"
            var probes = 0
            StreamResolver.sustainedProbe = { _, _ -> probes++; ProbeResult(206, "audio/webm", true) }
            StreamResolver.extraction = { id, _, _ ->
                val url = if (id == "a") urlA else urlB
                StreamResolver.ResolvedStream(url, 128, "audio/mp4", emptyMap(), clientName = "ANDROID_MUSIC")
            }
            UpstreamPlaybackExtractor.rememberIssued(urlA, "a", "ANDROID_MUSIC")
            UpstreamPlaybackExtractor.rememberIssued(urlB, "b", "ANDROID_MUSIC")
            assertNotNull(StreamResolver.resolve("a"))
            assertNotNull(StreamResolver.resolve("b"))
            assertEquals(1, probes)
        }
    }

    @Test fun sustainedRefusalDoesNotTrustA200ThatIgnoredTheRange() = runTest {
        fixture {
            val url = "https://rr1---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_MUSIC"
            var probes = 0
            StreamResolver.sustainedProbe = { _, _ -> probes++; ProbeResult(200, "audio/mp4", true) }
            StreamResolver.extraction = { _, _, _ ->
                StreamResolver.ResolvedStream(url, 128, "audio/mp4", emptyMap(), clientName = "ANDROID_MUSIC")
            }
            UpstreamPlaybackExtractor.rememberIssued(url, "track", "ANDROID_MUSIC")
            assertNotNull(StreamResolver.resolve("track"))
            assertEquals(1, probes)
            // Not marked trusted: a different track on the same profile probes again.
            StreamResolver.forgetPlaybackUrl("track")
            StreamResolver.extraction = { _, _, _ ->
                StreamResolver.ResolvedStream(
                    "https://rr2---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_MUSIC",
                    128, "audio/mp4", emptyMap(), clientName = "ANDROID_MUSIC",
                )
            }
            assertNotNull(StreamResolver.resolve("other"))
            assertEquals(2, probes)
        }
    }

    /** Issue 30: every signed-in client refuses past the first megabyte; the anonymous one does not. */
    @Test fun anAccountWhoseLinksAreAllRefusedStillPlays() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            fun url(profile: String, id: String) =
                "https://rr1---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&id=$id&p=$profile"
            fun issue(profile: String, id: String) =
                StreamResolver.ResolvedStream(url(profile, id), 128, "audio/mp4", emptyMap(), clientName = profile)
                    .also { UpstreamPlaybackExtractor.rememberIssued(it.url, id, profile) }
            val account = (1..4).flatMap { listOf("CLIENT${it}__nopo", "CLIENT${it}__po") }
            var asked = 0
            StreamResolver.extraction = { id, ceiling, codec ->
                UpstreamPlaybackExtractor.extractWithPaths(
                    id, ceiling, codec, authenticated = true,
                    accountRefused = UpstreamPlaybackExtractor.accountRefused(id),
                    cleanVision = { video, _, _ -> issue(CleanVisionClient.PROFILE, video) },
                    vendor = { video, _, _ ->
                        asked++
                        account.firstOrNull { !UpstreamPlaybackExtractor.isExcludedForTest(video, it) }?.let { issue(it, video) }
                    },
                )
            }
            StreamResolver.sustainedProbe = { link, _ ->
                if (link.endsWith(CleanVisionClient.PROFILE)) ProbeResult(206, "audio/mp4", true)
                else ProbeResult(403, "text/html", false)
            }
            repeat(4) { assertEquals(CleanVisionClient.PROFILE, StreamResolver.resolve("song$it")?.clientName) }
            // Three songs teach it; the fourth pays nothing.
            assertEquals(6, asked)
        }
    }

    @Test fun threeDistinctRefusedTracksStandAProfileDownEverywhere() = runTest {
        fixture {
            val profile = "ANDROID_VR"
            repeat(3) { track ->
                val url = "https://rr$track---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_VR"
                UpstreamPlaybackExtractor.rememberIssued(url, "track$track", profile)
                StreamResolver.onPlaybackRefused(url, 403)
            }
            // The demotion is cross-track: a track that has never been refused
            // must not start on a profile three others just failed on.
            assertTrue(UpstreamPlaybackExtractor.isExcludedForTest("unplayed", profile))
        }
    }

    @Test fun oneTrackRepeatedlyRefusedDoesNotStandAProfileDown() = runTest {
        fixture {
            val profile = "ANDROID_VR"
            val url = "https://rr1---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_VR"
            repeat(3) {
                UpstreamPlaybackExtractor.rememberIssued(url, "solo", profile)
                StreamResolver.onPlaybackRefused(url, 403)
            }
            // A single track's refusals are the per-track exclusion's job.
            assertFalse(UpstreamPlaybackExtractor.isExcludedForTest("other", profile))
            assertTrue(UpstreamPlaybackExtractor.isExcludedForTest("solo", profile))
        }
    }

    @Test fun aServedSustainedRangeRestoresAStoodDownProfile() = runTest {
        fixture {
            val profile = "ANDROID_VR"
            repeat(2) { track ->
                val url = "https://rr$track---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_VR"
                UpstreamPlaybackExtractor.rememberIssued(url, "track$track", profile)
                StreamResolver.onPlaybackRefused(url, 403)
            }
            UpstreamPlaybackExtractor.onSustainedVerified(profile)
            repeat(2) { track ->
                val url = "https://r$track---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_VR"
                UpstreamPlaybackExtractor.rememberIssued(url, "fresh$track", profile)
                StreamResolver.onPlaybackRefused(url, 403)
            }
            // The verified range cleared the memory; two refusals are not three.
            assertFalse(UpstreamPlaybackExtractor.isExcludedForTest("other", profile))
        }
    }

    @Test fun midStreamRefusalExcludesProfileAcrossRebuild() = runTest {
        fixture {
            val url = "https://rr1---sn.googlevideo.com/videoplayback?itag=140&clen=2000000&c=ANDROID_VR"
            UpstreamPlaybackExtractor.rememberIssued(url, "track", "ANDROID_VR")
            StreamResolver.onPlaybackRefused(url, 403)
            assertTrue(UpstreamPlaybackExtractor.isExcludedForTest("track", "ANDROID_VR"))
            StreamResolver.rebuild = {}
            StreamResolver.rebuildSession("track")
            assertTrue(UpstreamPlaybackExtractor.isExcludedForTest("track", "ANDROID_VR"))
        }
    }
    @Test fun bitrateRequestsAreNotCoalescedAcrossDifferentCeilings() = runTest {
        fixture {
            val ceilings = mutableListOf<Int>()
            StreamResolver.extraction = { id, ceiling, _ -> ceilings += ceiling; stream("$id-$ceiling") }
            assertNotEquals(StreamResolver.resolve("quality", 64), StreamResolver.resolve("quality", Int.MAX_VALUE))
            assertEquals(listOf(64, Int.MAX_VALUE), ceilings)
        }
    }

    @Test fun explicitRecoveryClearsFailureMemoryBeforeRetrying() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            var attempts = 0
            StreamResolver.extraction = { id, _, _ ->
                attempts++
                if (attempts == 1) throw IllegalStateException("refused") else stream(id)
            }
            assertFailsWith<IllegalStateException> { StreamResolver.resolve("track") }
            StreamResolver.forgetPlaybackUrl("track")
            assertEquals("https://media.invalid/track", StreamResolver.resolve("track")?.url)
            assertEquals(2, attempts)
        }
    }

    @Test fun rebuildCancelsObsoleteFlightBeforeFreshResolution() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            val entered = CompletableDeferred<Unit>()
            val cancelled = CompletableDeferred<Unit>()
            StreamResolver.extraction = { _, _, _ ->
                try {
                    entered.complete(Unit)
                    awaitCancellation()
                } finally {
                    cancelled.complete(Unit)
                }
            }
            val obsolete = async { StreamResolver.resolve("track") }
            entered.await()
            StreamResolver.rebuildSession("track")
            assertFailsWith<CancellationException> { obsolete.await() }
            withContext(Dispatchers.Default) { withTimeout(3_000) { cancelled.await() } }
            StreamResolver.extraction = { id, _, _ -> stream("fresh-$id") }
            assertEquals("https://media.invalid/fresh-track", StreamResolver.resolve("track")?.url)
        }
    }

    private fun refused(vararg outcomes: String) = com.metrolist.innertubex.extraction.StreamResolveException(
        reason = com.metrolist.innertubex.extraction.StreamResolveException.Reason.NO_PLAYABLE_STREAM,
        message = "No playable stream found for this track.",
        diagnostics = com.metrolist.innertubex.extraction.StreamDiagnostics(
            attempts = outcomes.mapIndexed { i, outcome ->
                com.metrolist.innertubex.extraction.StreamAttemptDiagnostic("CLIENT$i", null, "ua", outcome)
            },
            usedAuthenticatedWatchPage = true,
        ),
    )

    /** Issue 17: a signed-in failure that wasn't a bot check must not be reported as one. */
    @Test fun signedInFailureWithoutLoginRequiredIsNotABotCheck() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            StreamResolver.extraction = { _, _, _ ->
                throw refused("selection:po_token", "playability:UNPLAYABLE", "request:IOException")
            }
            val error = assertFails { StreamResolver.resolve("signed-in-miss") }
            assertIs<com.metrolist.innertubex.extraction.StreamResolveException>(error)
            // And nothing is held back afterwards: the next track is asked for.
            var asked = false
            StreamResolver.extraction = { id, _, _ -> asked = true; stream(id) }
            assertNotNull(StreamResolver.resolve("next"))
            assertTrue(asked)
        }
    }

    @Test fun signedInBotCheckSaysSoWithoutAskingToSignIn() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            StreamResolver.extraction = { _, _, _ ->
                throw refused("playability:LOGIN_REQUIRED", "playability:LOGIN_REQUIRED")
            }
            val error = assertFailsWith<StreamResolver.BotCheckException> { StreamResolver.resolve("challenged") }
            assertTrue(error.message!!.contains("even signed in"))
        }
    }

    private suspend fun cleanClientSays(reason: String, body: suspend () -> Unit) {
        val mint = CleanVisionClient.mintVisitor
        val transport = CleanVisionClient.transport
        try {
            CleanVisionClient.mintVisitor = { "visitor" }
            CleanVisionClient.transport = { _, _ ->
                """{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"$reason"}}"""
            }
            body()
        } finally {
            CleanVisionClient.mintVisitor = mint
            CleanVisionClient.transport = transport
            CleanVisionClient.forgetVisitor()
        }
    }

    /** Issue 37: on a challenged network the other clients answer a bare ERROR. */
    @Test fun mixedRefusalsOnAChallengedNetworkAreABotCheckUntilTheNetworkChanges() = runTest {
        fixture {
            cleanClientSays("Sign in to confirm you\u2019re not a bot") {
                var asked = 0
                StreamResolver.extraction = { id, ceiling, _ ->
                    asked++
                    CleanVisionClient.resolve(id, ceiling)
                    throw refused("playability:ERROR", "po_token_unavailable")
                }
                assertFailsWith<StreamResolver.BotCheckException> { StreamResolver.resolve("guest-one") }
                // The next track is answered without another request.
                assertFailsWith<StreamResolver.BotCheckException> { StreamResolver.resolve("guest-two") }
                assertEquals(1, asked)
                StreamResolver.onNetworkChanged()
                StreamResolver.extraction = { id, _, _ -> stream(id) }
                assertNotNull(StreamResolver.resolve("guest-one"))
            }
        }
    }

    @Test fun anAccountRefusedOnTwoTracksAfterARebuildIsBotCheckedButOneTrackIsNot() = runTest {
        fixture {
            Innertube.cookie = "SAPISID=synthetic"
            cleanClientSays("Sign in to confirm you\u2019re not a bot") {
                StreamResolver.extraction = { id, ceiling, _ ->
                    CleanVisionClient.resolve(id, ceiling)
                    throw refused("playability:ERROR", "playability:ERROR")
                }
                assertIs<com.metrolist.innertubex.extraction.StreamResolveException>(
                    assertFails { StreamResolver.resolve("account-one") })
                StreamResolver.rebuildSession("account-one")
                assertIs<com.metrolist.innertubex.extraction.StreamResolveException>(
                    assertFails { StreamResolver.resolve("account-one") })
                val error = assertFailsWith<StreamResolver.BotCheckException> { StreamResolver.resolve("account-two") }
                assertTrue(error.message!!.contains("even signed in"))
            }
        }
    }

    @Test fun anAgeGateIsNotABotCheck() = runTest {
        fixture {
            cleanClientSays("Sign in to confirm your age") {
                StreamResolver.extraction = { id, ceiling, _ ->
                    CleanVisionClient.resolve(id, ceiling)
                    throw refused("playability:ERROR")
                }
                assertIs<com.metrolist.innertubex.extraction.StreamResolveException>(
                    assertFails { StreamResolver.resolve("age-gated") })
            }
        }
    }
}
