package com.music.bitchord.data.proxy

import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.parameter
import io.ktor.client.statement.bodyAsText
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import com.music.bitchord.data.sources.addon.AddonSessionTransport
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Redirect behavior of the routed HTTP clients and the seam's cross-route walk.
 *
 * Every routed client installs the shared [installProxyAwareRedirects] walk:
 * a GET/HEAD hop is followed on the client's own session only while
 * [mayFollowRedirectOnClient] allows it — credential policy plus the proxy
 * table — and anything else is handed back as the 3xx it is. The direct
 * client's gate is what stops a direct connection following a redirect onto a
 * proxied or broken route; the [Http] seam then walks those cross-route hops
 * by hand through [walkCrossRouteRedirects], boundedly.
 *
 * These tests exercise the real shared machinery on MockEngine-backed clients;
 * the seam walk tests substitute [ProxyHttpClients.cache] with a fixture whose
 * clients are mock-engine backed, and restore it afterwards.
 */
class ProxyRedirectTest {

    private fun httpProxy(
        host: String = "proxy.example",
        port: Int = 8080,
        username: String = "",
    ) = ProxyConfig(
        enabled = true,
        protocol = ProxyProtocol.HTTP,
        host = host,
        port = port,
        username = username,
    )

    private fun reset() {
        ProxyRouter.setSourceRoutes(emptyList())
        ProxyRouter.setGlobal(ProxyConfig())
    }

    // ── sameProxyRoute gate ──────────────────────────────────────────────

    @Test fun sameProxyRoute_trueWhenBothUrlsResolveToSameProxy() {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)
        assertTrue(sameProxyRoute(
            "https://addon.example/manifest.json",
            "https://addon.example/search?q=x",
            config,
        ))
        reset()
    }

    @Test fun sameProxyRoute_falseWhenDestinationResolvesToDirect() {
        reset()
        val config = httpProxy()
        // Source host has a custom proxy; destination host has no route (direct).
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, config),
        ))
        assertFalse(sameProxyRoute(
            "https://addon.example/manifest.json",
            "https://other.example/redirect-target",
            config,
        ))
        reset()
    }

    @Test fun sameProxyRoute_falseWhenDestinationResolvesToDifferentProxy() {
        reset()
        val proxyA = httpProxy(host = "proxy-a.example", port = 8080)
        val proxyB = httpProxy(host = "proxy-b.example", port = 9090)
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, proxyA),
            SourceRoute("s2", "cdn.example", ProxyMode.CUSTOM, proxyB),
        ))
        assertFalse(sameProxyRoute(
            "https://addon.example/manifest.json",
            "https://cdn.example/track.flac",
            proxyA,
        ))
        reset()
    }

    @Test fun sameProxyRoute_falseWhenSourceResolvesToDirect() {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)
        // Source host has an explicit DIRECT route.
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        assertFalse(sameProxyRoute(
            "https://addon.example/manifest.json",
            "https://other.example/x",
            config,
        ))
        reset()
    }

    @Test fun sameProxyRoute_falseWhenDestinationRouteIsBroken() {
        reset()
        val config = httpProxy()
        val broken = httpProxy().copy(port = 0)
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, config),
            SourceRoute("s2", "cdn.example", ProxyMode.CUSTOM, broken),
        ))
        assertFalse(sameProxyRoute(
            "https://addon.example/manifest.json",
            "https://cdn.example/track.flac",
            config,
        ))
        reset()
    }

    @Test fun sameProxyRoute_falseWhenConfigDoesNotMatchFromRoute() {
        reset()
        val config = httpProxy()
        val different = httpProxy(port = 9090)
        ProxyRouter.setGlobal(config)
        // The session was built for `different` but the route table now says `config`.
        assertFalse(sameProxyRoute(
            "https://addon.example/x",
            "https://addon.example/y",
            different,
        ))
        reset()
    }

    @Test fun sameProxyRoute_trueForSameEndpointDifferentHosts() {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)
        // Two different hosts, both following the same global proxy.
        assertTrue(sameProxyRoute(
            "https://host-a.example/x",
            "https://host-b.example/y",
            config,
        ))
        reset()
    }

    // ── mayFollowRedirectOnClient: the per-hop gate ──────────────────────

    @Test fun directGate_allowsRedirectWhenNothingIsProxied() {
        reset()
        assertTrue(mayFollowRedirectOnClient(
            ClientRoute.Direct,
            "https://addon.example/start",
            "https://other.example/final",
            carriesCredentials = false,
        ))
        reset()
    }

    @Test fun directGate_refusesHopOntoAGloballyProxiedHost() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        // The source host is explicitly direct; the redirect target is not,
        // so it follows the global proxy. Following it on the direct session
        // would be the leak this gate exists to prevent.
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        assertFalse(mayFollowRedirectOnClient(
            ClientRoute.Direct,
            "https://addon.example/start",
            "https://other.example/final",
            carriesCredentials = false,
        ))
        reset()
    }

    @Test fun directGate_allowsHopThatStaysOnDirectRoutes() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        assertTrue(mayFollowRedirectOnClient(
            ClientRoute.Direct,
            "https://addon.example/start",
            "https://addon.example/final",
            carriesCredentials = false,
        ))
        reset()
    }

    @Test fun directGate_refusesHopOntoABrokenRoute() {
        reset()
        val broken = httpProxy().copy(port = 0)
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
            SourceRoute("s2", "cdn.example", ProxyMode.CUSTOM, broken),
        ))
        assertFalse(mayFollowRedirectOnClient(
            ClientRoute.Direct,
            "https://addon.example/start",
            "https://cdn.example/track.flac",
            carriesCredentials = false,
        ))
        reset()
    }

    @Test fun directGate_refusesCredentialedCrossOriginHop() {
        reset()
        assertFalse(mayFollowRedirectOnClient(
            ClientRoute.Direct,
            "https://addon.example/start",
            "https://other.example/final",
            carriesCredentials = true,
        ))
        reset()
    }

    @Test fun directGate_refusesHttpsDowngrade() {
        reset()
        assertFalse(mayFollowRedirectOnClient(
            ClientRoute.Direct,
            "https://addon.example/start",
            "http://addon.example/final",
            carriesCredentials = false,
        ))
        reset()
    }

    // ── The installed walk on a direct-routed client ─────────────────────

    private fun directLikeClient(engine: MockEngine): HttpClient =
        HttpClient(engine) {
            followRedirects = false
            expectSuccess = false
        }.apply {
            installProxyAwareRedirects(ClientRoute.Direct)
        }

    @Test fun directClient_followsRedirectWhenNothingIsProxied() = runTest {
        reset()
        val engine = MockEngine { request ->
            when (request.url.encodedPath) {
                "/start" -> respond(
                    content = "",
                    status = HttpStatusCode.Found,
                    headers = headersOf("Location", "/final"),
                )
                "/final" -> respond(content = "arrived", status = HttpStatusCode.OK)
                else -> respond(content = "not found", status = HttpStatusCode.NotFound)
            }
        }
        val client = directLikeClient(engine)
        val response = client.get("https://addon.example/start")
        assertEquals(200, response.status.value)
        assertEquals("arrived", response.bodyAsText())
        client.close()
        reset()
    }

    @Test fun directClient_returns3xxRatherThanLeakingOntoAProxiedHost() = runTest {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        var leaked = false
        val engine = MockEngine { request ->
            when (request.url.host) {
                "addon.example" -> respond(
                    content = "",
                    status = HttpStatusCode.Found,
                    headers = headersOf("Location", "https://other.example/final"),
                )
                else -> {
                    // Any request reaching the redirect target on this direct
                    // engine is the leak: it must never happen.
                    leaked = true
                    respond(content = "leaked", status = HttpStatusCode.OK)
                }
            }
        }
        val client = directLikeClient(engine)
        val response = client.get("https://addon.example/start")
        assertEquals(302, response.status.value)
        assertEquals("https://other.example/final", response.headers["Location"])
        assertFalse(leaked, "the direct client must not follow a hop onto a proxied route")
        client.close()
        reset()
    }

    // ── The installed walk on a proxied client ───────────────────────────

    private fun proxiedLikeClient(config: ProxyConfig, engine: MockEngine): HttpClient =
        HttpClient(engine) {
            followRedirects = false
            expectSuccess = false
        }.apply {
            installProxyAwareRedirects(ClientRoute.Proxied(config))
        }

    @Test fun proxiedClient_followsSameProxyRedirect() = runTest {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)

        val engine = MockEngine { request ->
            when (request.url.encodedPath) {
                "/start" -> respond(
                    content = "",
                    status = HttpStatusCode.Found,
                    headers = headersOf("Location", "/final"),
                )
                "/final" -> respond(content = "arrived", status = HttpStatusCode.OK)
                else -> respond(content = "not found", status = HttpStatusCode.NotFound)
            }
        }
        val client = proxiedLikeClient(config, engine)
        val response = client.get("https://addon.example/start")
        assertEquals(200, response.status.value)
        assertEquals("arrived", response.bodyAsText())
        client.close()
        reset()
    }

    @Test fun proxiedClient_returns3xxForCrossProxyRedirect() = runTest {
        reset()
        val proxyA = httpProxy(host = "proxy-a.example", port = 8080)
        val proxyB = httpProxy(host = "proxy-b.example", port = 9090)
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, proxyA),
            SourceRoute("s2", "cdn.example", ProxyMode.CUSTOM, proxyB),
        ))

        val engine = MockEngine { request ->
            when (request.url.host) {
                "addon.example" -> respond(
                    content = "",
                    status = HttpStatusCode.Found,
                    headers = headersOf("Location", "https://cdn.example/track.flac"),
                )
                else -> respond(content = "should not reach", status = HttpStatusCode.OK)
            }
        }
        val client = proxiedLikeClient(proxyA, engine)
        val response = client.get("https://addon.example/start")
        // The redirect is NOT followed on this session — the 3xx surfaces so
        // the caller can re-route the next hop onto cdn.example's proxy.
        assertEquals(302, response.status.value)
        assertEquals("https://cdn.example/track.flac", response.headers["Location"])
        client.close()
        reset()
    }

    @Test fun proxiedClient_returns3xxForDirectBoundRedirect() = runTest {
        reset()
        val config = httpProxy()
        // Only the source host has a proxy route; the redirect target is direct.
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.CUSTOM, config),
        ))

        val engine = MockEngine { request ->
            if (request.url.host == "addon.example") {
                respond(
                    content = "",
                    status = HttpStatusCode.MovedPermanently,
                    headers = headersOf("Location", "https://other.example/target"),
                )
            } else {
                respond(content = "should not reach", status = HttpStatusCode.OK)
            }
        }
        val client = proxiedLikeClient(config, engine)
        val response = client.get("https://addon.example/start")
        assertEquals(301, response.status.value)
        client.close()
        reset()
    }

    @Test fun proxiedClient_respectsNoRedirectsAttribute() = runTest {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)

        val engine = MockEngine {
            respond(
                content = "",
                status = HttpStatusCode.Found,
                headers = headersOf("Location", "/final"),
            )
        }
        val client = proxiedLikeClient(config, engine)
        val response = client.get("https://addon.example/start") {
            attributes.put(AddonSessionTransport.noRedirects, true)
        }
        // The attribute opts out of the interceptor entirely.
        assertEquals(302, response.status.value)
        client.close()
        reset()
    }

    @Test fun proxiedClient_doesNotFollowPostRedirects() = runTest {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)

        val engine = MockEngine {
            respond(
                content = "",
                status = HttpStatusCode.Found,
                headers = headersOf("Location", "/final"),
            )
        }
        val client = proxiedLikeClient(config, engine)
        val response = client.get("https://addon.example/start") {
            method = HttpMethod.Post
        }
        assertEquals(302, response.status.value)
        client.close()
        reset()
    }

    @Test fun proxiedClient_refusesCredentialedCrossOriginRedirect() = runTest {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)

        var capturedAuth: String? = null
        var targetHits = 0
        val engine = MockEngine { request ->
            when (request.url.encodedPath) {
                "/start" -> respond(
                    content = "",
                    status = HttpStatusCode.Found,
                    headers = headersOf("Location", "https://other.example/final"),
                )
                "/final" -> {
                    targetHits += 1
                    capturedAuth = request.headers["Authorization"]
                    respond(content = "ok", status = HttpStatusCode.OK)
                }
                else -> respond(content = "", status = HttpStatusCode.NotFound)
            }
        }
        val client = proxiedLikeClient(config, engine)
        val response = client.get("https://addon.example/start") {
            header("Authorization", "Bearer secret-token")
        }
        // Credential policy refuses a credentialed cross-origin hop outright:
        // the 3xx comes back and the target never sees the credential.
        assertEquals(302, response.status.value)
        assertEquals(0, targetHits)
        assertNull(capturedAuth)
        client.close()
        reset()
    }

    // ── planCrossRouteHop: the seam's per-hop decision ───────────────────

    @Test fun plan_reroutesSafeCrossRouteGet() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        val hop = planCrossRouteHop(
            from = "https://addon.example/start",
            location = "https://cdn.example/track.flac",
            method = HttpMethod.Get,
            headers = emptyMap(),
            hasProviderCookie = false,
        )
        assertTrue(hop is CrossRouteHop.Reroute)
        hop as CrossRouteHop.Reroute
        assertEquals("https://cdn.example/track.flac", hop.destination)
        reset()
    }

    @Test fun plan_resolvesSchemeRelativeLocationAgainstTheFromUrl() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        // A scheme-relative reference keeps the from-URL's scheme and takes
        // the named host, which follows the global proxy — a cross-route hop.
        val hop = planCrossRouteHop(
            from = "https://addon.example/dir/start",
            location = "//cdn.example/track.flac",
            method = HttpMethod.Get,
            headers = emptyMap(),
            hasProviderCookie = false,
        )
        assertTrue(hop is CrossRouteHop.Reroute)
        hop as CrossRouteHop.Reroute
        assertEquals("https://cdn.example/track.flac", hop.destination)
        reset()
    }

    @Test fun plan_stripsCrossOriginHeadersOnReroute() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        // Referer is not a credential for the mayRedirect check, so the hop
        // plans as a reroute — but it must not ride along to the new origin.
        val hop = planCrossRouteHop(
            from = "https://addon.example/start",
            location = "https://cdn.example/track.flac",
            method = HttpMethod.Get,
            headers = mapOf("Referer" to "https://addon.example/", "Accept" to "application/json"),
            hasProviderCookie = false,
        )
        assertTrue(hop is CrossRouteHop.Reroute)
        hop as CrossRouteHop.Reroute
        assertEquals(mapOf("Accept" to "application/json"), hop.headers)
        reset()
    }

    @Test fun plan_returnsUnfollowedForPost() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        val hop = planCrossRouteHop(
            from = "https://addon.example/start",
            location = "https://cdn.example/track.flac",
            method = HttpMethod.Post,
            headers = emptyMap(),
            hasProviderCookie = false,
        )
        assertEquals(CrossRouteHop.ReturnUnfollowed, hop)
        reset()
    }

    @Test fun plan_returnsUnfollowedForCredentialedHop() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        val hop = planCrossRouteHop(
            from = "https://addon.example/start",
            location = "https://cdn.example/track.flac",
            method = HttpMethod.Get,
            headers = mapOf("Authorization" to "Bearer secret"),
            hasProviderCookie = false,
        )
        assertEquals(CrossRouteHop.ReturnUnfollowed, hop)
        reset()
    }

    @Test fun plan_returnsUnfollowedForProviderCookieHop() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        val hop = planCrossRouteHop(
            from = "https://addon.example/start",
            location = "https://cdn.example/track.flac",
            method = HttpMethod.Get,
            headers = emptyMap(),
            hasProviderCookie = true,
        )
        assertEquals(CrossRouteHop.ReturnUnfollowed, hop)
        reset()
    }

    @Test fun plan_returnsUnfollowedForSameRouteDestination() {
        reset()
        // Nothing proxied anywhere: both ends resolve Direct, so the client's
        // own walk owns the hop and the seam must not re-issue it.
        val hop = planCrossRouteHop(
            from = "https://addon.example/start",
            location = "/final",
            method = HttpMethod.Get,
            headers = emptyMap(),
            hasProviderCookie = false,
        )
        assertEquals(CrossRouteHop.ReturnUnfollowed, hop)
        reset()
    }

    @Test fun plan_returnsUnfollowedForHttpsDowngrade() {
        reset()
        ProxyRouter.setGlobal(httpProxy())
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        val hop = planCrossRouteHop(
            from = "https://addon.example/start",
            location = "http://cdn.example/track.flac",
            method = HttpMethod.Get,
            headers = emptyMap(),
            hasProviderCookie = false,
        )
        assertEquals(CrossRouteHop.ReturnUnfollowed, hop)
        reset()
    }

    @Test fun plan_reroutesOntoABrokenRouteSoTheCallFailsClosed() {
        reset()
        val broken = httpProxy().copy(port = 0)
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
            SourceRoute("s2", "cdn.example", ProxyMode.CUSTOM, broken),
        ))
        val hop = planCrossRouteHop(
            from = "https://addon.example/start",
            location = "https://cdn.example/track.flac",
            method = HttpMethod.Get,
            headers = emptyMap(),
            hasProviderCookie = false,
        )
        // The plan is a reroute; the seam's clientFor then throws
        // ProxyConfigurationException for the broken route — the call dies
        // rather than connecting direct.
        assertTrue(hop is CrossRouteHop.Reroute)
        reset()
    }

    // ── walkCrossRouteRedirects: the seam's bounded hand walk ────────────

    /** A fixture cache whose direct and proxied clients are MockEngine-backed. */
    private class WalkFixture(
        directEngine: MockEngine,
        proxiedEngine: MockEngine,
        proxiedConfig: ProxyConfig,
    ) {
        val directClient = HttpClient(directEngine) {
            followRedirects = false
            expectSuccess = false
        }.apply { installProxyAwareRedirects(ClientRoute.Direct) }

        val proxiedClient = HttpClient(proxiedEngine) {
            followRedirects = false
            expectSuccess = false
        }.apply { installProxyAwareRedirects(ClientRoute.Proxied(proxiedConfig)) }

        val cache = ProxyHttpClientCache(
            directClient = { directClient },
            proxiedFactory = { proxiedClient },
        )

        fun close() {
            directClient.close()
            proxiedClient.close()
        }
    }

    /** Runs [block] with [fixture]'s cache installed, restoring the original. */
    private suspend fun withCache(fixture: WalkFixture, block: suspend () -> Unit) {
        val original = ProxyHttpClients.cache
        ProxyHttpClients.cache = fixture.cache
        try {
            block()
        } finally {
            ProxyHttpClients.cache = original
            fixture.close()
            reset()
        }
    }

    @Test fun walk_reroutesSafeCrossRouteGetOntoTheRightClient() = runTest {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        var directHits = 0
        var proxiedHits = 0
        val directEngine = MockEngine { request ->
            directHits += 1
            respond(
                content = "",
                status = HttpStatusCode.Found,
                headers = headersOf("Location", "https://cdn.example/track.flac"),
            )
        }
        val proxiedEngine = MockEngine { request ->
            proxiedHits += 1
            respond(content = "via-proxy", status = HttpStatusCode.OK)
        }
        val fixture = WalkFixture(directEngine, proxiedEngine, config)
        withCache(fixture) {
            val response = walkCrossRouteRedirects(
                "https://addon.example/start", HttpMethod.Get, emptyMap(), emptyMap(),
            ) { url, headers, query ->
                ProxyHttpClients.clientFor(url).get(url) {
                    headers.forEach { (k, v) -> header(k, v) }
                    query.forEach { (k, v) -> parameter(k, v) }
                }
            }
            assertEquals(200, response.status.value)
            assertEquals("via-proxy", response.bodyAsText())
            assertEquals(1, directHits, "only the first hop belongs on the direct client")
            assertEquals(1, proxiedHits, "the rerouted hop must go through the proxied client")
        }
    }

    @Test fun walk_returns3xxUnfollowedWhenCredentialsAreAboard() = runTest {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        var proxiedHits = 0
        val directEngine = MockEngine {
            respond(
                content = "",
                status = HttpStatusCode.Found,
                headers = headersOf("Location", "https://cdn.example/track.flac"),
            )
        }
        val proxiedEngine = MockEngine {
            proxiedHits += 1
            respond(content = "via-proxy", status = HttpStatusCode.OK)
        }
        val fixture = WalkFixture(directEngine, proxiedEngine, config)
        withCache(fixture) {
            val response = walkCrossRouteRedirects(
                "https://addon.example/start", HttpMethod.Get,
                mapOf("Authorization" to "Bearer secret"), emptyMap(),
            ) { url, headers, query ->
                ProxyHttpClients.clientFor(url).get(url) {
                    headers.forEach { (k, v) -> header(k, v) }
                    query.forEach { (k, v) -> parameter(k, v) }
                }
            }
            assertEquals(302, response.status.value)
            assertEquals(0, proxiedHits, "a credentialed hop must never cross routes")
        }
    }

    @Test fun walk_isBoundedWhenRedirectsPingPongAcrossRoutes() = runTest {
        reset()
        val config = httpProxy()
        ProxyRouter.setGlobal(config)
        ProxyRouter.setSourceRoutes(listOf(
            SourceRoute("s1", "addon.example", ProxyMode.DIRECT, ProxyConfig()),
        ))
        var requests = 0
        // addon.example is direct-routed, cdn.example follows the global proxy;
        // each answers a redirect to the other, forever.
        val directEngine = MockEngine {
            requests += 1
            respond(
                content = "",
                status = HttpStatusCode.Found,
                headers = headersOf("Location", "https://cdn.example/loop"),
            )
        }
        val proxiedEngine = MockEngine {
            requests += 1
            respond(
                content = "",
                status = HttpStatusCode.Found,
                headers = headersOf("Location", "https://addon.example/loop"),
            )
        }
        val fixture = WalkFixture(directEngine, proxiedEngine, config)
        withCache(fixture) {
            val response = walkCrossRouteRedirects(
                "https://addon.example/loop", HttpMethod.Get, emptyMap(), emptyMap(),
            ) { url, headers, query ->
                ProxyHttpClients.clientFor(url).get(url) {
                    headers.forEach { (k, v) -> header(k, v) }
                    query.forEach { (k, v) -> parameter(k, v) }
                }
            }
            assertEquals(302, response.status.value)
            // The initial request plus at most MAX_CROSS_ROUTE_REDIRECT_HOPS
            // reroutes — the ping-pong cannot loop past the bound.
            assertEquals(MAX_CROSS_ROUTE_REDIRECT_HOPS + 1, requests)
        }
    }
}
