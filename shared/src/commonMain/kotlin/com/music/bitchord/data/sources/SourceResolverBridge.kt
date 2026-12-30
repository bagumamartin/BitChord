package com.music.bitchord.data.sources

import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.model.Song
import com.music.bitchord.data.proxy.ProxyMode
import com.music.bitchord.data.proxy.ProxyProtocol
import com.music.bitchord.data.proxy.ProxyDecision
import com.music.bitchord.data.proxy.ProxyRouter
import com.music.bitchord.data.proxy.SourceProxy
import com.music.bitchord.data.settings.AppSettings
import com.music.bitchord.data.settings.AudioQuality
import com.music.bitchord.data.sources.addon.AddonRefresh
import com.music.bitchord.data.sources.addon.AddonUrlCodec
import com.music.bitchord.data.sources.module.ModuleSandboxPolicy
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Swift-facing seam over [SourceResolver].
 *
 * Deliberately shaped around the four decisions the host actually has to make at
 * a moment of playback, rather than exposing the resolver's internals:
 *
 *  - [canSubstituteForYouTube] — cheap, synchronous, and asked from the cache and
 *    the read-ahead *before* anyone has searched, so it has to be answerable from
 *    the source list alone.
 *  - [substituteForYouTube] — the latency-critical race, run before a queued YouTube
 *    track is resolved.
 *  - [prefetchSubstitute] — the same race, earlier, narrowed to the sources quick
 *    enough to be worth asking speculatively.
 *  - [upgradeFor] — the unhurried second look, run with sound already playing.
 *  - [forDownload] — the one whose answer becomes a file rather than a stream.
 *
 * [worthSwapping] and [sameRecordingAs] are exposed because the host has to apply
 * the *same* judgements when it adopts or refuses a swap. They used to be
 * reimplemented in Swift, which is how the two copies came to disagree: the
 * Swift one had no Dolby-Atmos rule and its `canSubstitute` merely checked whether
 * any source URL was configured, so a source ranked *last* counted as a reason to
 * substitute.
 */
object SourceResolverBridge {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true }

    fun interface StreamCallback {
        fun onResult(json: String?, message: String?)
    }

    fun interface AnswerCallback {
        fun onResult(answer: Boolean)
    }

    // ── Cheap, synchronous ────────────────────────────────────────────��─────

    /**
     * Whether anything outranks YouTube.
     *
     * The real check — the ranked list, not "is a URL configured". The old Swift
     * version returned true if *any* source was set at all, including one ranked
     * below YouTube, so every queued track paid a pointless race for a source that
     * could not have won it.
     */
    fun canSubstituteForYouTube(): Boolean = runCatching { SourceResolver.canSubstituteForYouTube() }.getOrDefault(false)

    /** A stream that genuinely satisfies the request, for a track already playing. */
    fun worthSwapping(candidateJson: String, playingJson: String?): Boolean {
        val candidate = readFormat(candidateJson) ?: return false
        val playing = playingJson?.let { readFormat(it) }
        return SourceResolver.worthSwapping(candidate, playing)
    }

    /** Whether two runtimes are close enough to be the same recording. */
    fun sameRecordingAs(candidateSec: Int?, playingSec: Int?): Boolean =
        SourceResolver.sameRecordingAs(candidateSec, playingSec)

    // ── The races ───────────────────────────────────────────────────────────

    /** The stream for a queued YouTube track from a source ranked above it. */
    fun substituteForYouTube(
        title: String,
        artist: String,
        durationSec: Int?,
        album: String?,
        isExplicit: Boolean?,
        isVideo: Boolean,
        callback: StreamCallback,
    ) = lookup(callback) {
        val target = TrackMatcher.Target(title, artist, durationSec, album, isExplicit, isVideo)
        SourceResolver.substituteForYouTube(target)
    }

    /**
     * The stream for one addon search row, by its `src:` key — the path a search
     * result takes when it is tapped.
     *
     * [SourceResolver.resolve] opens the row's own source first and may fall
     * through to another enabled one, so a row whose source has since died is
     * still a playable track rather than a dead click.
     */
    fun resolveAddonTrack(
        key: String,
        title: String,
        artist: String,
        durationSec: Int?,
        callback: StreamCallback,
    ) = lookup(callback) {
        val parsed = SourceRegistry.parseTrackKey(key) ?: return@lookup null
        val target = TrackMatcher.Target(title, artist, durationSec)
        SourceResolver.resolve(parsed.first, parsed.second, target)
    }

    /**
     * The unhurried second look for a track already playing.
     *
     * @param playingJson what the listener is hearing now, as a
     *   [StreamFormat] document or null when unmeasured. A null floor is treated as
     *   one nothing lossy clears: a swap that might be a downgrade is worse than no
     *   swap at all.
     * @param servedBy the config id already serving the track, so it is not asked
     *   again for a stream it would only reproduce.
     */
    fun upgradeFor(
        title: String,
        artist: String,
        durationSec: Int?,
        album: String?,
        isExplicit: Boolean?,
        isVideo: Boolean,
        playingJson: String?,
        servedBy: String?,
        callback: StreamCallback,
    ) = lookup(callback) {
        val target = TrackMatcher.Target(title, artist, durationSec, album, isExplicit, isVideo)
        val playing = playingJson?.let { readFormat(it) }
        SourceResolver.upgradeFor(target, playing, servedBy)
    }

    /**
     * The best copy within the next-track preparation window, including slow addons.
     *
     * The caller is expected to **pin** a returned stream before caching any of it,
     * or playback re-runs the race and may land on a different source — writing a
     * second file into the cache entry the warm one already half-filled.
     */
    fun prefetchSubstitute(
        title: String,
        artist: String,
        durationSec: Int?,
        album: String?,
        isExplicit: Boolean?,
        isVideo: Boolean,
        callback: StreamCallback,
    ) = lookup(callback) {
        val target = TrackMatcher.Target(title, artist, durationSec, album, isExplicit, isVideo)
        SourceResolver.prefetchSubstitute(target)
    }

    /** The same song from any other enabled source, for when YouTube blocks the network. */
    fun standInForBlockedYouTube(
        title: String,
        artist: String,
        durationSec: Int?,
        album: String?,
        isExplicit: Boolean?,
        isVideo: Boolean,
        callback: StreamCallback,
    ) = lookup(callback) {
        val target = TrackMatcher.Target(title, artist, durationSec, album, isExplicit, isVideo)
        SourceResolver.standInForBlockedYouTube(target)
    }

    /** The copy worth keeping as a file over whatever YouTube's ladder would give. */
    fun forDownload(
        title: String,
        artist: String,
        durationSec: Int?,
        album: String?,
        isExplicit: Boolean?,
        isVideo: Boolean,
        quality: String,
        callback: StreamCallback,
    ) = launch(callback) {
        val target = TrackMatcher.Target(title, artist, durationSec, album, isExplicit, isVideo)
        val request = SourceResolver.requestForDownload(
            com.music.bitchord.data.settings.DownloadQuality.fromName(quality),
        )
        SourceResolver.forDownload(target, request)?.let { callback.onResult(it.encode(), null) }
            ?: callback.onResult(null, null)
    }

    /**
     * The ceiling in force on the connection as it is right now.
     *
     * Answered here rather than in the host because the question is not "what is
     * the setting" — it is "which of two settings applies to the connection that
     * is up, and is that connection metered". That is derived state, it lives in
     * [AppSettings], and a host that assembled it from the two settings itself
     * would be one refactor away from making a mobile-data choice follow someone
     * onto Wi-Fi.
     */
    fun activeCeiling(): String = ceiling(AppSettings.meteredConnection.value).name

    /**
     * Whether the connection up right now is the metered one.
     *
     * Asked alongside [activeCeiling] because the row's "not used on …" line has
     * to name *which* connection, and a ceiling on its own cannot say that. It is
     * derived from the OS rather than stored, so there is no key to read and this
     * is the only honest place to get it.
     */
    fun activeConnectionIsMetered(): Boolean = AppSettings.meteredConnection.value == true

    /** Whether a source of [kind] is worth asking on the connection as it is. */
    fun activeCeilingPermits(kind: String): Boolean {
        val name = ceiling(AppSettings.meteredConnection.value)
        val sourceKind = SourceKind.entries.firstOrNull { it.name == kind } ?: return true
        return name.permits(sourceKind)
    }

    private fun ceiling(metered: Boolean?): AudioQuality =
        if (metered == true) AppSettings.audioQualityCellular.value
        else AppSettings.audioQualityWifi.value

    /**
     * Whether a source of [kind] is worth asking at [quality].
     *
     * Exposed because the sources screen has to say "on, but not today" when the
     * connection's ceiling is below what a source is for. The policy — which
     * ceilings skip which kinds — is a property of the ceiling rather than of the
     * source, so it belongs in one place; a copy in the host would drift from it
     * and the screen would eventually claim a source is being used when it is
     * not.
     */
    fun permits(quality: String, kind: String): Boolean {
        val ceiling = when (quality) {
            "LOW" -> AudioQuality.LOW
            "MEDIUM" -> AudioQuality.MEDIUM
            "HIGH" -> AudioQuality.HIGH
            else -> AudioQuality.LOSSLESS
        }
        val sourceKind = SourceKind.entries.firstOrNull { it.name == kind } ?: return true
        return ceiling.permits(sourceKind)
    }

    // ── Registry, for the sources screen ────────────────────────────────────

    fun interface ConfigsCallback {
        fun onResult(json: String?)
    }

    fun interface HealthCallback {
        fun onResult(configId: String, health: String, detail: String)
    }

    fun interface ActionCallback {
        fun onResult(ok: Boolean, message: String?)
    }

    /** Every configured source, as a document the sources screen can read. */
    fun configs(callback: ConfigsCallback) {
        val document = runCatching { json.encodeToString(ConfigListing.serializer(), readConfigs()) }.getOrNull()
        callback.onResult(document)
    }

    /** Reachability for one configured source, or for a candidate not yet saved. */
    fun health(configId: String, callback: HealthCallback) {
        scope.launch {
            val health = try {
                withTimeoutOrNull(15_000) {
                    val config = SourceRegistry.config(configId)
                    if (config != null) SourceRegistry.probeCandidate(config)
                    else com.music.bitchord.data.sources.SourceHealth.Rejected("Unknown source")
                } ?: com.music.bitchord.data.sources.SourceHealth.Unreachable("The source did not answer in time. Try again.")
            } catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (_: Exception) {
                com.music.bitchord.data.sources.SourceHealth.Unreachable("The source could not be checked. Try again.")
            }
            callback.onResult(configId, healthName(health), healthDetail(health))
        }
    }

    /**
     * Health for a config that has not been saved — the editor's Test button.
     *
     * Takes the kind as a *name* rather than a [SourceConfig], so the editor can
     * open for a kind it has no enum case for and a kind added to the registry
     * becomes editable without a second list kept in step on the other side of
     * the bridge.
     */
    fun probeCandidate(
        kind: String,
        baseUrl: String,
        label: String,
        callback: ActionCallback,
    ) = probeCandidateWithRefresh(kind, baseUrl, label, false, "", callback = callback)

    fun probeCandidateWithRefresh(
        kind: String, baseUrl: String, label: String,
        refreshEnabled: Boolean, refreshUrl: String,
        proxyMode: String = "INHERIT", proxyProtocol: String = "HTTP",
        proxyHost: String = "", proxyPort: Int = 0,
        proxyUsername: String = "", proxyPassword: String = "",
        callback: ActionCallback,
    ) {
        scope.launch {
            val resolved = SourceKind.entries.firstOrNull { it.name == kind }
            if (resolved == null) {
                callback.onResult(false, "Unknown kind \"$kind\"")
                return@launch
            }
            // The same gates a save applies, so Test answers about the config
            // that would actually be stored rather than one that never could be.
            SourceHostPolicy.refusalFor(baseUrl)?.let {
                callback.onResult(false, it)
                return@launch
            }
            val proxy = readProxy(proxyMode, proxyProtocol, proxyHost, proxyPort, proxyUsername, proxyPassword)
            if (proxy == null) {
                callback.onResult(false, "Enter a usable proxy address, or choose Direct connection")
                return@launch
            }
            val health = SourceRegistry.probeCandidate(
                SourceConfig(
                    id = "candidate",
                    kind = resolved,
                    label = label,
                    baseUrl = baseUrl,
                    enabled = true,
                    refreshEnabled = refreshEnabled,
                    refreshUrl = refreshUrl,
                    proxy = proxy,
                ),
            )
            // Reported through the action channel because it is one question with
            // one answer, and the editor wants a verdict rather than a name/detail
            // pair it has to re-join.
            callback.onResult(
                health is com.music.bitchord.data.sources.SourceHealth.Ok,
                healthDetail(health),
            )
        }
    }

    /**
     * The [SourceProxy] the editor's fields describe, or null when a CUSTOM
     * route's endpoint is not usable.
     *
     * INHERIT and DIRECT carry no endpoint to validate; their retained fields
     * are kept as typed so switching back to CUSTOM loses nothing.
     */
    private fun readProxy(
        mode: String, protocol: String, host: String, port: Int,
        username: String, password: String,
    ): SourceProxy? {
        val resolvedMode = ProxyMode.entries.firstOrNull { it.name == mode } ?: ProxyMode.INHERIT
        val resolvedProtocol = ProxyProtocol.entries.firstOrNull { it.name == protocol } ?: ProxyProtocol.HTTP
        val proxy = SourceProxy(
            mode = resolvedMode,
            protocol = resolvedProtocol,
            host = host,
            port = port,
            username = username,
            password = password,
        ).normalized()
        return if (proxy.validationError() == null) proxy else null
    }

    /**
     * Save a source: add it when the id is new, update it otherwise.
     *
     * The URL goes to the secret tier rather than the settings list, so an addon
     * whose address carries a token does not end up in a preferences dump.
     */
    /** Save a source: add it when the id is new, update it otherwise. */
    fun save(
        id: String,
        kind: String,
        label: String,
        baseUrl: String,
        enabled: Boolean,
        callback: ActionCallback,
    ) {
        val existing = try { SourceRegistry.config(id) } catch (_: Exception) {
            callback.onResult(false, "Sources could not be read. Unlock your device or Keychain and try again.")
            return
        }
        saveWithRefresh(id, kind, label, baseUrl, enabled,
            existing?.refreshEnabled ?: false, existing?.refreshUrl.orEmpty(), existing?.refreshUrlUnavailable ?: false,
            // The plainer save path keeps the stored proxy untouched rather
            // than resetting it to INHERIT.
            existing?.proxy?.mode?.name ?: "INHERIT",
            existing?.proxy?.protocol?.name ?: "HTTP",
            existing?.proxy?.host.orEmpty(),
            existing?.proxy?.port ?: 0,
            existing?.proxy?.username.orEmpty(),
            existing?.proxy?.password.orEmpty(),
            callback)
    }

    fun saveWithRefresh(
        id: String, kind: String, label: String, baseUrl: String, enabled: Boolean,
        refreshEnabled: Boolean, refreshUrl: String, preserveUnavailableRefreshUrl: Boolean = false,
        proxyMode: String = "INHERIT", proxyProtocol: String = "HTTP",
        proxyHost: String = "", proxyPort: Int = 0,
        proxyUsername: String = "", proxyPassword: String = "",
        callback: ActionCallback,
    ) {
        scope.launch {
            try {
                val preserveLink = preserveUnavailableRefreshUrl && refreshUrl.isBlank()
                if (refreshEnabled && (kind != "ADDON" || (!preserveLink && !AddonRefresh.validAddress(refreshUrl.trim())))) {
                    callback.onResult(false, "Enter an HTTPS renewal link from the addon provider")
                    return@launch
                }
                // The address policy is enforced here at the editor's funnel
                // and again at request time in the sources themselves, so a
                // config stored by an older build fails with a say-why rather
                // than silently sending a token in the clear.
                SourceHostPolicy.refusalFor(baseUrl)?.let {
                    callback.onResult(false, it)
                    return@launch
                }
                val resolved = SourceKind.entries.firstOrNull { it.name == kind }
                if (resolved == null) {
                    callback.onResult(false, "Unknown kind \"$kind\"")
                    return@launch
                }
                val existing = SourceRegistry.config(id)
                val typed = readProxy(proxyMode, proxyProtocol, proxyHost, proxyPort, proxyUsername, proxyPassword)
                if (typed == null) {
                    callback.onResult(false, "Enter a usable proxy address, or choose Direct connection")
                    return@launch
                }
                // A blank password field means "keep what is stored", not
                // "clear it": the password never crosses the bridge back to the
                // editor, so the field cannot show it.
                val proxy = if (typed.password.isEmpty() && existing != null) {
                    typed.copy(password = existing.proxy.password)
                } else {
                    typed
                }
                val config = SourceConfig(
                    id = id,
                    kind = resolved,
                    label = label,
                    baseUrl = baseUrl,
                    enabled = enabled,
                    refreshEnabled = refreshEnabled,
                    refreshUrl = refreshUrl,
                    refreshUrlUnavailable = preserveLink,
                    proxy = proxy,
                    proxyPasswordUnavailable = existing?.proxyPasswordUnavailable == true && proxyPassword.isEmpty(),
                )
                if (SourceRegistry.config(id) == null) {
                    SourceRegistry.add(config)
                } else {
                    SourceRegistry.update(config)
                }
                callback.onResult(true, null)
            } catch (e: Exception) {
                DebugLog.e("saving a source failed", e)
                callback.onResult(false, e.message ?: e.toString())
            }
        }
    }

    /**
     * Where [kind] sits in the walk, low first.
     *
     * Asked by name so the sources screen does not have to hold a copy of the
     * order — which is exactly the copy that would go stale the first time a kind
     * was added.
     */
    fun rankOf(kind: String): Int =
        SourceKind.entries.firstOrNull { it.name == kind }?.rank ?: Int.MAX_VALUE

    /**
     * How many addons are enabled. Counted the same way [SourceBridge.searchAddons]
     * asks them — `AddonSource` only — so a tab that says "no addons yet" and a
     * search that finds none can never disagree.
     */
    fun addonCount(): Int = runCatching { SourceRegistry.active().count { it is AddonSource } }.getOrDefault(0)

    fun setEnabled(configId: String, enabled: Boolean, callback: ActionCallback) {
        sourceAction(callback) { SourceRegistry.setEnabled(configId, enabled) }
    }

    fun remove(configId: String, callback: ActionCallback) {
        sourceAction(callback) { SourceRegistry.remove(configId) }
    }

    /** Put the addons in the order the listener dragged them into. */
    fun reorderAddons(orderedIds: List<String>, callback: ActionCallback) {
        sourceAction(callback) { SourceRegistry.reorderAddons(orderedIds) }
    }

    /** Kotlin exceptions must not cross the Swift callback boundary. */
    internal fun sourceAction(callback: ActionCallback, action: () -> Unit) {
        val error = try {
            action()
            null
        } catch (_: Exception) {
            "Could not save source settings; unlock your device or Keychain and try again"
        }
        callback.onResult(error == null, error)
    }

    /**
     * Whether [url] is already configured, so the editor can refuse a second copy.
     *
     * Compared after normalisation, which is what makes it catch the cases worth
     * catching: a trailing slash, a `MANIFEST.JSON`, and a differently-cased host
     * are all the same source.
     */
    fun isDuplicate(url: String, exceptId: String?): Boolean =
        runCatching { SourceRegistry.duplicateOf(url, exceptId) != null }.getOrDefault(false)

    // ── Share blobs, address policy, sandbox and proxy hooks ──────────────

    fun interface TextCallback {
        fun onResult(text: String?)
    }

    /**
     * The shareable blob for one addon's address — what "Copy Share Link"
     * puts on the pasteboard. Null for a kind that is not an addon.
     *
     * The blob is obfuscation, not encryption: it hides the host from a casual
     * glance while it travels, never from the network.
     */
    fun shareBlob(configId: String, callback: TextCallback) {
        val blob = runCatching {
            val config = SourceRegistry.config(configId) ?: return@runCatching null
            if (config.kind != SourceKind.ADDON) return@runCatching null
            AddonUrlCodec.encode(SourceRegistry.baseUrlOf(config))
        }.getOrNull()
        callback.onResult(blob)
    }

    /**
     * Why [url] may not be used as a source address, as a line fit to show a
     * user, or null when it may. The editor shows this inline as the address
     * is typed; save and test enforce the same answer.
     */
    fun sourceUrlVerdict(url: String): String? = SourceHostPolicy.refusalFor(url)

    /** Whether the listener has allowed plain-http sources on the local network. */
    fun localNetworkOptIn(): Boolean = SourceHostPolicy.localNetworkOptIn()

    fun setLocalNetworkOptIn(enabled: Boolean, callback: ActionCallback) {
        sourceAction(callback) { SourceHostPolicy.setLocalNetworkOptIn(enabled) }
    }

    /**
     * Whether a module script may fetch [targetUrl] having been served from
     * [fetchBase]. Consulted by the Swift host that runs module JavaScript
     * before every fetch the script attempts — the execution safeguard's one
     * hook into the engine.
     */
    fun moduleFetchAllowed(targetUrl: String, fetchBase: String): Boolean =
        runCatching { ModuleSandboxPolicy.allowsDestination(targetUrl, fetchBase) }.getOrDefault(false)

    /** Whether a module index or script may be downloaded from [url] at all. */
    fun moduleDownloadAllowed(url: String): Boolean =
        runCatching { ModuleSandboxPolicy.allowsModuleDownload(url) }.getOrDefault(false)

    /**
     * How [url] would be routed under the proxy table, as a short line:
     * `direct`, the proxy endpoint, or the reason the route fails.
     *
     * A display string for the sources screen. The Swift transport uses
     * [proxyConfigFor] for actual routing — see [ProxyRouter] for what
     * enforcement exists on each path and what does not.
     */
    fun proxyDecisionFor(url: String): String = runCatching {
        when (val decision = ProxyRouter.decisionFor(url)) {
            is ProxyDecision.Direct -> "direct"
            is ProxyDecision.ViaProxy ->
                "${decision.config.protocol.name.lowercase()}://${decision.config.host}:${decision.config.port}"
        }
    }.getOrElse { it.message ?: "unusable route" }

    /**
     * The full proxy route for [url], as a JSON document the Swift transport
     * can act on — the endpoint, protocol and credentials included.
     *
     * Unlike [proxyDecisionFor], which is a display string, this carries
     * everything a URLSession needs to actually route the call:
     *
     *  - `{"mode":"direct"}` — no proxy; connect directly.
     *  - `{"mode":"proxy",...}` — route through the named endpoint. The
     *    password is included because the transport needs it for proxy
     *    authentication; it never rests in the source list document and is
     *    redacted in [ProxyConfig.toString].
     *  - `{"mode":"error","message":"..."}` — the route is enabled but
     *    unusable. The transport must fail the call here rather than
     *    connecting direct: a user who configured a proxy asked not to be
     *    routed around it.
     *
     * [ProxyRouter.decisionFor] throws [ProxyConfigurationException] for a
     * fail-closed route; that is caught and encoded as the error mode rather
     * than propagated across the bridge.
     */
    fun proxyConfigFor(url: String): String = runCatching {
        when (val decision = ProxyRouter.decisionFor(url)) {
            is ProxyDecision.Direct -> """{"mode":"direct"}"""
            is ProxyDecision.ViaProxy -> json.encodeToString(
                ProxyConfigDocument.serializer(),
                ProxyConfigDocument(
                    mode = "proxy",
                    protocol = decision.config.protocol.name,
                    host = decision.config.host,
                    port = decision.config.port,
                    username = decision.config.username,
                    password = decision.config.password,
                ),
            )
        }
    }.getOrElse { failure ->
        json.encodeToString(
            ProxyConfigDocument.serializer(),
            ProxyConfigDocument(
                mode = "error",
                message = failure.message ?: "unusable route",
            ),
        )
    }

    /**
     * The global proxy as a URL string for the native decoder's ureq agent,
     * or null when connecting directly.
     *
     * The Rust streaming reader fetches media over ureq, which does not share
     * the platform URLSession — it cannot consult [proxyConfigFor] per
     * request. The app layer resolves the route for the URL being fetched and
     * pushes the endpoint here whenever the global setting changes, so the
     * decoder's media path honours the same proxy as every other path.
     *
     * The URL format ureq expects: `http://[user:pass@]host:port`. The password
     * is percent-encoded so a credential containing `@` or `:` cannot rewrite
     * the URL's structure.
     *
     * **Fail closed.** Null means "connect direct" to the decoder, so it is
     * answered only for a proxy that is switched off. An enabled route that is
     * invalid, or that speaks a protocol this transport cannot use, is answered
     * with [UNUSABLE_PROXY_ROUTE_URL] instead of null: a URL the ureq agent
     * rejects when it builds the agent, which its fetch loop turns into an
     * error rather than a direct connection. Returning null for a broken
     * enabled route would silently route the media path around the proxy the
     * listener configured — the exact bypass the setting exists to prevent —
     * and throwing would not survive the Swift bridge, so the failure travels
     * as data.
     */
    fun globalProxyUrl(): String? {
        val config = ProxyRouter.globalConfig()
        if (!config.enabled) return null
        if (config.validationError(requireConfigured = true) != null) return UNUSABLE_PROXY_ROUTE_URL
        val auth = if (config.username.isNotEmpty()) {
            val user = config.username.encodeURLParameter()
            val pass = config.password.encodeURLParameter()
            "$user:$pass@"
        } else ""
        // socks5h, not socks5: the proxy resolves host names, so lookups do not
        // leak around it — the same thing the URLSession route does.
        if (config.protocol == ProxyProtocol.SOCKS5) return "socks5h://$auth${config.host}:${config.port}"
        // HTTP and HTTPS alike: no transport in this app opens TLS to the
        // proxy itself, so both are handed over as plain http, the same
        // treatment every other decision point gives the HTTPS choice.
        return "http://$auth${config.host}:${config.port}"
    }

    /**
     * The answer [globalProxyUrl] gives for an enabled global route that is
     * invalid or unsupported. Shaped like the unparseable proxy URL
     * native-core's own tests rely on ureq rejecting, so the decoder's fetch
     * fails with a proxy error instead of connecting direct.
     */
    private const val UNUSABLE_PROXY_ROUTE_URL = "://global-proxy-route-unusable"

    /** Percent-encodes a credential for embedding in a proxy URL. */
    private fun String.encodeURLParameter(): String =
        encodeToByteArray().joinToString("") { byte ->
            val c = byte.toInt().toChar()
            if ((c.isLetterOrDigit() && c.code < 128) || c in "-_.~") c.toString()
            else "%${(byte.toInt() and 0xFF).toString(16).uppercase().padStart(2, '0')}"
        }

    /** Recovery retries must ask enabled addons again rather than reuse an expired URL. */
    fun refreshPlaybackSources() {
        runCatching {
            SourceRegistry.activeForPlayback().filterIsInstance<AddonSource>().forEach { it.clearCompletedTrackCalls() }
        }
    }

    private fun lookup(callback: StreamCallback, block: suspend () -> SourceStream?) {
        scope.launch {
            val report = SourceResolutionReport()
            try {
                val stream = withContext(report) { block() }
                callback.onResult(stream?.encode(), report.summary())
            } catch (e: kotlinx.coroutines.CancellationException) { throw e }
            catch (_: Exception) { callback.onResult(null, "Preferred sources could not provide playable audio.") }
        }
    }

    /** The one place a quality decision is made, exposed so the host agrees with it. */
    private fun launch(callback: StreamCallback, block: suspend () -> Unit) {
        scope.launch {
            try {
                block()
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                DebugLog.e("source resolution failed", e)
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    // ── Wire format ─────────────────────────────────────────────────────────

    private fun healthName(health: com.music.bitchord.data.sources.SourceHealth): String =
        when (health) {
            is com.music.bitchord.data.sources.SourceHealth.Ok -> "ok"
            is com.music.bitchord.data.sources.SourceHealth.Unreachable -> "unreachable"
            is com.music.bitchord.data.sources.SourceHealth.Rejected -> "rejected"
        }

    private fun healthDetail(health: com.music.bitchord.data.sources.SourceHealth): String =
        when (health) {
            is com.music.bitchord.data.sources.SourceHealth.Ok -> health.detail.orEmpty()
            is com.music.bitchord.data.sources.SourceHealth.Unreachable -> health.reason
            is com.music.bitchord.data.sources.SourceHealth.Rejected -> health.reason
        }

    private fun readFormat(document: String): StreamFormat? =
        runCatching { json.decodeFromString(FormatDocument.serializer(), document) }
            .getOrNull()
            ?.toFormat()

    private fun SourceStream.encode(): String = encodeStream(this)

    // Native callbacks must use the already initialized bridge's serializer,
    // rather than a file-level Json that can still be null on this entry path.
    internal fun encodeStream(stream: SourceStream): String = json.encodeToString(
        StreamDocument.serializer(),
        StreamDocument(
            url = stream.url,
            format = FormatDocument(
                codec = stream.format.codec,
                kbps = stream.format.kbps,
                sampleRateHz = stream.format.sampleRateHz,
                bitDepth = stream.format.bitDepth,
                verified = stream.format.verified,
                isLossless = stream.format.isLossless,
                isDolbyAtmos = stream.format.isDolbyAtmos,
                summary = stream.format.summary,
            ),
            headers = stream.headers,
            belowRequest = stream.belowRequest,
            durationSec = stream.durationSec,
            sourceConfigId = stream.sourceConfigId,
            sourceName = stream.sourceConfigId?.let { id ->
                runCatching { SourceRegistry.instance(id)?.displayName }.getOrNull()
            },
        ),
    )

    private fun readConfigs(): ConfigListing = ConfigListing(
            SourceRegistry.configs.value.map { config ->
                ConfigDocument(
                    id = config.id,
                    kind = config.kind.name,
                    label = config.label,
                    displayName = config.displayName,
                    // The real address comes from the secret tier; `SourceConfig`'s own
                    // field is a fallback for a config stored before the split.
                    baseUrl = SourceRegistry.baseUrlOf(config),
                    enabled = config.enabled,
                    isComplete = config.isComplete,
                    needsServer = config.kind.needsServer,
                    canServeLossless = config.kind.canServeLossless,
                    labels = config.kind.labels,
                    refreshEnabled = config.refreshEnabled,
                    refreshUrl = config.refreshUrl,
                    refreshUrlUnavailable = config.refreshUrlUnavailable,
                    proxyMode = config.proxy.mode.name,
                    proxyProtocol = config.proxy.protocol.name,
                    proxyHost = config.proxy.host,
                    proxyPort = config.proxy.port,
                    proxyUsername = config.proxy.username,
                    proxyPasswordSet = config.proxy.password.isNotEmpty(),
                    proxyPasswordUnavailable = config.proxyPasswordUnavailable,
                )
            },
        )
}

/**
 * The wire format between the source layer and the host.
 *
 * `isLossless` is carried as a real nullable rather than a defaulted `false`,
 * because "unknown" is a different answer from "no" and the host needs both: it
 * decides whether a swap is worth making, and a source that declined to describe
 * its stream must not read as having said it is lossy.
 */
@Serializable
data class FormatDocument(
    val codec: String? = null,
    val kbps: Int? = null,
    val sampleRateHz: Int? = null,
    val bitDepth: Int? = null,
    val verified: Boolean = false,
    val isLossless: Boolean? = null,
    val isDolbyAtmos: Boolean = false,
    val summary: String = "",
)

/** A [SourceStream] as the host receives it. */
@Serializable
data class StreamDocument(
    val url: String,
    val format: FormatDocument,
    val headers: Map<String, String> = emptyMap(),
    val belowRequest: Boolean = false,
    val durationSec: Int? = null,
    val sourceConfigId: String? = null,
    val sourceName: String? = null,
)

/** One configured source, for the sources screen. */
@Serializable
data class ConfigDocument(
    val id: String,
    val kind: String,
    val label: String,
    val displayName: String,
    val baseUrl: String,
    val enabled: Boolean,
    val isComplete: Boolean,
    val needsServer: Boolean,
    val canServeLossless: Boolean,
    val labels: List<String>,
    val refreshEnabled: Boolean = false,
    val refreshUrl: String = "",
    val refreshUrlUnavailable: Boolean = false,
    /** The source's proxy route, by name — INHERIT, DIRECT or CUSTOM. */
    val proxyMode: String = "INHERIT",
    val proxyProtocol: String = "HTTP",
    val proxyHost: String = "",
    val proxyPort: Int = 0,
    val proxyUsername: String = "",
    /**
     * Whether a proxy password is stored. The password itself never crosses
     * the bridge; the editor's blank field means "keep what is stored".
     */
    val proxyPasswordSet: Boolean = false,
    val proxyPasswordUnavailable: Boolean = false,
)

@Serializable
data class ConfigListing(val sources: List<ConfigDocument>)

/**
 * The proxy route for one URL, as [SourceResolverBridge.proxyConfigFor]
 * answers it. `mode` is `"direct"`, `"proxy"` or `"error"`; the endpoint
 * fields are only meaningful for `"proxy"`, and `message` only for `"error"`.
 *
 * The password travels here because the Swift URLSession transport needs it
 * for proxy authentication. It is never written to a log — [ProxyConfig]'s
 * redacted [toString][com.music.bitchord.data.proxy.ProxyConfig.toString]
 * covers the Kotlin side, and the Swift transport does not log the document.
 */
@Serializable
data class ProxyConfigDocument(
    val mode: String,
    val protocol: String = "HTTP",
    val host: String = "",
    val port: Int = 0,
    val username: String = "",
    val password: String = "",
    val message: String = "",
)

private fun FormatDocument.toFormat(): StreamFormat = StreamFormat(
    codec = codec,
    kbps = kbps,
    sampleRateHz = sampleRateHz,
    bitDepth = bitDepth,
    verified = verified,
)
