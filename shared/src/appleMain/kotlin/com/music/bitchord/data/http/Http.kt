package com.music.bitchord.data.http

import io.ktor.client.HttpClient
import io.ktor.client.engine.darwin.Darwin
import io.ktor.client.plugins.contentnegotiation.ContentNegotiation
import io.ktor.serialization.kotlinx.json.json
import kotlinx.serialization.json.Json
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.plugins.timeout
import io.ktor.client.request.forms.FormDataContent
import io.ktor.client.request.get
import io.ktor.client.request.prepareGet
import io.ktor.client.request.header
import io.ktor.client.request.parameter
import io.ktor.client.request.post
import io.ktor.client.request.request
import io.ktor.client.request.setBody
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsBytes
import io.ktor.client.statement.bodyAsChannel
import io.ktor.client.statement.bodyAsText
import com.music.bitchord.data.innertube.PlayerClient
import com.music.bitchord.data.proxy.ClientRoute
import com.music.bitchord.data.proxy.ProxyHttpClients
import com.music.bitchord.data.proxy.crossRouteReroute
import com.music.bitchord.data.proxy.installProxyAwareRedirects
import com.music.bitchord.data.proxy.walkCrossRouteRedirects
import io.ktor.http.ContentType
import io.ktor.http.HttpMethod
import io.ktor.http.Parameters
import io.ktor.http.contentType
import io.ktor.utils.io.cancel
import io.ktor.utils.io.readRemaining
import kotlinx.io.readByteArray
import platform.Foundation.NSHTTPCookie
import platform.Foundation.NSHTTPCookieDomain
import platform.Foundation.NSHTTPCookieName
import platform.Foundation.NSHTTPCookiePath
import platform.Foundation.NSHTTPCookieSecure
import platform.Foundation.NSHTTPCookieStorage
import platform.Foundation.NSHTTPCookieValue
import platform.Foundation.NSURL
import platform.Foundation.NSURLSessionConfiguration
import kotlin.experimental.ExperimentalNativeApi
import platform.Foundation.HTTPShouldHandleCookies
import platform.Foundation.valueForHTTPHeaderField

/**
 * Apple actual of [Http] — Ktor's Darwin engine, **one** client.
 *
 * ## Why exactly one
 *
 * Upstream's `data/Http.kt` is a single OkHttp client and its header comment is
 * entirely about why the *innertube* calls and the *media* fetch must not be
 * separate stacks: googlevideo binds a stream URL to the connection context
 * that minted it, so a media fetch that resolves to a different address family
 * than the `player` request comes back 403. `Innertube` then wires itself
 * straight into it (`engine { preconfigured = Http.client }`).
 *
 * This used to be three clients — an API one, a lenient one, and a `mediaClient`
 * with `HTTPCookieStorage = null` — kept separate on the theory that googlevideo
 * must never see the account session. That theory does not survive contact with
 * how cookies work: a cookie jar is domain-scoped, so `.youtube.com` cookies
 * cannot reach `*.googlevideo.com` in the first place, and the separation bought
 * nothing while giving up the shared connection context. The comment it replaced
 * is the one this file's is modelled on.
 *
 * `expectSuccess` is off for the shared client and strictness is applied
 * explicitly by the few calls that need it ([postJson], [getText], [getBytes]),
 * so one client can serve both the calls that treat a 4xx as an error and the
 * ones that need to read a status — [getRaw], [postBytes], [getStatus] and
 * [probe], where a 403 is the answer rather than an error.
 *
 * ## The session cookie
 *
 * Sent as a request header, like upstream. Nothing mirrors it into
 * `cookieJar` — see the note on [Http]. [cookieJar] holds provider cookies
 * only, and is kept apart from the one the rest of the process uses.
 */
actual object Http {

    /**
     * A jar of the app's own. On iOS that is the app group's. The Mac download is
     * signed without a team, so to macOS the group belongs to somebody else:
     * opening its jar asked the listener for "access to data from other apps" at
     * every launch. There the jar lives in memory, and its cookies are written
     * again when they are needed.
     */
    @OptIn(ExperimentalNativeApi::class)
    private fun ownCookieStorage(): NSHTTPCookieStorage =
        NSURLSessionConfiguration.ephemeralSessionConfiguration.HTTPCookieStorage
            ?.takeIf { Platform.osFamily == OsFamily.MACOSX }
            ?: NSHTTPCookieStorage.sharedCookieStorageForGroupContainerIdentifier("group.app.bitchord.BitChord")

    private val cookieJar: NSHTTPCookieStorage =
        ownCookieStorage().also { jar ->
            // Builds before 1.0.8 let YouTube's identity cookies settle here and
            // in the process-wide store the Swift side's requests used.
            listOf(jar, NSHTTPCookieStorage.sharedHTTPCookieStorage).forEach { store ->
                store.cookies?.filterIsInstance<NSHTTPCookie>()
                    ?.filterNot { CredentialPolicy.jarServes(it.domain.removePrefix(".")) }
                    ?.forEach { store.deleteCookie(it) }
            }
        }

    /**
     * The one client. `httpShouldSetCookies` stays on so provider cookies
     * written by [setHostCookies] are sent, and so a provider's own `Set-Cookie`
     * rotations are honoured across requests. Neither reaches the account
     * session: nothing writes that here, and requests to Google hosts neither
     * read nor write the jar.
     */
    internal actual val client: HttpClient = HttpClient(Darwin) {
        engine {
            configureRequest {
                // An explicit account snapshot owns this request's Cookie
                // header. Do not let anonymous/provider jar cookies compete
                // with it when Foundation builds the actual request. Google
                // hosts never touch the jar at all: see [CredentialPolicy.jarServes].
                if (valueForHTTPHeaderField("Cookie") != null || !CredentialPolicy.jarServes(URL?.host)) {
                    HTTPShouldHandleCookies = false
                }
            }
            configureSession {
                HTTPShouldSetCookies = true
                HTTPCookieStorage = cookieJar
                // The app keeps what it needs itself. The system's own cache was a
                // second copy of every answer, written to disk as it arrived.
                URLCache = null
            }
        }
        install(ContentNegotiation) { json(Json { ignoreUnknownKeys = true; explicitNulls = false; encodeDefaults = true }) }
        install(HttpTimeout)
        expectSuccess = false
        followRedirects = false
    }.apply {
        // The shared redirect walk, gated on the direct route: a hop is
        // followed on this session only while both ends resolve to Direct and
        // CredentialPolicy allows it. A hop to a proxied or broken route is
        // handed back as the 3xx it is — following it here would connect
        // direct around a configured proxy — and the seam walks it by hand
        // onto the client the table decides (see walkCrossRouteRedirects).
        installProxyAwareRedirects(ClientRoute.Direct) { request ->
            hasProviderCookieForHost(request.url.host)
        }
    }

    /**
     * Whether the jar holds a provider cookie that would ride a request to
     * [host]. Jar cookies count as credentials for redirect policy, exactly
     * as the interceptor's own check counts them.
     */
    private fun hasProviderCookieForHost(host: String?): Boolean {
        val name = host?.lowercase() ?: return false
        return cookieJar.cookies?.filterIsInstance<NSHTTPCookie>()?.any { cookie ->
            val domain = cookie.domain.removePrefix(".").lowercase()
            name == domain || name.endsWith(".$domain")
        } == true
    }

    /** The same check for a full URL, for the seam's cross-route walk. */
    private fun hasProviderCookieForUrl(url: String): Boolean =
        hasProviderCookieForHost(runCatching { io.ktor.http.Url(url).host }.getOrNull())

    /** Throws for a non-2xx, standing in for what `expectSuccess = true` would. */
    private fun HttpResponse.requireSuccess(what: String) {
        val code = status.value
        if (code !in 200..299) {
            throw HttpStatusException(code)
        }
    }

    /**
     * The client [url] must be fetched with, honouring the proxy route table.
     *
     * Every outbound request this object makes goes through here rather than
     * touching [client] directly: a configured proxy — global or per-source —
     * is actually routed through, and a broken route fails the call before any
     * connection is planned rather than silently connecting direct.
     */
    private suspend fun clientFor(url: String): HttpClient =
        ProxyHttpClients.clientFor(url)

    @Throws(Exception::class)
    actual suspend fun postJson(
        url: String,
        body: String,
        headers: Map<String, String>,
        query: Map<String, String>,
        timeoutMillis: Long,
    ): String = clientFor(url).post(url) {
        contentType(ContentType.Application.Json)
        setBody(body)
        timeout {
            requestTimeoutMillis = timeoutMillis
            connectTimeoutMillis = 20_000
        }
        headers.forEach { (key, value) -> header(key, value) }
        query.forEach { (key, value) -> parameter(key, value) }
    }.also { it.requireSuccess("POST $url") }.bodyAsText()

    @Throws(Exception::class)
    actual suspend fun getText(
        url: String,
        headers: Map<String, String>,
        query: Map<String, String>,
        timeoutMillis: Long,
    ): String = walkCrossRouteRedirects(
        url, HttpMethod.Get, headers, query, hasProviderCookie = ::hasProviderCookieForUrl,
    ) { currentUrl, currentHeaders, currentQuery ->
        clientFor(currentUrl).get(currentUrl) {
            timeout {
                requestTimeoutMillis = timeoutMillis
                connectTimeoutMillis = 20_000
            }
            currentHeaders.forEach { (key, value) -> header(key, value) }
            currentQuery.forEach { (key, value) -> parameter(key, value) }
        }
    }.also { it.requireSuccess("GET $url") }.bodyAsText()

    @Throws(Exception::class)
    actual suspend fun getStatus(
        url: String,
        headers: Map<String, String>,
        query: Map<String, String>,
        timeoutMillis: Long,
    ): Int = walkCrossRouteRedirects(
        url, HttpMethod.Get, headers, query, hasProviderCookie = ::hasProviderCookieForUrl,
    ) { currentUrl, currentHeaders, currentQuery ->
        clientFor(currentUrl).get(currentUrl) {
            timeout {
                requestTimeoutMillis = timeoutMillis
                connectTimeoutMillis = 20_000
            }
            currentHeaders.forEach { (key, value) -> header(key, value) }
            currentQuery.forEach { (key, value) -> parameter(key, value) }
        }
    }.status.value

    @Throws(Exception::class)
    actual suspend fun getBytes(
        url: String,
        headers: Map<String, String>,
        timeoutMillis: Long,
    ): ByteArray = walkCrossRouteRedirects(
        url, HttpMethod.Get, headers, emptyMap(), hasProviderCookie = ::hasProviderCookieForUrl,
    ) { currentUrl, currentHeaders, _ ->
        clientFor(currentUrl).get(currentUrl) {
            timeout {
                requestTimeoutMillis = timeoutMillis
                connectTimeoutMillis = 20_000
            }
            currentHeaders.forEach { (key, value) -> header(key, value) }
        }
    }.also { it.requireSuccess("GET $url") }.bodyAsBytes()

    @Throws(Exception::class)
    actual suspend fun postForm(
        url: String,
        fields: Map<String, String>,
        headers: Map<String, String>,
        timeoutMillis: Long,
    ): String = clientFor(url).post(url) {
        timeout {
            requestTimeoutMillis = timeoutMillis
            connectTimeoutMillis = 20_000
        }
        headers.forEach { (key, value) -> header(key, value) }
        setBody(FormDataContent(Parameters.build {
            fields.forEach { (k, v) -> append(k, v) }
        }))
    }.bodyAsText()

    @Throws(Exception::class)
    actual suspend fun getRaw(
        url: String,
        headers: Map<String, String>,
        query: Map<String, String>,
        timeoutMillis: Long,
    ): RawHttpText {
        val response = walkCrossRouteRedirects(
            url, HttpMethod.Get, headers, query, hasProviderCookie = ::hasProviderCookieForUrl,
        ) { currentUrl, currentHeaders, currentQuery ->
            clientFor(currentUrl).get(currentUrl) {
                timeout {
                    requestTimeoutMillis = timeoutMillis
                    connectTimeoutMillis = 8_000
                }
                currentHeaders.forEach { (key, value) -> header(key, value) }
                currentQuery.forEach { (key, value) -> parameter(key, value) }
            }
        }
        val body = runCatching { response.bodyAsText() }.getOrNull()
        return RawHttpText(status = response.status.value, body = body)
    }

    @Throws(Exception::class)
    actual suspend fun postBytes(
        url: String,
        body: ByteArray,
        contentType: String,
        headers: Map<String, String>,
        timeoutMillis: Long,
    ): RawHttpBytes {
        val response = clientFor(url).post(url) {
            timeout {
                requestTimeoutMillis = timeoutMillis
                connectTimeoutMillis = 8_000
            }
            header("Content-Type", contentType)
            headers.forEach { (key, value) ->
                if (!key.equals("Content-Type", ignoreCase = true)) header(key, value)
            }
            setBody(body)
        }
        val bytes = runCatching { response.bodyAsBytes() }.getOrNull()
        return RawHttpBytes(
            status = response.status.value,
            body = bytes,
            contentType = response.headers[io.ktor.http.HttpHeaders.ContentType],
            contentRange = response.headers[io.ktor.http.HttpHeaders.ContentRange],
            contentLength = response.headers[io.ktor.http.HttpHeaders.ContentLength]?.toLongOrNull(),
        )
    }

    @Throws(Exception::class)
    actual suspend fun requestRaw(
        url: String,
        method: String,
        body: String?,
        headers: Map<String, String>,
        timeoutMillis: Long,
    ): RawHttpText {
        val httpMethod = HttpMethod(method)
        val response = walkCrossRouteRedirects(
            url, httpMethod, headers, emptyMap(), hasProviderCookie = ::hasProviderCookieForUrl,
        ) { currentUrl, currentHeaders, _ ->
            clientFor(currentUrl).request(currentUrl) {
                // Set on the builder rather than passed to `request`, because Ktor 3
                // has no `request(url, method)` overload — and a WebDAV method is a
                // perfectly ordinary token, so naming it is better than reaching for
                // the one verb Ktor does have an overload for.
                this.method = httpMethod
                timeout {
                    requestTimeoutMillis = timeoutMillis
                    connectTimeoutMillis = 20_000
                }
                currentHeaders.forEach { (key, value) -> header(key, value) }
                if (body != null) {
                    header("Content-Type", "application/xml; charset=utf-8")
                    setBody(body)
                }
            }
        }
        val text = runCatching { response.bodyAsText() }.getOrNull()
        return RawHttpText(status = response.status.value, body = text)
    }

    @Throws(Exception::class)
    actual suspend fun requestBytes(
        url: String,
        method: String,
        body: ByteArray,
        contentType: String,
        headers: Map<String, String>,
        timeoutMillis: Long,
    ): RawHttpBytes {
        val httpMethod = HttpMethod(method)
        val response = walkCrossRouteRedirects(
            url, httpMethod, headers, emptyMap(), hasProviderCookie = ::hasProviderCookieForUrl,
        ) { currentUrl, currentHeaders, _ ->
            clientFor(currentUrl).request(currentUrl) {
                this.method = httpMethod
                timeout {
                    // A hundred-megabyte FLAC on a slow connection is minutes, not
                    // seconds. The connect bound still applies, so a dead server is
                    // refused promptly rather than after the whole timeout.
                    requestTimeoutMillis = timeoutMillis
                    connectTimeoutMillis = 20_000
                }
                currentHeaders.forEach { (key, value) ->
                    if (!key.equals("Content-Type", ignoreCase = true)) header(key, value)
                }
                header("Content-Type", contentType)
                setBody(body)
            }
        }
        val bytes = runCatching { response.bodyAsBytes() }.getOrNull()
        return RawHttpBytes(
            status = response.status.value,
            body = bytes,
            contentType = response.headers[io.ktor.http.HttpHeaders.ContentType],
        )
    }

    @Throws(Exception::class)
    actual suspend fun getBytesRaw(
        url: String,
        headers: Map<String, String>,
        maxBytes: Int,
        timeoutMillis: Long,
    ): RawHttpBytes = getBytesRawWalking(url, headers, maxBytes, timeoutMillis, hop = 0)

    /**
     * [getBytesRaw] with the cross-route walk folded in. The walk lives inside
     * the execute block because the bounded read only exists there; a rerouted
     * hop re-enters this function on the client the table decides for the
     * destination, so the bound on bytes read is preserved per hop rather than
     * defeated by buffering the body through another client's pipeline.
     */
    private suspend fun getBytesRawWalking(
        url: String,
        headers: Map<String, String>,
        maxBytes: Int,
        timeoutMillis: Long,
        hop: Int,
    ): RawHttpBytes {
        return clientFor(url).prepareGet(url) {
            timeout {
                requestTimeoutMillis = timeoutMillis
                connectTimeoutMillis = 20_000
            }
            headers.forEach { (key, value) -> header(key, value) }
        }.execute { response ->
        val reroute = crossRouteReroute(
            response, HttpMethod.Get, headers, hop, ::hasProviderCookieForUrl,
        )
        if (reroute != null) {
            runCatching { response.bodyAsChannel().cancel(null) }
            return@execute getBytesRawWalking(
                reroute.destination, reroute.headers, maxBytes, timeoutMillis, hop + 1,
            )
        }
        val bytes = if (maxBytes >= Int.MAX_VALUE) {
            runCatching { response.bodyAsBytes() }.getOrNull()
        } else {
            // Bounded, then the connection is dropped. The alternative — reading a
            // hundred-megabyte body to keep its first eight kilobytes — is what makes
            // "the server ignored my range" expensive exactly when it is already
            // inconvenient. Same shape as `readProbeBytes`, for the same reason.
            try {
                val channel = response.bodyAsChannel()
                val taken = channel.readRemaining(maxBytes.toLong()).readByteArray()
                channel.cancel(null)
                taken
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                null
            }
        }
        RawHttpBytes(
            status = response.status.value,
            body = bytes,
            contentType = response.headers[io.ktor.http.HttpHeaders.ContentType],
            contentRange = response.headers[io.ktor.http.HttpHeaders.ContentRange],
            contentLength = response.headers[io.ktor.http.HttpHeaders.ContentLength]?.toLongOrNull(),
        )
        }
    }

    actual fun setHostCookies(originUrl: String, cookies: Map<String, String>) {
        val host = NSURL(string = originUrl)?.host ?: return
        val domain = when {
            host.endsWith("spotify.com") -> ".spotify.com"
            host.startsWith(".") -> host
            else -> ".$host"
        }
        cookies.forEach { (name, value) ->
            if (name.isBlank() || value.isBlank()) return@forEach
            val props: Map<Any?, Any> = mapOf(
                NSHTTPCookieName to name,
                NSHTTPCookieValue to value,
                NSHTTPCookieDomain to domain,
                NSHTTPCookiePath to "/",
                NSHTTPCookieSecure to "TRUE",
            )
            val cookie = NSHTTPCookie.cookieWithProperties(props) ?: return@forEach
            // Replace rather than accumulate. A jar is keyed by name/domain/path,
            // but a `Set-Cookie` with a different path would otherwise leave the
            // stale copy eligible to be sent first, and the provider would see
            // the credential we meant to replace.
            cookieJar.cookies?.let { existing ->
                (existing as List<*>).filterIsInstance<NSHTTPCookie>()
                    .filter { it.name == cookie.name && it.domain == cookie.domain }
                    .forEach { cookieJar.deleteCookie(it) }
            }
            cookieJar.setCookie(cookie)
        }
    }

    /**
     * A ranged GET with a short leash — upstream's stream `probe`.
     *
     * The range has to be as large as the real fetch will ask for, not a token
     * one. Upstream's reasoning, which this used to get wrong by two orders of
     * magnitude:
     *
     *  > A URL minted for a session Google has reservations about serves small
     *  > ranges to anybody — enough to pass a small probe — and then refuses
     *  > the multi-megabyte ranges actual listening is made of with a 403.
     *
     * A 16 KiB probe therefore passed URLs that died on the playback path,
     * which is what "it loads and then doesn't play" is made of. This asks for
     * [PlayerClient.rangeBytesFor] — the most the URL's own client will serve in
     * one range — and insists on [PROBE_READ_BYTES] actually arriving so a
     * response that stalls after its headers is a failure too.
     *
     * The headers are the ones the media fetch will really use
     * ([PlayerClient.mediaHeaders]), so this tests the request that matters.
     *
     * The range *starts* past [AUTH_BOUNDARY_BYTES] when the file is that long,
     * which is the part that catches the nastiest case. Some clients' URLs serve
     * the opening megabyte to anybody and 403 everything after it, so a probe of
     * the start passes and playback dies fifty seconds in — after the listener
     * has heard a bar of music and formed an opinion. Reading from just past the
     * boundary asks the question that actually decides whether the track will
     * finish.
     */
    @Throws(Exception::class)
    actual suspend fun probe(
        url: String,
        headers: Map<String, String>,
    ): ProbeResult {
        return try {
            val length = PlayerClient.lengthFromUrl(url)
            val range = PlayerClient.rangeBytesFor(url)
            val start = if (length != null && length > AUTH_BOUNDARY_BYTES + PROBE_READ_BYTES) {
                AUTH_BOUNDARY_BYTES
            } else {
                0L
            }
            val response = rangedGet(
                url, headers,
                from = start,
                length = if (length != null) minOf(range, length - start) else range,
            )
            val ct = response.contentType()?.toString()
            val status = response.status.value
            if (status in REFUSAL_CODES || status !in 200..299 && status != 416) {
                response.discardBody()
                return ProbeResult(status = status, contentType = ct, bodyArrived = false)
            }
            // Whether the bytes are the media the caller asked for is *not* decided
            // here. It was, once, and the test was "does the content type begin
            // `audio/`" — which refused every muxed `video/mp4`, i.e. exactly the
            // format a guest session is left with when adaptive audio is SABR-only,
            // and the one this engine can demux audio out of. The caller knows which
            // format it minted a URL for; this only reports what the server said.
            val bodyArrived = response.readProbeBytes()
            if (!bodyArrived) {
                return ProbeResult(status = status, contentType = ct, bodyArrived = false)
            }
            ProbeResult(status = status, contentType = ct, bodyArrived = true)
        } catch (_: Exception) {
            ProbeResult(status = -1, contentType = null, bodyArrived = false)
        }
    }

    private suspend fun rangedGet(
        url: String,
        headers: Map<String, String>,
        from: Long,
        length: Long,
    ): HttpResponse = walkCrossRouteRedirects(
        url, HttpMethod.Get, headers, emptyMap(), hasProviderCookie = ::hasProviderCookieForUrl,
    ) { currentUrl, currentHeaders, _ ->
        clientFor(currentUrl).get(currentUrl) {
            header("Range", "bytes=$from-${from + length - 1}")
            timeout { requestTimeoutMillis = PROBE_TIMEOUT_MS }
            currentHeaders.forEach { (key, value) -> header(key, value) }
        }
    }

    /** Read [PROBE_READ_BYTES] then cancel — do not drain the full ranged body. */
    private suspend fun HttpResponse.readProbeBytes(): Boolean = try {
        val channel = bodyAsChannel()
        val bytes = channel.readRemaining(PROBE_READ_BYTES).readByteArray()
        channel.cancel(null)
        bytes.size >= PROBE_READ_BYTES
    } catch (_: Exception) {
        false
    }

    private suspend fun HttpResponse.discardBody() {
        try {
            bodyAsChannel().cancel(null)
        } catch (_: Exception) {
            // already closed / never opened
        }
    }

    private val REFUSAL_CODES = setOf(403, 404, 410)
    private const val PROBE_TIMEOUT_MS = 6_000L

    /**
     * Where googlevideo stops authorising some clients' URLs.
     *
     * Upstream cites InnerTubeX's "CDN 403 after 1 MiB" for this: such a URL
     * serves the first megabyte to anyone and refuses the rest, so a probe that
     * only reads the opening cannot tell a good URL from a dead one.
     */
    private const val AUTH_BOUNDARY_BYTES = 1024L * 1024

    /** Enough of the answer to have to actually arrive, to catch a stalled body. */
    private const val PROBE_READ_BYTES = 16L * 1024
}
