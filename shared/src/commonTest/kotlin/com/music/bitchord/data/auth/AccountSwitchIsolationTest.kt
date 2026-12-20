package com.music.bitchord.data.auth

import com.music.bitchord.data.LikeState
import com.music.bitchord.data.innertube.HomeBridge
import com.music.bitchord.data.innertube.Innertube
import com.music.bitchord.data.innertube.LibraryBridge
import com.music.bitchord.data.innertube.StreamResolver
import com.music.bitchord.data.model.LikeStatus
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Account-switch isolation: a result started under identity N must never
 * populate identity N+1's session.
 *
 * The epoch these tests pin is [Innertube.sessionGeneration], which
 * [AccountStore.apply] moves every time the selection changes — cookie swap,
 * channel override, scope adoption — and which [Innertube.checkSession] reads
 * before a result is allowed to land. The caches that must be empty on the
 * other side of a switch are the ones [Innertube.sessionChanged] clears:
 * [LikeState], [StreamResolver]'s URL cache, flight coalescing, failure memory
 * and bot-check backoff, and the playback tracker.
 *
 * Each test drives the switch from a sibling coroutine while the victim
 * request is genuinely suspended (a [CompletableDeferred] the transport
 * waits on), because a switch that happens before or after the request is in
 * the air tests nothing about isolation.
 */
class AccountSwitchIsolationTest {

    /** Signs the session in as [account], with the shell scope settled. */
    private fun signInAs(account: String, authUser: String = "0") {
        Innertube.cookie = "SAPISID=$account"
        Innertube.adoptSessionScope(
            pageId = "page-$account",
            dataSyncId = "sync-$account",
            authUser = authUser,
            visitorData = "visitor-$account",
            clientVersion = "fixture-version",
            loggedIn = true,
        )
    }

    /** Puts every global the tests touch back the way a fresh process finds it. */
    private fun resetSession() {
        // The cookie setter replaces the whole session state, so writing a
        // value and then null leaves no scope, channel or visitor behind.
        Innertube.cookie = "SAPISID=fixture-reset"
        Innertube.cookie = null
        Innertube.adoptPageScope(null, null, null)
        LikeState.clear()
        StreamResolver.onSessionChanged()
    }

    private suspend fun fixture(body: suspend () -> Unit) {
        val transport = Innertube.musicTransport
        val extraction = StreamResolver.extraction
        try {
            resetSession()
            body()
        } finally {
            Innertube.musicTransport = transport
            StreamResolver.extraction = extraction
            resetSession()
        }
    }

    private fun stream(id: String) = StreamResolver.ResolvedStream(
        "https://media.invalid/$id", 128, "audio/mp4", emptyMap(),
    )

    @Test
    fun switchAccountWhileLibraryFetchIsSuspendedDiscardsTheStaleResult() = runTest {
        fixture {
            signInAs("A")
            val generationA = Innertube.sessionGeneration
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            Innertube.musicTransport = {
                entered.complete(Unit)
                release.await()
                """{"contents":{"account":"A"}}"""
            }
            val switch = async {
                entered.await()
                signInAs("B", authUser = "1")
                release.complete(Unit)
            }
            // FEmusic_liked_videos is the library/likes browse; it requires an
            // identity, so a guest session could not accidentally pass here.
            assertFailsWith<Innertube.SessionChangedException> {
                Innertube.browse("FEmusic_liked_videos")
            }
            switch.await()
            assertTrue(Innertube.sessionGeneration > generationA)
        }
    }

    @Test
    fun switchAccountWhileLikesBridgeFetchIsSuspendedDeliversNoStalePayload() = runTest {
        fixture {
            signInAs("A")
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            Innertube.musicTransport = {
                entered.complete(Unit)
                release.await()
                """{"contents":{"account":"A"}}"""
            }
            // LibraryBridge answers through a callback on its own scope, so the
            // whole exchange runs on a real-time dispatcher: runTest's virtual
            // clock would time out a wait that is actually making progress.
            withContext(Dispatchers.Default) {
                val result = CompletableDeferred<Pair<String?, String?>>()
                LibraryBridge.librarySongs { json, message -> result.complete(json to message) }
                entered.await()
                signInAs("B", authUser = "1")
                release.complete(Unit)
                val (json, message) = withTimeout(5_000) { result.await() }
                assertNull(json)
                assertEquals("Account changed during request", message)
            }
        }
    }

    @Test
    fun switchAccountWhileHomeFeedIsSuspendedPublishesNothingStale() = runTest {
        fixture {
            signInAs("A")
            val generationA = Innertube.sessionGeneration
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            val published = mutableListOf<String>()
            val switch = async {
                entered.await()
                signInAs("B", authUser = "1")
                release.complete(Unit)
            }
            val browse: suspend (String) -> JsonObject = { id ->
                if (id == "FEmusic_home") {
                    entered.complete(Unit)
                    release.await()
                }
                JsonObject(emptyMap())
            }
            assertFailsWith<Innertube.SessionChangedException> {
                HomeBridge.progressiveFeed(
                    home = true,
                    generation = generationA,
                    publish = { feed, _ -> published += feed.shelves.map { it.title }.joinToString() },
                    browse = browse,
                )
            }
            switch.await()
            // emit() checks the epoch before every publish, so not even the
            // partial (complete=false) feed may cross the switch.
            assertTrue(published.isEmpty())
            assertTrue(Innertube.sessionGeneration > generationA)
        }
    }

    @Test
    fun switchingPersonalToBrandChannelDropsInFlightResultsAndClearsLikes() = runTest {
        fixture {
            signInAs("A")
            LikeState.set("track-1", LikeStatus.LIKE)
            val personal = Innertube.sessionGeneration
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            Innertube.musicTransport = {
                entered.complete(Unit)
                release.await()
                "{}"
            }
            val switch = async {
                entered.await()
                // Same Google account, brand channel chosen: the cookie does
                // not move, so only the channel override can isolate this.
                Innertube.adoptPageScope("brand-page", "brand-sync", "0")
                release.complete(Unit)
            }
            assertFailsWith<Innertube.SessionChangedException> {
                Innertube.browse("FEmusic_home")
            }
            switch.await()
            assertTrue(Innertube.sessionGeneration > personal)
            // Like overrides are per-identity: the personal channel's rating
            // must not show up while listening as the brand channel.
            assertNull(LikeState.get("track-1"))
        }
    }

    @Test
    fun streamFailureVerdictFromAccountAIsNotReusedForAccountB() = runTest {
        fixture {
            signInAs("A")
            var attempts = 0
            StreamResolver.extraction = { _, _, _ ->
                attempts++
                throw IllegalStateException("refused under A")
            }
            assertFailsWith<IllegalStateException> { StreamResolver.resolve("track") }
            assertEquals(1, attempts)
            // The failure is now in the resolver's memory, keyed by track alone.

            signInAs("B", authUser = "1")
            StreamResolver.extraction = { id, _, _ -> attempts++; stream(id) }
            // Had the verdict survived the switch, this resolve would throw the
            // remembered failure without ever asking the extraction again.
            assertNotNull(StreamResolver.resolve("track"))
            assertEquals(2, attempts)
        }
    }

    @Test
    fun streamUrlCachedUnderAccountAIsNotServedToAccountB() = runTest {
        fixture {
            signInAs("A")
            var attempts = 0
            StreamResolver.extraction = { id, _, _ -> attempts++; stream("$id-A") }
            assertEquals("https://media.invalid/track-A", StreamResolver.resolve("track")?.url)
            assertEquals(1, attempts)

            signInAs("B", authUser = "1")
            StreamResolver.extraction = { id, _, _ -> attempts++; stream("$id-B") }
            assertEquals("https://media.invalid/track-B", StreamResolver.resolve("track")?.url)
            assertEquals(2, attempts)
        }
    }

    @Test
    fun signOutClearsLikesResolverMemoryAndSessionIdentity() = runTest {
        fixture {
            signInAs("A")
            LikeState.set("track-1", LikeStatus.LIKE)
            StreamResolver.extraction = { id, _, _ -> stream(id) }
            assertNotNull(StreamResolver.resolve("track"))
            var attempts = 0
            StreamResolver.extraction = { _, _, _ ->
                attempts++
                throw IllegalStateException("refused")
            }
            assertFailsWith<IllegalStateException> { StreamResolver.resolve("other") }
            assertEquals(1, attempts)
            val signedIn = Innertube.sessionGeneration
            assertNotNull(Innertube.currentIdentity())

            // Sign-out, as AccountStore.apply performs it.
            Innertube.cookie = null
            Innertube.adoptPageScope(null, null, null)

            assertTrue(Innertube.sessionGeneration > signedIn)
            assertNull(Innertube.cookie)
            assertNull(Innertube.currentIdentity())
            assertNull(LikeState.get("track-1"))
            // Both the cached URL and the remembered failure are gone: the same
            // two tracks are asked again and answered fresh.
            StreamResolver.extraction = { id, _, _ -> attempts++; stream(id) }
            assertNotNull(StreamResolver.resolve("track"))
            assertNotNull(StreamResolver.resolve("other"))
            assertEquals(3, attempts)
        }
    }

    @Test
    fun rapidSwitchingEndsConsistentAndRejectsResultsFromEarlierEras() = runTest {
        fixture {
            signInAs("A")
            val eraA1 = Innertube.sessionGeneration
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            Innertube.musicTransport = {
                entered.complete(Unit)
                release.await()
                "{}"
            }
            val switch = async {
                entered.await()
                signInAs("B", authUser = "1")
                val eraB = Innertube.sessionGeneration
                signInAs("A")
                assertTrue(eraB > eraA1)
                assertTrue(Innertube.sessionGeneration > eraB)
                release.complete(Unit)
            }
            // This fetch started in the first A era and must not land even
            // though the session came back to A: the epoch never repeats.
            assertFailsWith<Innertube.SessionChangedException> {
                Innertube.browse("FEmusic_home")
            }
            switch.await()

            // A fresh request under the final A carries A's identity and only A's.
            var captured: Innertube.MusicRequest? = null
            Innertube.musicTransport = { captured = it; "{}" }
            Innertube.browse("FEmusic_home")
            val request = assertNotNull(captured)
            assertEquals("SAPISID=A", request.headers["Cookie"])
            assertEquals("0", request.headers["X-Goog-AuthUser"])
            assertTrue(request.body.contains("sync-A"))
        }
    }
}
