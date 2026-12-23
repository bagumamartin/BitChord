package com.music.bitchord.data.proxy

import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respondOk
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotSame
import kotlin.test.assertSame
import kotlin.test.assertTrue

/**
 * Routing decisions of [ProxyHttpClientCache]: which client a URL takes, how
 * clients are cached per endpoint, and every way a route fails closed instead
 * of leaking direct.
 */
class ProxyHttpClientsTest {

    /** The cache under test, with mock engines standing in for both client kinds. */
    private class Fixture {
        val built = mutableListOf<ProxyConfig>()
        val direct = HttpClient(MockEngine { respondOk("{}") }) { followRedirects = false }
        val cache = ProxyHttpClientCache(
            directClient = { direct },
            proxiedFactory = { config ->
                built += config
                HttpClient(MockEngine { respondOk("{}") }) { followRedirects = false }
            },
        )
    }

    private fun httpProxy(port: Int = 8080) = ProxyConfig(
        enabled = true,
        protocol = ProxyProtocol.HTTP,
        host = "proxy.example",
        port = port,
    )

    /** Runs [block] with a fresh fixture, leaving the shared router as it found it. */
    private fun withFixture(block: suspend Fixture.() -> Unit) = runTest {
        val fixture = Fixture()
        try {
            fixture.block()
        } finally {
            ProxyRouter.setSourceRoutes(emptyList())
            ProxyRouter.setGlobal(ProxyConfig())
        }
    }

    @Test fun unclaimedHostWithNoProxyAnywhereTakesTheDirectClient() = withFixture {
        assertSame(direct, cache.clientFor("https://addon.example/manifest.json"))
        assertTrue(built.isEmpty())
    }

    @Test fun globalProxyRoutesUnclaimedHostsThroughOneCachedClientPerEndpoint() = withFixture {
        ProxyRouter.setGlobal(httpProxy())
        val first = cache.clientFor("https://addon.example/manifest.json")
        assertNotSame(direct, first)
        assertSame(first, cache.clientFor("https://other.example/search?q=x"))
        assertEquals(listOf(httpProxy()), built)

        ProxyRouter.setGlobal(httpProxy(port = 9090))
        val second = cache.clientFor("https://addon.example/manifest.json")
        assertNotSame(first, second)
        assertEquals(2, built.size)
    }

    @Test fun sourceCustomRouteWinsForItsOwnHost() = withFixture {
        val custom = httpProxy(port = 8888)
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, custom),
        ))
        assertNotSame(direct, cache.clientFor("https://addon.example/manifest.json"))
        assertEquals(listOf(custom), built)
        // An unclaimed host still follows the (disabled) global setting.
        assertSame(direct, cache.clientFor("https://other.example/x"))
    }

    @Test fun directModeIsExplicitAndBypassesAGlobalProxy() = withFixture {
        ProxyRouter.setGlobal(httpProxy())
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        assertSame(direct, cache.clientFor("https://addon.example/manifest.json"))
        assertTrue(built.isEmpty())
        // ...while an unclaimed host still takes the global proxy.
        assertNotSame(direct, cache.clientFor("https://other.example/x"))
    }

    @Test fun brokenCustomRouteFailsClosedAndNeverFallsBackToDirect() = withFixture {
        for (config in listOf(
            httpProxy().copy(enabled = false),
            httpProxy().copy(port = 0),
            httpProxy().copy(host = ""),
        )) {
            ProxyRouter.setSourceRoutes(listOf(
                SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, config),
            ))
            assertFailsWith<ProxyConfigurationException> {
                cache.clientFor("https://addon.example/manifest.json")
            }
            assertTrue(built.isEmpty(), "no client may be built for a broken route")
            // The failure is not a reason to send anything else direct either.
            assertSame(direct, cache.clientFor("https://other.example/x"))
        }
    }

    @Test fun socks5RouteGetsItsOwnClientAndNeverTheDirectOne() = withFixture {
        val socks = httpProxy().copy(protocol = ProxyProtocol.SOCKS5)
        ProxyRouter.setSourceRoutes(listOf(SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, socks)))
        val viaSocks = cache.clientFor("https://addon.example/manifest.json")
        assertEquals(listOf(socks), built)

        // Same endpoint, other protocol: not the same route.
        ProxyRouter.setSourceRoutes(listOf(SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, httpProxy())))
        assertNotSame(viaSocks, cache.clientFor("https://addon.example/manifest.json"))
    }

    @Test fun invalidateDropsCachedClientsSoAnOldRouteCannotServeANewOne() = withFixture {
        ProxyRouter.setGlobal(httpProxy())
        val first = cache.clientFor("https://addon.example/x")
        cache.invalidate()
        val second = cache.clientFor("https://addon.example/x")
        assertNotSame(first, second)
        assertEquals(2, built.size)
    }

    @Test fun learnedStreamHostTakesItsSourcesRoute() = withFixture {
        val custom = httpProxy()
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, custom),
        ))
        ProxyRouter.rememberStreamHost("s1", "https://cdn.example/track.flac")
        assertNotSame(direct, cache.clientFor("https://cdn.example/track.flac"))
        assertEquals(listOf(custom), built)
    }
}
