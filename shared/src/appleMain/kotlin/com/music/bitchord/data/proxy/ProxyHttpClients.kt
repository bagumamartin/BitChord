package com.music.bitchord.data.proxy

import io.ktor.client.HttpClient
import io.ktor.client.engine.darwin.Darwin
import io.ktor.client.plugins.HttpTimeout

/**
 * Apple actual of [newProxiedHttpClient] — one Ktor Darwin client whose
 * `NSURLSession` carries [config]'s proxy as a whole-session configuration.
 *
 * Mirrors the Swift `ProxyTransport`'s proxied session: the same
 * `connectionProxyDictionary` keys (the HTTP and HTTPS pairs, plus
 * `kCFProxyUsernameKey`/`kCFProxyPasswordKey` when the endpoint names a
 * login), no cookie jar.
 *
 * Proxy authentication is answered by CFNetwork from the dictionary
 * credentials under default challenge handling — Ktor's session delegate
 * performs default handling when no challenge handler is installed. A
 * challenge that cannot be answered fails the request; nothing here falls back
 * to a direct connection.
 *
 * Ktor's own `proxy` engine setting is deliberately not used: it sets only the
 * HTTP keys, carries no credentials, and will map SOCKS into a dictionary —
 * a route this app refuses — rather than failing closed.
 *
 * ## Redirect handling
 *
 * The client installs the shared [installProxyAwareRedirects] walk gated on
 * its own route: a GET/HEAD hop is followed on this session only while both
 * ends resolve to this proxy endpoint ([sameProxyRoute]) and [CredentialPolicy]
 * allows it. A hop to a direct-routed host, a different proxy, or a broken
 * route is returned as the 3xx it is — following it here would send it through
 * the wrong proxy. The caller re-routes the next hop: the shared `Http` seam
 * walks cross-route hops by hand ([walkCrossRouteRedirects]), and addon calls
 * walk them themselves, re-consulting [ProxyHttpClients.clientFor] per hop.
 */
internal actual fun newProxiedHttpClient(config: ProxyConfig): HttpClient = HttpClient(Darwin) {
    engine {
        configureSession {
            connectionProxyDictionary = buildMap<Any?, Any?> {
                put("HTTPEnable", 1)
                put("HTTPProxy", config.host)
                put("HTTPPort", config.port)
                put("HTTPSEnable", 1)
                put("HTTPSProxy", config.host)
                put("HTTPSPort", config.port)
                if (config.username.isNotEmpty()) {
                    put("kCFProxyUsernameKey", config.username)
                    put("kCFProxyPasswordKey", config.password)
                }
            }
            // Addon calls carry their credential in the URL path, never in a
            // cookie jar; the app group's jar stays off this session entirely.
            HTTPShouldSetCookies = false
            HTTPCookieStorage = null
        }
    }
    followRedirects = false
    expectSuccess = false
    // Same plugin the shared client installs, so the per-request timeouts
    // addon calls set are honoured on proxied routes too.
    install(HttpTimeout)
}.apply {
    // No cookie jar on this session, so the provider-cookie check defaults
    // to false; the gate is this session's own proxy endpoint.
    installProxyAwareRedirects(ClientRoute.Proxied(config))
}
