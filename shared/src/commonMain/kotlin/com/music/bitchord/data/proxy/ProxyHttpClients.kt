package com.music.bitchord.data.proxy

import com.music.bitchord.data.http.CredentialPolicy
import com.music.bitchord.data.http.Http
import com.music.bitchord.data.sources.addon.AddonSessionTransport
import io.ktor.client.HttpClient
import io.ktor.client.plugins.HttpSend
import io.ktor.client.plugins.plugin
import io.ktor.client.request.HttpRequestBuilder
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpMethod
import io.ktor.http.URLBuilder
import io.ktor.http.takeFrom
import io.ktor.utils.io.cancel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.concurrent.Volatile

/**
 * The transport half of [ProxyRouter] for addon calls made over Ktor Darwin.
 *
 * [ProxyRouter] decides where a URL goes; this is what makes the decision real
 * on the Kotlin side. A Ktor Darwin client takes a proxy only as a whole-session
 * configuration — one `NSURLSession`, one `connectionProxyDictionary`, no
 * per-request hook a routing table can be installed into — so this keeps one
 * client per distinct route and hands out the right one when a request is
 * planned. It is the same arrangement the Swift `ProxyTransport` uses for
 * module fetches, which is why the two enforce the same table.
 *
 * Fail-closed, like the router itself:
 *
 *  - A route that is enabled but broken throws [ProxyConfigurationException]
 *    out of [ProxyRouter.decisionFor] before any connection is planned.
 *  - A SOCKS5 route throws here: URLSession cannot speak SOCKS5, and the call
 *    dies rather than connecting direct.
 *  - Proxy authentication travels in the session's proxy dictionary
 *    (`kCFProxyUsernameKey`/`kCFProxyPasswordKey`), which CFNetwork answers
 *    from under default challenge handling; a challenge that cannot be
 *    answered fails the request.
 *  - [ProxyDecision.Direct] — and only that — returns the shared direct client.
 *    Nothing on this path ever falls back to a direct connection on its own.
 */
internal class ProxyHttpClientCache(
    private val directClient: () -> HttpClient,
    private val proxiedFactory: (ProxyConfig) -> HttpClient,
) {

    private val lock = Mutex()

    @Volatile
    private var proxied: Map<String, HttpClient> = emptyMap()

    /**
     * The client [url] must be fetched with, or a thrown
     * [ProxyConfigurationException] when its route fails closed.
     *
     * Consulted per request — and per redirect hop, because the caller walks
     * redirects by hand and asks again for each new address.
     */
    suspend fun clientFor(url: String): HttpClient =
        when (val decision = ProxyRouter.decisionFor(url)) {
            ProxyDecision.Direct -> directClient()
            is ProxyDecision.ViaProxy -> proxiedClient(decision.config)
        }

    private suspend fun proxiedClient(config: ProxyConfig): HttpClient {
        if (config.protocol == ProxyProtocol.SOCKS5) {
            throw ProxyConfigurationException(
                "SOCKS5 proxies are not supported on Apple platforms; the request was not sent"
            )
        }
        val key = cacheKey(config)
        proxied[key]?.let { return it }
        // Created under the lock so two coroutines arriving together on a new
        // endpoint share one client rather than leaking a duplicate session.
        return lock.withLock {
            proxied[key] ?: proxiedFactory(config).also { created ->
                proxied = proxied + (key to created)
            }
        }
    }

    /**
     * Drops every proxied client, closing its session.
     *
     * Called when the route table is republished: a session opened through an
     * old route must not carry the next request around a new one, and a rotated
     * proxy password is picked up only by a freshly configured session.
     */
    fun invalidate() {
        val old = proxied
        proxied = emptyMap()
        old.values.forEach { client -> runCatching { client.close() } }
    }

    /**
     * The password is deliberately excluded from the key, as in the Swift
     * transport: a rotation is picked up when the route table is republished
     * and [invalidate] runs, not by keying every secret.
     */
    private fun cacheKey(config: ProxyConfig): String =
        "${config.protocol.name}://${config.username}@${config.host}:${config.port}"
}

/**
 * The production [ProxyHttpClientCache]: direct calls take the shared
 * [Http.client], proxied calls take a dedicated Ktor Darwin client built per
 * endpoint by [newProxiedHttpClient].
 */
internal object ProxyHttpClients {

    /**
     * Tests substitute a fake-factory cache here to watch addon calls being
     * routed; production never reassigns it.
     */
    internal var cache: ProxyHttpClientCache = ProxyHttpClientCache(
        directClient = { Http.client },
        proxiedFactory = ::newProxiedHttpClient,
    )

    /** The client [url] must be fetched with; fails closed on a broken route. */
    suspend fun clientFor(url: String): HttpClient = cache.clientFor(url)

    /** Drops every proxied client; called when the route table changes. */
    fun invalidateProxiedClients() = cache.invalidate()
}

/**
 * Builds the Ktor Darwin client that routes every request through [config].
 *
 * Apple-only: the proxy is applied to the session's `connectionProxyDictionary`
 * in `configureSession`, which no non-Darwin engine has.
 */
internal expect fun newProxiedHttpClient(config: ProxyConfig): HttpClient

/**
 * Whether [first] and [second] name the same proxy endpoint.
 *
 * The password is deliberately excluded, as in the Swift transport and in
 * [ProxyHttpClientCache]'s cache key: a rotation is picked up when the route
 * table is republished and the clients are invalidated, not by keying every
 * secret.
 */
internal fun sameEndpoint(first: ProxyConfig, second: ProxyConfig): Boolean =
    first.protocol == second.protocol &&
        first.host.equals(second.host, ignoreCase = true) &&
        first.port == second.port &&
        first.username == second.username

/**
 * Whether [destination] resolves to the same proxy endpoint as [config].
 *
 * Used by the proxied client's redirect interceptor: a redirect is followed on
 * the current session only when the destination's route resolves to the same
 * proxy endpoint. A destination that resolves to direct, to a different proxy,
 * or to a broken route returns false — the 3xx is returned to the caller,
 * which re-consults the route table for the next hop.
 *
 * Internal for tests; not part of the public API.
 */
internal fun sameProxyRoute(from: String, destination: String, config: ProxyConfig): Boolean {
    val fromDecision = runCatching { ProxyRouter.decisionFor(from) }.getOrNull() ?: return false
    val destDecision = runCatching { ProxyRouter.decisionFor(destination) }.getOrNull() ?: return false
    if (fromDecision !is ProxyDecision.ViaProxy || destDecision !is ProxyDecision.ViaProxy) return false
    return sameEndpoint(fromDecision.config, destDecision.config) &&
        sameEndpoint(fromDecision.config, config)
}

// ── Redirect walking, shared by the direct and proxied clients ──────────

/** The most redirect hops one client's interceptor follows before handing the 3xx back. */
internal const val MAX_REDIRECT_HOPS = 5

/** The most cross-route hops the [Http] seam walks by hand before returning the 3xx. */
internal const val MAX_CROSS_ROUTE_REDIRECT_HOPS = 5

internal val REDIRECT_STATUSES = setOf(301, 302, 303, 307, 308)

/** Headers that must not ride a cross-origin redirect hop. */
internal val CROSS_ORIGIN_STRIPPED_HEADERS = listOf(
    "Authorization", "Cookie", "Origin", "X-Origin", "Referer",
    "X-Goog-Visitor-Id", "X-Goog-PageId", "X-Goog-AuthUser",
)

/** The route a client sits on, for the per-hop same-route check. */
internal sealed interface ClientRoute {
    data object Direct : ClientRoute
    data class Proxied(val config: ProxyConfig) : ClientRoute
}

/**
 * Whether the client sitting on [current] may follow the hop [from] →
 * [destination] on its own session.
 *
 * Two gates, both fail-closed:
 *
 *  - [CredentialPolicy.mayRedirect] — no https→http downgrade, no credentials
 *    embedded in the target, and no credentialed cross-origin hop.
 *  - The proxy table — a direct client follows the hop only while both ends
 *    resolve to [ProxyDecision.Direct]; a proxied client only while both ends
 *    resolve to its own endpoint ([sameProxyRoute]). A hop whose destination
 *    resolves to a proxy, a different proxy, or a broken route is **not**
 *    followed here: following it would send the request over the wrong route,
 *    and for the direct client that is exactly the leak this gate exists to
 *    prevent. The 3xx goes back to the caller unfollowed instead.
 */
internal fun mayFollowRedirectOnClient(
    current: ClientRoute,
    from: String,
    destination: String,
    carriesCredentials: Boolean,
): Boolean {
    if (!CredentialPolicy.mayRedirect(from, destination, carriesCredentials)) return false
    return when (current) {
        ClientRoute.Direct ->
            runCatching { ProxyRouter.decisionFor(from) }.getOrNull() == ProxyDecision.Direct &&
                runCatching { ProxyRouter.decisionFor(destination) }.getOrNull() == ProxyDecision.Direct
        is ClientRoute.Proxied -> sameProxyRoute(from, destination, current.config)
    }
}

/**
 * Installs the redirect walk every routed client shares: GET/HEAD hops are
 * followed on this client's own session while [mayFollowRedirectOnClient]
 * allows them, up to [MAX_REDIRECT_HOPS]; anything else — a cross-route hop, a
 * credential-policy refusal, a missing `Location` — is returned to the caller
 * as the 3xx it actually is.
 *
 * Cross-route hops are deliberately **not** followed here. A Ktor client takes
 * its proxy as a whole-session configuration, so the next hop belongs on
 * whichever client [ProxyHttpClients.clientFor] decides for the destination;
 * the [Http] seam walks those hops by hand ([walkCrossRouteRedirects]) and
 * addon calls already walk them themselves.
 *
 * [hasProviderCookie] lets the direct client count its cookie jar as
 * credentials; proxied sessions carry no jar and use the default.
 */
internal fun HttpClient.installProxyAwareRedirects(
    current: ClientRoute,
    hasProviderCookie: (HttpRequestBuilder) -> Boolean = { false },
) {
    plugin(HttpSend).intercept { initial ->
        if (initial.attributes.getOrNull(AddonSessionTransport.noRedirects) == true) {
            return@intercept execute(initial)
        }
        var request = initial
        var call = execute(request)
        repeat(MAX_REDIRECT_HOPS) {
            if (call.response.status.value !in REDIRECT_STATUSES ||
                request.method !in setOf(HttpMethod.Get, HttpMethod.Head)
            ) return@intercept call
            val location = call.response.headers["Location"] ?: return@intercept call
            val from = request.url.build().toString()
            val destination = URLBuilder(request.url).apply { takeFrom(location) }.build().toString()
            val carriesCredentials = hasProviderCookie(request) || request.headers.names().any {
                it.equals("Authorization", true) || it.equals("Cookie", true) || it.startsWith("X-Goog-", true)
            }
            if (!mayFollowRedirectOnClient(current, from, destination, carriesCredentials)) {
                return@intercept call
            }
            val next = HttpRequestBuilder().apply {
                takeFrom(request)
                url.takeFrom(destination)
                if (!CredentialPolicy.sameOrigin(from, destination)) {
                    CROSS_ORIGIN_STRIPPED_HEADERS.forEach { headers.remove(it) }
                }
            }
            call.response.bodyAsChannel().cancel(null)
            request = next
            call = execute(request)
        }
        call
    }
}

// ── Cross-route hops, walked by the Http seam ───────────────────────────

/** What the [Http] seam does with a 3xx its client returned unfollowed. */
internal sealed interface CrossRouteHop {
    /** Re-issue the request for [destination] with [headers] on the client the table decides. */
    data class Reroute(val destination: String, val headers: Map<String, String>) : CrossRouteHop
    /** Return the 3xx to the caller unfollowed. */
    data object ReturnUnfollowed : CrossRouteHop
}

/**
 * Decides what the [Http] seam does with one unfollowed redirect hop.
 *
 * The client that produced the 3xx already refused to follow it — either
 * because the hop crosses routes or because a policy gate refused it — so this
 * re-applies the same rules from the seam's side and answers only the one
 * question the seam can honestly answer: may the next hop be re-issued, on the
 * client the route table decides for the destination?
 *
 * A hop is rerouted only when it is a GET/HEAD carrying no credentials (no
 * `Authorization`/`Cookie`/`X-Goog-*` header and no provider cookie for the
 * host), [CredentialPolicy.mayRedirect] allows it, and its destination resolves
 * to a **different** route than the URL that produced the 3xx. Everything else
 * — a downgrade, an embedded-credential target, a credentialed hop, a POST, a
 * same-route destination (that hop belongs to the client's own walk, or its
 * budget is spent) — comes back [CrossRouteHop.ReturnUnfollowed].
 *
 * A destination whose route is broken still plans as a reroute: the seam's
 * [ProxyHttpClients.clientFor] then throws [ProxyConfigurationException],
 * failing the call closed rather than connecting direct.
 *
 * [hasProviderCookie] answers whether the jar holds a provider cookie for the
 * URL that produced the 3xx; the direct client's jar counts as credentials.
 */
internal fun planCrossRouteHop(
    from: String,
    location: String,
    method: HttpMethod,
    headers: Map<String, String>,
    hasProviderCookie: Boolean,
): CrossRouteHop {
    if (method != HttpMethod.Get && method != HttpMethod.Head) return CrossRouteHop.ReturnUnfollowed
    val destination = runCatching {
        URLBuilder(from).apply { takeFrom(location) }.build().toString()
    }.getOrNull() ?: return CrossRouteHop.ReturnUnfollowed
    val carriesCredentials = hasProviderCookie || headers.keys.any {
        it.equals("Authorization", true) || it.equals("Cookie", true) || it.startsWith("X-Goog-", true)
    }
    if (!CredentialPolicy.mayRedirect(from, destination, carriesCredentials)) {
        return CrossRouteHop.ReturnUnfollowed
    }
    val fromDecision = runCatching { ProxyRouter.decisionFor(from) }.getOrNull()
    val destDecision = runCatching { ProxyRouter.decisionFor(destination) }.getOrNull()
    if (sameRouteDecision(fromDecision, destDecision)) {
        return CrossRouteHop.ReturnUnfollowed
    }
    // A hop carrying credentials never crosses routes: the credential policy
    // above already refuses the cross-origin ones, and a same-origin hop is
    // same-route by construction (routes are keyed by host). This guard is
    // defense in depth against a table that changes mid-walk.
    if (carriesCredentials) return CrossRouteHop.ReturnUnfollowed
    val nextHeaders = if (CredentialPolicy.sameOrigin(from, destination)) {
        headers
    } else {
        headers.filterKeys { key -> CROSS_ORIGIN_STRIPPED_HEADERS.none { it.equals(key, ignoreCase = true) } }
    }
    return CrossRouteHop.Reroute(destination, nextHeaders)
}

/** Whether two route decisions name the same route; a broken route matches nothing. */
private fun sameRouteDecision(first: ProxyDecision?, second: ProxyDecision?): Boolean =
    when {
        first == null || second == null -> false
        first == ProxyDecision.Direct && second == ProxyDecision.Direct -> true
        first is ProxyDecision.ViaProxy && second is ProxyDecision.ViaProxy ->
            sameEndpoint(first.config, second.config)
        else -> false
    }

/**
 * The reroute [response] calls for, or null when it is returned to the caller
 * as-is. Reads the URL that actually produced the response off the call, so a
 * hop the client's own interceptor already walked same-route is planned from
 * the right `from`.
 */
internal fun crossRouteReroute(
    response: HttpResponse,
    method: HttpMethod,
    headers: Map<String, String>,
    hop: Int,
    hasProviderCookie: (String) -> Boolean,
): CrossRouteHop.Reroute? {
    if (hop >= MAX_CROSS_ROUTE_REDIRECT_HOPS) return null
    if (response.status.value !in REDIRECT_STATUSES) return null
    val location = response.headers["Location"] ?: return null
    val from = response.call.request.url.toString()
    return planCrossRouteHop(from, location, method, headers, hasProviderCookie(from))
        as? CrossRouteHop.Reroute
}

/**
 * Issues one request through [issue] and walks cross-route redirect hops by
 * hand, re-consulting the route table per hop via [ProxyHttpClients.clientFor]
 * inside [issue].
 *
 * This is the seam's half of redirect handling: the clients follow same-route
 * hops inside their own interceptor and hand a cross-route 3xx back
 * unfollowed; this re-issues those hops on the client the table decides for
 * the destination, boundedly ([MAX_CROSS_ROUTE_REDIRECT_HOPS]). Each hop is a
 * fresh request on the right client, so streaming callers keep their streaming
 * semantics — no hop is ever executed by buffering it through another
 * client's pipeline. The query map applies to the first hop only; a resolved
 * `Location` already carries its own query.
 *
 * A reroute whose destination route is broken throws out of [issue]'s
 * [ProxyHttpClients.clientFor] — fail closed, never direct.
 */
internal suspend fun walkCrossRouteRedirects(
    url: String,
    method: HttpMethod,
    headers: Map<String, String>,
    query: Map<String, String>,
    hop: Int = 0,
    hasProviderCookie: (String) -> Boolean = { false },
    issue: suspend (url: String, headers: Map<String, String>, query: Map<String, String>) -> HttpResponse,
): HttpResponse {
    val response = issue(url, headers, query)
    val reroute = crossRouteReroute(response, method, headers, hop, hasProviderCookie) ?: return response
    response.bodyAsChannel().cancel(null)
    return walkCrossRouteRedirects(
        reroute.destination, method, reroute.headers, emptyMap(), hop + 1, hasProviderCookie, issue,
    )
}
