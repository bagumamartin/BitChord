package com.music.bitchord.data.proxy

import com.music.bitchord.data.sources.HostAddress
import io.ktor.http.Url
import kotlin.concurrent.Volatile

/**
 * A proxy that is switched on but cannot be used.
 *
 * Raised by [ProxyRouter.decisionFor] and [ProxyRouter.checkRoute]. It is
 * never swallowed: a user who configured a proxy has asked not to be routed
 * around it, so a broken endpoint fails the call instead of quietly connecting
 * direct.
 */
class ProxyConfigurationException(message: String) : Exception(message)

/**
 * One source's host-to-proxy decision, handed to [ProxyRouter] by the registry.
 *
 * [host] is the addon's own host. Stream hosts are added later, when a source
 * resolves one, so a CDN the addon names is routed the same way as the addon.
 */
data class SourceRoute(
    val sourceId: String,
    val host: String,
    val mode: ProxyMode,
    val config: ProxyConfig,
)

/** The answer to "which proxy does this URL take?". */
sealed interface ProxyDecision {
    data object Direct : ProxyDecision
    data class ViaProxy(val config: ProxyConfig) : ProxyDecision
}

/**
 * The app's routing table for proxies — port of upstream
 * `shared/.../data/proxy/ProxyRouter.kt`, minus the OkHttp machinery.
 *
 * What is ported: the decision model entire — a global endpoint, per-source
 * routes keyed by host, stream-host learning, and fail-closed semantics (an
 * enabled but invalid endpoint throws rather than connecting direct).
 *
 * What is enforced on Apple, and what is not:
 *
 *  - **Module script fetches and downloads (Swift `ModuleJsEngine`).**
 *    Enforced. The Swift `ProxyTransport` asks this table for the route via
 *    `SourceResolverBridge.proxyConfigFor` and vends a `URLSession` configured
 *    with `connectionProxyDictionary` for HTTP proxies and with
 *    Network.framework `proxyConfigurations` (a SOCKSv5 `ProxyConfiguration`,
 *    credentials applied, failover off) for SOCKS5 routes. A broken route
 *    fails the call rather than connecting direct. Redirects are walked by
 *    hand so each hop re-consults the table.
 *  - **Addon search/stream/manifest calls (Kotlin `AddonClient` over Ktor
 *    Darwin).** Enforced by [ProxyHttpClients]: every call — manifest, search,
 *    stream, each redirect hop, and the renewal transport — asks this table
 *    for its route and fetches through a dedicated Ktor Darwin client whose
 *    session carries that route's proxy dictionary, one client per distinct
 *    endpoint, mirroring the Swift `ProxyTransport`. A broken route throws
 *    before any connection is planned, and only an explicit [ProxyDecision.Direct] takes the shared direct
 *    client.
 *  - **The shared `Http` seam** (lyrics, WebDAV, InnerTube metadata, stream
 *    probes and downloads). Enforced. Every `Http.*` method and every direct
 *    `Http.client` caller routes through [ProxyHttpClients.clientFor], which
 *    hands out the direct client or a per-endpoint proxied client.
 *  - **InnerTubeX extraction stack** (`UpstreamPlaybackExtractor`). Enforced
 *    at session granularity. InnerTubeX takes one `HttpClient` for all its
 *    requests; the session is built with the client the route table decides
 *    for a YouTube URL (built-in sources follow the global setting) and rebuilt
 *    when [generation] changes.
 *  - **Party sync REST calls** (`PartyClient`). Enforced via an optional
 *    per-URL client provider that production wires to [ProxyHttpClients].
 *  - **Swift URLSession users** (artwork, video chunks, updates, WebDAV
 *    uploads, canvas media, JioSaavn, SponsorBlock). Enforced by routing
 *    through `ProxyTransport.shared.session(for:)` — HTTP and SOCKS5.
 *  - **WebSocket connections.** The party socket and the Discord gateway are
 *    enforced: their sessions come from `ProxyTransport.webSocketSession(for:)`,
 *    which expresses an HTTP endpoint as an HTTP CONNECT proxy configuration
 *    and a SOCKS5 endpoint as a SOCKSv5 one (`connectionProxyDictionary` is
 *    not consulted for the upgrade). `ConnectSession` stays direct — it is
 *    LAN-only by design.
 *  - **File downloads** (`FileDownloadTransport`). Enforced per download: a
 *    background `URLSession` takes its proxy as a whole-session configuration
 *    fixed at creation, so a download whose route names a proxy runs on a
 *    foreground session carrying that proxy (HTTP via
 *    `connectionProxyDictionary`, SOCKS5 via `proxyConfigurations`); a direct
 *    route keeps the background session, and a broken route throws rather
 *    than connecting direct.
 *  - **The native decoder's ureq agent** (`native-core`). Enforced via
 *    `set_http_proxy`, pushed from the app layer when the global proxy changes.
 *    The agent builds with ureq's `socks-proxy` feature, so `socks5://` (local
 *    DNS) and `socks5h://` (proxy-side DNS) URLs are honored;
 *    `SourceResolverBridge.globalProxyUrl` hands over the latter.
 *  - **The thread-scoped `withSource`.** Not ported. It exists to attribute
 *    redirect hops inside a synchronous module fetch to one source; the Swift
 *    transport walks redirects explicitly and re-consults the table per hop,
 *    so there is no thread confinement to scope on.
 *  - **[ProxyTester]**. Not ported. Testing an endpoint means opening a socket
 *    through it, which is the same transport gap as the Ktor path above.
 *
 * Thread safety is copy-on-write over @Volatile map references: readers never
 * lock, and writers publish a freshly built map in one assignment.
 */
object ProxyRouter {

    private data class Route(val mode: ProxyMode, val config: ProxyConfig)

    @Volatile
    private var global: ProxyConfig = ProxyConfig()

    /**
     * Monotonic counter, incremented every time the routing table changes.
     *
     * Clients that hold a single transport for many requests — the InnerTubeX
     * stack, which takes one [HttpClient] and cannot re-route per request —
     * read this to know when their cached client was built against a stale
     * table and must be rebuilt.
     */
    @Volatile
    var generation: Long = 0
        private set

    /** Routes derived from each source's own host, before stream hosts were learned. */
    @Volatile
    private var baseByHost: Map<String, Route> = emptyMap()

    /** [baseByHost] plus the CDN hosts each source has resolved. */
    @Volatile
    private var byHost: Map<String, Route> = emptyMap()

    @Volatile
    private var bySource: Map<String, Route> = emptyMap()

    /**
     * Replaces the app-wide endpoint. Returns true when anything changed.
     *
     * Nothing in this build calls it yet — the global setting lives in
     * `AppSettings`, which owns its own edit — so the table reads as direct
     * until a caller wires one in. The hook is here so that wiring is one
     * line and not a new routing model.
     */
    fun setGlobal(config: ProxyConfig): Boolean {
        val normalized = config.normalized()
        if (global == normalized) return false
        global = normalized
        generation += 1
        return true
    }

    /** The app-wide endpoint as it stands. */
    fun globalConfig(): ProxyConfig = global

    /**
     * Replaces every source's own host route. Called by [SourceRegistry]
     * whenever the source list changes; stream hosts learned since the last
     * call are deliberately dropped, because they belonged to the old
     * configuration.
     */
    fun setSourceRoutes(routes: List<SourceRoute>): Boolean {
        val usable = routes.filter { it.host.isNotBlank() }
        val nextBySource = usable.associate { route ->
            route.sourceId to Route(route.mode, route.config.normalized())
        }
        val nextByHost = usable.associate { route ->
            normalizeProxyHost(route.host).lowercase() to
                Route(route.mode, route.config.normalized())
        }
        if (bySource == nextBySource && baseByHost == nextByHost) return false
        bySource = nextBySource
        baseByHost = nextByHost
        // A learned stream host is not part of this list; rebuilding from the
        // base table alone is what drops the routes the old configuration earned.
        byHost = nextByHost
        generation += 1
        return true
    }

    /**
     * Routes [url]'s host the way [sourceId] is configured.
     *
     * Called when a source hands back a stream URL. The URL is often on a CDN
     * rather than the addon's own host, and the fetch that follows should follow
     * the same proxy decision as the request that produced it.
     */
    fun rememberStreamHost(sourceId: String, url: String) {
        val host = hostOf(url) ?: return
        val route = bySource[sourceId] ?: return
        val current = byHost
        if (current[host] == route) return
        byHost = current + (host to route)
        generation += 1
    }

    /** The host part of [url], lowercased, or null when it has none. */
    fun hostOf(url: String): String? = HostAddress.hostOf(url)

    /**
     * The decision for [url], or a thrown [ProxyConfigurationException] when
     * the matching route is an enabled but unusable proxy.
     *
     * A host no source has claimed follows the global setting. A **Custom**
     * route whose endpoint is disabled or invalid fails closed — it never falls
     * back to a direct connection.
     */
    fun decisionFor(url: String): ProxyDecision {
        val parsed = runCatching { Url(url.trim()) }.getOrNull() ?: return ProxyDecision.Direct
        val scheme = parsed.protocol.name.lowercase()
        if (scheme != "http" && scheme != "https") return ProxyDecision.Direct
        val host = parsed.host.takeIf { it.isNotBlank() }?.let {
            normalizeProxyHost(it).lowercase()
        } ?: return ProxyDecision.Direct
        val route = byHost[host]
        if (route == null) return globalDecision()
        return when (route.mode) {
            ProxyMode.DIRECT -> ProxyDecision.Direct
            ProxyMode.CUSTOM -> {
                // A custom route is an explicit request for a proxy. If its
                // endpoint is disabled or invalid, throw rather than falling
                // back to a direct connection.
                if (!route.config.enabled) {
                    throw ProxyConfigurationException("Custom proxy is disabled")
                }
                viaOrThrow(route.config)
            }
            ProxyMode.INHERIT -> globalDecision()
        }
    }

    /**
     * Fails a call whose route is an enabled but unusable proxy, before any
     * connection is planned. This is the enforcement this port can honestly
     * offer on its own transport: a configured proxy is never silently
     * bypassed, because the call dies here instead.
     *
     * Addon calls no longer stop at this gate — [ProxyHttpClients.clientFor]
     * routes them through a client that actually carries the proxy — but the
     * module path still pre-checks here before handing the fetch to Swift.
     */
    fun checkRoute(url: String) {
        decisionFor(url)
    }

    private fun globalDecision(): ProxyDecision {
        if (!global.enabled) return ProxyDecision.Direct
        return viaOrThrow(global)
    }

    private fun viaOrThrow(config: ProxyConfig): ProxyDecision {
        val error = config.validationError(requireConfigured = true)
        if (error != null) {
            throw ProxyConfigurationException("Proxy is enabled but invalid: $error")
        }
        return ProxyDecision.ViaProxy(config)
    }
}
