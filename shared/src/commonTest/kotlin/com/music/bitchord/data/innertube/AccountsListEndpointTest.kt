package com.music.bitchord.data.innertube

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/**
 * The request shape [Innertube.accountsList] sends.
 *
 * The endpoint enumerates every YouTube identity under the Google account, so
 * the request must **not** be scoped to the active one: `onBehalfOfUser` is
 * omitted from the body, the host is www.youtube.com rather than
 * music.youtube.com, and the client identity is WEB rather than WEB_REMIX —
 * the same shape the youtube.com channel switcher page itself sends. These
 * pin that contract against a captured transport, with no network and no
 * credentials.
 */
class AccountsListEndpointTest {

    private fun signedIn() {
        Innertube.cookie = "SAPISID=synthetic"
        Innertube.adoptSessionScope(
            pageId = "default-page",
            dataSyncId = "default-sync",
            authUser = "0",
            visitorData = "visitor",
            clientVersion = "live-version",
            loggedIn = true,
        )
        // A brand channel is currently selected; the list must still enumerate
        // every channel, not just the selected one.
        Innertube.adoptPageScope("brand-page", "brand-sync", "0")
    }

    private suspend fun fixture(body: suspend () -> Unit) {
        val transport = Innertube.musicTransport
        val scopeTransport = Innertube.scopeTransport
        try { body() } finally {
            Innertube.musicTransport = transport
            Innertube.scopeTransport = scopeTransport
            Innertube.cookie = null
            Innertube.adoptPageScope(null, null, null)
        }
    }

    @Test
    fun requestsWwwNotMusic() = runTest {
        fixture {
            signedIn()
            var captured: Innertube.MusicRequest? = null
            Innertube.musicTransport = { captured = it; "{}" }
            Innertube.accountsList()
            val request = assertNotNull(captured)
            assertTrue(request.url.startsWith("https://www.youtube.com/youtubei/v1/account/accounts_list"))
            assertEquals("https://www.youtube.com", request.headers["Origin"])
            assertEquals("https://www.youtube.com", request.headers["X-Origin"])
        }
    }

    @Test
    fun bodyOmitsOnBehalfOfUser() = runTest {
        fixture {
            signedIn()
            var captured: Innertube.MusicRequest? = null
            Innertube.musicTransport = { captured = it; "{}" }
            Innertube.accountsList()
            val request = assertNotNull(captured)
            // Neither the shell's default identity nor the selected brand
            // channel may appear as onBehalfOfUser — the whole point is to see
            // every identity, not one.
            assertFalse(request.body.contains("onBehalfOfUser"))
            assertFalse(request.body.contains("default-sync"))
            assertFalse(request.body.contains("brand-sync"))
        }
    }

    @Test
    fun bodyCarriesTheChannelSwitcherRequestType() = runTest {
        fixture {
            signedIn()
            var captured: Innertube.MusicRequest? = null
            Innertube.musicTransport = { captured = it; "{}" }
            Innertube.accountsList()
            val request = assertNotNull(captured)
            val body = Json.parseToJsonElement(request.body).jsonObject
            assertEquals("ACCOUNTS_LIST_REQUEST_TYPE_CHANNEL_SWITCHER",
                body["requestType"]?.jsonPrimitive?.content)
            assertEquals("SWITCHING_USERS_FULL",
                body["callCircumstance"]?.jsonPrimitive?.content)
        }
    }

    @Test
    fun clientIdentityIsWeb() = runTest {
        fixture {
            signedIn()
            var captured: Innertube.MusicRequest? = null
            Innertube.musicTransport = { captured = it; "{}" }
            Innertube.accountsList()
            val request = assertNotNull(captured)
            val body = Json.parseToJsonElement(request.body).jsonObject
            val client = body["context"]?.jsonObject?.get("client")?.jsonObject
            assertEquals("WEB", client?.get("clientName")?.jsonPrimitive?.content)
            assertEquals("1", request.headers["X-YouTube-Client-Name"])
        }
    }

    @Test
    fun carriesSessionCredentials() = runTest {
        fixture {
            signedIn()
            var captured: Innertube.MusicRequest? = null
            Innertube.musicTransport = { captured = it; "{}" }
            Innertube.accountsList()
            val request = assertNotNull(captured)
            assertEquals("SAPISID=synthetic", request.headers["Cookie"])
            assertEquals("0", request.headers["X-Goog-AuthUser"])
            assertTrue(request.headers["Authorization"]!!.startsWith("SAPISIDHASH "))
        }
    }

    @Test
    fun requiresASignedInSession() = runTest {
        fixture {
            Innertube.cookie = null
            Innertube.adoptPageScope(null, null, null)
            var calls = 0
            Innertube.musicTransport = { calls++; "{}" }
            kotlin.test.assertFailsWith<Innertube.NotSignedInException> {
                Innertube.accountsList()
            }
            assertEquals(0, calls)
        }
    }
}
