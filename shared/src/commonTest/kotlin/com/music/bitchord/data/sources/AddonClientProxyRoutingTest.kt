package com.music.bitchord.data.sources

import com.music.bitchord.data.proxy.ProxyConfig
import com.music.bitchord.data.proxy.ProxyConfigurationException
import com.music.bitchord.data.proxy.ProxyHttpClientCache
import com.music.bitchord.data.proxy.ProxyHttpClients
import com.music.bitchord.data.proxy.ProxyMode
import com.music.bitchord.data.proxy.ProxyProtocol
import com.music.bitchord.data.proxy.ProxyRouter
import com.music.bitchord.data.proxy.SourceRoute
import com.music.bitchord.data.sources.addon.AddonClient
import com.music.bitchord.data.sources.addon.AddonSessionTransport
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.respondOk
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * End-to-end routing of addon calls: every request — manifest, search, stream,
 * each redirect hop, and the renewal transport — must take the client its own
 * host's proxy route decides, and none may leak direct on a proxied route.
 */
class AddonClientProxyRoutingTest {

    /** Mock engines standing in for the direct client and for proxied clients. */
    private class Fixture(redirectTo: String? = null, busyFor: String? = null) {
        val directRequests = mutableListOf<String>()
        val proxiedRequests = mutableListOf<String>()
        val built = mutableListOf<ProxyConfig>()

        val direct = HttpClient(MockEngine { request ->
            directRequests += request.url.toString()
            val target = redirectTo
            if (busyFor != null) {
                respond("busy", HttpStatusCode.TooManyRequests, headersOf("Retry-After", busyFor))
            } else if (target != null) {
                respond("redirecting", HttpStatusCode.Found, headersOf("Location", target))
            } else {
                respondOk(bodyFor(request.url.toString()))
            }
        }) { followRedirects = false }

        val cache = ProxyHttpClientCache(
            directClient = { direct },
            proxiedFactory = { config ->
                built += config
                HttpClient(MockEngine { request ->
                    proxiedRequests += request.url.toString()
                    respondOk(bodyFor(request.url.toString()))
                }) { followRedirects = false }
            },
        )

        companion object {
            fun bodyFor(url: String): String = when {
                url.contains("/search") -> """{"tracks":[]}"""
                url.contains("/stream/") -> """{"url":"https://cdn.example/track.flac"}"""
                else -> """{"id":"dev.test","resources":["search","stream"]}"""
            }
        }
    }

    private fun proxy() = ProxyConfig(
        enabled = true,
        protocol = ProxyProtocol.HTTP,
        host = "proxy.example",
        port = 8080,
    )

    /**
     * Runs [block] with the production client cache swapped for the fixture's
     * mock-backed one, restoring the cache and the shared router afterwards.
     */
    private fun withFixture(
        fixture: Fixture = Fixture(),
        block: suspend Fixture.() -> Unit,
    ) = runTest {
        val original = ProxyHttpClients.cache
        ProxyHttpClients.cache = fixture.cache
        try {
            fixture.block()
        } finally {
            ProxyHttpClients.cache = original
            ProxyRouter.setSourceRoutes(emptyList())
            ProxyRouter.setGlobal(ProxyConfig())
        }
    }

    @Test fun noProxyAnywhereKeepsAddonCallsOnTheDirectClient() = withFixture {
        val client = AddonClient("https://addon.example")
        assertTrue(client.manifest().isSuccess)
        assertEquals(1, directRequests.size)
        assertEquals(0, proxiedRequests.size)
        assertTrue(built.isEmpty())
    }

    @Test fun manifestSearchAndStreamTakeTheSourcesProxyRoute() = withFixture {
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, proxy()),
        ))
        val client = AddonClient("https://addon.example")
        assertTrue(client.manifest().isSuccess)
        assertTrue(client.search("song", AddonClient.TIER_HIGH).isSuccess)
        assertTrue(client.stream("track-1", AddonClient.TIER_HIGH).isSuccess)
        assertEquals(0, directRequests.size, "no addon call may go direct on a proxied route")
        assertEquals(3, proxiedRequests.size)
        assertEquals(listOf(proxy()), built)
    }

    @Test fun redirectHopIsReroutedThroughTheTargetHostsOwnRoute() = withFixture(
        Fixture(redirectTo = "https://cdn.example/manifest.json"),
    ) {
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
            SourceRoute("s2", "cdn.example", ProxyMode.CUSTOM, proxy()),
        ))
        val result = AddonClient("https://addon.example").manifest()
        assertTrue(result.isSuccess, "manifest should arrive through the redirect: $result")
        assertEquals(listOf("https://addon.example/manifest.json"), directRequests)
        assertEquals(listOf("https://cdn.example/manifest.json"), proxiedRequests)
        assertEquals(listOf(proxy()), built)
    }

    @Test fun brokenRouteOnARedirectHopFailsTheCallClosed() = withFixture(
        Fixture(redirectTo = "https://broken.example/manifest.json"),
    ) {
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
            SourceRoute("s2", "broken.example", ProxyMode.CUSTOM, proxy().copy(enabled = false)),
        ))
        val failure = AddonClient("https://addon.example").manifest().exceptionOrNull()
        assertTrue(
            failure is ProxyConfigurationException,
            "expected a fail-closed proxy error, got $failure",
        )
        assertEquals(1, directRequests.size, "the call must not fall back to direct after the route fails")
        assertEquals(0, proxiedRequests.size)
        assertTrue(built.isEmpty())
    }

    @Test fun renewalRequestsTakeTheRouteToo() = withFixture {
        ProxyRouter.setGlobal(proxy())
        AddonSessionTransport.request("https://provider.example/account/renew")
        assertEquals(0, directRequests.size)
        assertEquals(listOf("https://provider.example/account/renew"), proxiedRequests)
        assertEquals(listOf(proxy()), built)
    }

    @Test fun aBusyAddonIsLeftAloneInsteadOfWaitedFor() = withFixture(Fixture(busyFor = "30")) {
        val client = AddonClient("https://addon.example")
        assertTrue(client.manifest().isFailure)
        assertTrue(client.manifest().isFailure)
        assertEquals(1, directRequests.size)
    }
}
