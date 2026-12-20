package com.music.bitchord.data.proxy

import com.music.bitchord.data.sources.SourceResolverBridge
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The [ProxyRouter.generation] counter that lets single-transport clients
 * (the InnerTubeX stack, the Rust decoder) detect a stale route table, and
 * the global proxy URL shape the native decoder's ureq agent consumes.
 */
class ProxyRouterGenerationTest {

    private fun reset() {
        ProxyRouter.setSourceRoutes(emptyList())
        ProxyRouter.setGlobal(ProxyConfig())
    }

    private fun httpProxy(port: Int = 8080) = ProxyConfig(
        enabled = true,
        protocol = ProxyProtocol.HTTP,
        host = "proxy.example",
        port = port,
        username = "user",
        password = "p@ss:word",
    )

    @Test fun generationIncrementsOnGlobalChange() {
        reset()
        val before = ProxyRouter.generation
        ProxyRouter.setGlobal(httpProxy())
        assertNotEquals(before, ProxyRouter.generation)
        // A no-op set does not bump the generation.
        val stable = ProxyRouter.generation
        ProxyRouter.setGlobal(httpProxy())
        assertEquals(stable, ProxyRouter.generation)
        reset()
    }

    @Test fun generationIncrementsOnSourceRouteChange() {
        reset()
        val before = ProxyRouter.generation
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, httpProxy()),
        ))
        assertNotEquals(before, ProxyRouter.generation)
        reset()
    }

    @Test fun generationIncrementsOnStreamHostLearned() {
        reset()
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, httpProxy()),
        ))
        val before = ProxyRouter.generation
        ProxyRouter.rememberStreamHost("s1", "https://cdn.example/track.flac")
        assertNotEquals(before, ProxyRouter.generation)
        reset()
    }

    @Test fun globalProxyUrlIsNullWhenDisabled() {
        reset()
        ProxyRouter.setGlobal(ProxyConfig(enabled = false))
        assertNull(SourceResolverBridge.globalProxyUrl())
        reset()
    }

    @Test fun globalProxyUrlEncodesCredentials() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        // httpProxy() carries username "user" and password "p@ss:word"; the
        // password's @ and : must be percent-encoded so they cannot rewrite
        // the URL's structure.
        assertEquals(
            "http://user:p%40ss%3Aword@proxy.example:8080",
            SourceResolverBridge.globalProxyUrl(),
        )
        reset()
    }

    @Test fun globalProxyUrlOmitsAuthWhenNoUsername() {
        reset()
        ProxyRouter.setGlobal(httpProxy().copy(username = "", password = ""))
        assertEquals("http://proxy.example:8080", SourceResolverBridge.globalProxyUrl())
        reset()
    }

    @Test fun globalProxyUrlTreatsHttpsProtocolAsPlainHttp() {
        reset()
        ProxyRouter.setGlobal(httpProxy().copy(protocol = ProxyProtocol.HTTPS, username = "", password = ""))
        assertEquals("http://proxy.example:8080", SourceResolverBridge.globalProxyUrl())
        reset()
    }

    @Test fun globalProxyUrlFailsClosedWhenEnabledButInvalid() {
        reset()
        // Enabled but unusable: no port. Null would mean "connect direct" to
        // the decoder — the exact bypass the setting exists to prevent — so
        // the answer must be a non-null URL the ureq agent rejects.
        ProxyRouter.setGlobal(httpProxy().copy(port = 0))
        val url = SourceResolverBridge.globalProxyUrl()
        assertNotNull(url)
        assertTrue(url.startsWith("://"), "a fail-closed answer is not a usable proxy URL: $url")
        reset()
    }

    @Test fun globalProxyUrlFailsClosedWhenHostMissing() {
        reset()
        ProxyRouter.setGlobal(httpProxy().copy(host = ""))
        val url = SourceResolverBridge.globalProxyUrl()
        assertNotNull(url)
        assertTrue(url.startsWith("://"), "a fail-closed answer is not a usable proxy URL: $url")
        reset()
    }

    @Test fun globalProxyUrlFailsClosedForUnsupportedSocks5() {
        reset()
        // SOCKS5 is unsupported on the Apple transports and the decoder's ureq
        // agent is built without SOCKS support, so the route fails closed
        // rather than emitting a URL the agent cannot honour or null.
        ProxyRouter.setGlobal(httpProxy().copy(protocol = ProxyProtocol.SOCKS5))
        val url = SourceResolverBridge.globalProxyUrl()
        assertNotNull(url)
        assertTrue(url.startsWith("://"), "a fail-closed answer is not a usable proxy URL: $url")
        reset()
    }

    @Test fun socks5ProtocolIsPreservedInConfig() {
        reset()
        ProxyRouter.setGlobal(httpProxy().copy(protocol = ProxyProtocol.SOCKS5))
        assertEquals(ProxyProtocol.SOCKS5, ProxyRouter.globalConfig().protocol)
        reset()
    }
}
