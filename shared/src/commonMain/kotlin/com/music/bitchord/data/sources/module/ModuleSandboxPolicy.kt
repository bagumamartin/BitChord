package com.music.bitchord.data.sources.module

import com.music.bitchord.data.sources.HostAddress
import io.ktor.http.Url

/**
 * Network and resource policy for untrusted module JavaScript — port of the
 * URL-judging half of upstream
 * `data/sources/module/ModuleSandboxPolicy.kt`.
 *
 * A module is remote code. Its `fetch` bridge must not become an SSRF pivot
 * into the phone's LAN or cloud metadata endpoints, and a remote module must
 * not be able to use plain HTTP. A module served from a local/LAN index keeps
 * local-network access, because that is the only way a self-hosted module can
 * reach its own backend.
 *
 * Everything here judges the URL *as written* — scheme, and hosts that are IP
 * literals or `localhost` — because a host name says nothing about where it
 * points. Upstream adds a second layer that judges every address a name
 * resolves to at connect time ([SandboxDns] over OkHttp's `Dns`); no equivalent
 * hook exists under Ktor's Darwin engine, so that half is not ported and the
 * gap is named here rather than papered over. The Swift host that runs the
 * module script consults [allowsDestination] before each fetch through
 * [com.music.bitchord.data.sources.SourceResolverBridge.moduleFetchAllowed].
 */
object ModuleSandboxPolicy {

    const val MAX_RESPONSE_BYTES = 8L * 1024 * 1024
    const val MAX_MODULE_BYTES = 2L * 1024 * 1024
    const val MAX_REDIRECTS = 3
    const val MEMORY_LIMIT_BYTES = 64L * 1024 * 1024
    const val EVALUATION_TIMEOUT_MS = 60_000L

    private fun parseHttp(url: String): Url? = runCatching {
        Url(url.trim()).takeIf {
            it.protocol.name.equals("http", ignoreCase = true) ||
                it.protocol.name.equals("https", ignoreCase = true)
        }
    }.getOrNull()

    /**
     * Whether a module may fetch [targetUrl].
     *
     * Public HTTPS destinations are always allowed. A private/loopback target
     * is allowed only when the module itself was served from the same host or
     * from another local/private host. Link-local metadata is never allowed,
     * and plain HTTP to a public host never is.
     */
    fun allowsDestination(targetUrl: String, fetchBase: String): Boolean {
        val target = parseHttp(targetUrl) ?: return false
        if (target.host.isBlank()) return false
        if (HostAddress.isLinkLocalHost(target.host)) return false
        val targetLocal = HostAddress.isLocalOrPrivateHost(target.host)
        if (target.protocol.name.equals("http", ignoreCase = true) && !targetLocal) return false
        if (!targetLocal) return true
        val base = parseHttp(fetchBase) ?: return false
        return target.host.equals(base.host, ignoreCase = true) ||
            HostAddress.isLocalOrPrivateHost(base.host)
    }

    /** Cross-host redirects keep only the generic User-Agent. */
    fun headersForRedirect(
        fromUrl: String,
        toUrl: String,
        headers: Map<String, String>,
    ): Map<String, String> {
        val fromHost = parseHttp(fromUrl)?.host
        val toHost = parseHttp(toUrl)?.host
        if (fromHost != null && toHost != null && fromHost.equals(toHost, ignoreCase = true)) {
            return headers
        }
        return headers.filterKeys { it.equals("User-Agent", ignoreCase = true) }
    }

    /**
     * Whether a module served from [fetchBase] may reach private addresses:
     * only when that base is written as a private literal or `localhost`.
     */
    fun baseAllowsPrivate(fetchBase: String): Boolean =
        parseHttp(fetchBase)?.host?.let(HostAddress::isLocalOrPrivateHost) == true

    /** Module code and indexes must be HTTPS unless self-hosted locally. */
    fun allowsModuleDownload(url: String): Boolean {
        val parsed = parseHttp(url) ?: return false
        return parsed.protocol.name.equals("https", ignoreCase = true) ||
            HostAddress.isLocalOrPrivateHost(parsed.host)
    }
}
