package com.music.bitchord.data.innertube
import com.music.bitchord.data.DebugLog
import com.metrolist.innertubex.extraction.StreamResolveException
import com.music.bitchord.data.http.ProbeResult
import com.music.bitchord.data.http.Http
import com.music.bitchord.data.http.RawHttpBytes
import com.music.bitchord.data.proxy.ProxyHttpClients
import com.music.bitchord.data.settings.AppSettings
import com.music.bitchord.data.settings.YtmCodecPreference
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.contentType
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import kotlin.concurrent.atomics.AtomicReference
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import kotlin.time.TimeMark
import kotlin.time.TimeSource
import kotlin.time.Duration.Companion.seconds
import kotlin.time.Duration.Companion.minutes

/** Maintained upstream extraction, with account-scoped coalescing and short-lived media URLs. */
@OptIn(ExperimentalAtomicApi::class)
object StreamResolver {
    data class ResolvedStream(val url: String, val kbps: Int, val mimeType: String,
                              val headers: Map<String, String>, val loudnessDb: Double? = null,
                              val durationSeconds: Long? = null, val clientName: String = "unknown")
    class PermanentlyUnplayableException(reason: String) : Exception(reason)
    private class Resolved(val stream: ResolvedStream, val generation: Long, val at: TimeMark)
    private val recent = CowMap<String, Resolved>()
    private data class Flight(val job: Deferred<ResolvedStream>, val waiters: Int)
    private val inFlight = CowMap<String, Flight>()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    internal var extraction: suspend (String, Int, YtmCodecPreference) -> ResolvedStream? = { id, ceiling, codec ->
        UpstreamPlaybackExtractor.extract(id, ceiling, codec)
    }
    internal var rebuild: suspend (String) -> Unit = { UpstreamPlaybackExtractor.rebuildSession(it) }
    suspend fun resolve(
        videoId: String,
        maxKbps: Int = Int.MAX_VALUE,
        codecPreference: YtmCodecPreference = YtmCodecPreference.AUTO,
    ): ResolvedStream? {
        val generation = Innertube.sessionGeneration
        // The Premium route gets other links than the ordinary one.
        val key = "$generation|$videoId|$maxKbps|$codecPreference|${AppSettings.youtubePremiumAudio.value}"
        recent.snapshot()[key]?.takeIf { it.at.elapsedNow() < RECENT_TTL }?.let { return it.stream }
        botCheckedUntil.load()?.takeIf { it.hasNotPassedNow() }?.let { throw BotCheckException(signedIn = Innertube.cookie != null) }
        val failureKey = if (maxKbps == Int.MAX_VALUE) videoId else "$videoId|$maxKbps"
        failed.snapshot()[failureKey]?.let { if (it.at.elapsedNow() < FAILURE_MEMORY) throw it.cause }
        if (maxKbps < Int.MAX_VALUE) {
            failed.snapshot()[videoId]?.let { if (it.at.elapsedNow() < FAILURE_MEMORY) throw it.cause }
        }
        val candidate = scope.async(start = CoroutineStart.LAZY) {
            Innertube.checkSession(generation)
            var sustainedAttempts = 0
            while (true) {
                val picked = try {
                    extraction(videoId, maxKbps, codecPreference)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Throwable) {
                    if (isBotChecked(videoId, e)) throw BotCheckException(signedIn = Innertube.cookie != null)
                    remember(failureKey, e)
                    throw e
                } ?: run {
                    if (isBotChecked(videoId, null)) throw BotCheckException(signedIn = Innertube.cookie != null)
                    throw IllegalStateException("No playable stream for $videoId").also { remember(failureKey, it) }
                }
                Innertube.checkSession(generation)
                // A client that serves the opening megabyte but refuses the
                // bytes after it produces a track that starts and then dies.
                // Check that boundary before trusting the profile, and stand
                // the profile down so the next extraction uses another one.
                // Non-googlevideo URLs and short files need no extra request,
                // and a conclusive earlier success is remembered per profile.
                val refusal = sustainedRangeRefusal(
                    picked.url, picked.headers, PlayerClient.lengthFromUrl(picked.url)
                )
                if (refusal == null) {
                    suspects.store(emptySet())
                    return@async picked
                }
                onFirstRangeRejected(picked.url, refusal, excludeClient = true)
                sustainedAttempts++
                if (sustainedAttempts >= MAX_SUSTAINED_PROFILE_ATTEMPTS) {
                    val exhausted = IllegalStateException(
                        "Every client refused sustained media ranges for $videoId (HTTP $refusal)"
                    )
                    remember(failureKey, exhausted)
                    throw exhausted
                }
            }
            @Suppress("UNREACHABLE_CODE")
            error("unreachable")
        }
        var selected = candidate
        inFlight.update { map ->
            val existing = map[key]
            if (existing == null) { selected = candidate; map[key] = Flight(candidate, 1) }
            else { selected = existing.job; map[key] = existing.copy(waiters = existing.waiters + 1) }
        }
        if (selected !== candidate) candidate.cancel()
        selected.start()
        try {
            val stream = selected.await()
            Innertube.checkSession(generation)
            recent.update { map ->
                if (map.size >= 32) map.clear()
                map[key] = Resolved(stream, generation, TimeSource.Monotonic.markNow())
            }
            return stream
        } finally {
            var abandoned: Deferred<ResolvedStream>? = null
            inFlight.update { map ->
                val flight = map[key]
                if (flight?.job === selected) {
                    if (flight.waiters <= 1) { map.remove(key); abandoned = flight.job }
                    else { map[key] = flight.copy(waiters = flight.waiters - 1); abandoned = null }
                }
            }
            abandoned?.cancel()
        }
    }
    /**
     * YouTube's "Sign in to confirm you're not a bot": a verdict on the network
     * address, not on any track. Every client gets it, so walking clients,
     * rebuilding the session or trying another copy only adds traffic from an
     * address already under suspicion. It is told apart from an ordinary miss
     * by one anonymous player request, and then nothing more is asked of
     * YouTube for [BOT_CHECK_BACKOFF] — a network change or a little patience
     * is what clears it.
     *
     * `signedIn` says the verdict came back for the account's own requests, so
     * the listener is not told to sign in when they already are.
     */
    class BotCheckException(signedIn: Boolean = false) : IllegalStateException(
        if (signedIn) "YouTube asks this network to confirm it is not a bot, even signed in"
        else "YouTube asks this network to sign in to confirm it is not a bot"
    )
    private val botCheckedUntil = AtomicReference<TimeMark?>(null)
    private val BOT_CHECK_BACKOFF = 120.seconds

    /**
     * Whether [failure] was YouTube's bot check, judged by the identity that
     * actually asked.
     *
     * The extraction's own per-client outcomes come first: a bot check shows as
     * every client that was really asked answering `LOGIN_REQUIRED`. The
     * anonymous probe below is only evidence for an anonymous listener. Asked
     * on a signed-in listener's behalf it speaks for a different identity —
     * anonymous requests from a busy address are challenged long before the
     * account's are — and it used to turn every signed-in failure (a stale
     * player config, a refused client) into "confirm you're not a bot", then
     * hold every track behind that verdict for two minutes, skipping the
     * session rebuild that would have fixed the real problem.
     *
     * A challenged network does not always answer alike: some clients say
     * `LOGIN_REQUIRED` and others a bare `ERROR`, which reads as a missing
     * track. The clean client's own sentence settles it for an anonymous
     * listener. For an account it takes [SUSPECT_TRACKS] different tracks
     * refused by every client, the last of them on a rebuilt session, because
     * one such track may simply be gone.
     */
    private suspend fun isBotChecked(videoId: String, failure: Throwable?): Boolean {
        val asked = (failure as? StreamResolveException)?.diagnostics?.attempts.orEmpty()
            .filterNot { it.outcome.startsWith("selection:") }
        val signedIn = Innertube.cookie != null
        val allLoginRequired = asked.isNotEmpty() && asked.all { it.outcome == "playability:LOGIN_REQUIRED" }
        val challenged = CleanVisionClient.sawBotCheck(videoId)
        val verdict = when {
            signedIn -> allLoginRequired || (challenged && accountIsChallenged(videoId, asked.map { it.outcome }))
            challenged -> true
            asked.isNotEmpty() && !allLoginRequired -> false
            else -> anonymousProbeSaysBot(videoId)
        }
        if (!verdict) {
            if (signedIn && asked.isNotEmpty()) {
                DebugLog.d("$videoId: signed-in extraction failed without a bot check: " +
                    asked.joinToString { "${it.clientName}=${it.outcome}" })
            }
            return false
        }
        botCheckedUntil.store(TimeSource.Monotonic.markNow() + BOT_CHECK_BACKOFF)
        DebugLog.w("YouTube is bot-checking this network${if (signedIn) " (signed in)" else ""}; " +
            "not asking again for ${BOT_CHECK_BACKOFF.inWholeSeconds}s")
        return true
    }

    private val suspects = AtomicReference<Set<String>>(emptySet())
    private const val SUSPECT_TRACKS = 2

    private fun accountIsChallenged(videoId: String, outcomes: List<String>): Boolean {
        if (outcomes.isEmpty() || !outcomes.all { it.startsWith("playability:") }) return false
        while (true) {
            val old = suspects.load()
            if (suspects.compareAndSet(old, old + videoId)) break
        }
        val rebuilt = rebuiltAt.load()?.let { it.elapsedNow() < REBUILD_SPACING } == true
        return rebuilt && suspects.load().size >= SUSPECT_TRACKS
    }

    /**
     * The verdict was on the old address. Without this a listener who did as
     * told and switched networks was still refused until the hold ran out.
     */
    fun onNetworkChanged() {
        botCheckedUntil.store(null)
        suspects.store(emptySet())
        failed.clear()
        CleanVisionClient.forgetVisitor()
    }

    private suspend fun anonymousProbeSaysBot(videoId: String): Boolean {
        val reason = try {
            val body = ProxyHttpClients.clientFor("https://www.youtube.com/youtubei/v1/player?prettyPrint=false").post("https://www.youtube.com/youtubei/v1/player?prettyPrint=false") {
                contentType(ContentType.Application.Json)
                setBody(buildJsonObject {
                    put("videoId", videoId)
                    putJsonObject("context") {
                        putJsonObject("client") {
                            put("clientName", "ANDROID_VR")
                            put("clientVersion", "1.65.10")
                            put("androidSdkVersion", 32)
                            put("hl", "en")
                        }
                    }
                }.toString())
            }.bodyAsText()
            (Json.parseToJsonElement(body).jsonObject["playabilityStatus"] as? JsonObject)
                ?.get("reason")?.jsonPrimitive?.contentOrNull.orEmpty()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            return false
        }
        return reason.contains("not a bot", ignoreCase = true)
    }

    /**
     * A track every client just failed is not asked for again for
     * [FAILURE_MEMORY], and the session is rebuilt at most once per
     * [REBUILD_SPACING].
     *
     * A failed track used to be asked for again by everything that could ask:
     * the rebuilt session, the counterpart lookup, the queue coming back round,
     * a listener tapping it twice. One report showed ten failed extractions and
     * five session rebuilds for a single track in forty seconds — each one a
     * walk through every client from the same address, which is the traffic
     * that gets an address challenged. The one retry that can help, on a
     * rebuilt session, still happens; the rest get the answer already given.
     */
    private class Failed(val cause: Throwable, val at: TimeMark)
    private val failed = CowMap<String, Failed>()
    private val FAILURE_MEMORY = 30.seconds
    private val RECENT_TTL = 10.minutes
    private val REBUILD_SPACING = 60.seconds
    private val rebuiltAt = AtomicReference<TimeMark?>(null)
    private fun remember(videoId: String, cause: Throwable) {
        val entry = Failed(cause, TimeSource.Monotonic.markNow())
        failed.update { map ->
            map.entries.removeAll { it.value.at.elapsedNow() >= FAILURE_MEMORY }
            map[videoId] = entry
        }
    }

    fun onSessionChanged() {
        inFlight.snapshot().values.forEach { it.job.cancel() }; inFlight.clear(); recent.clear()
        failed.clear(); rebuiltAt.store(null)
        botCheckedUntil.store(null); suspects.store(emptySet()); sustainedTrusted.clear()
        DebugLog.d("session changed; cleared upstream resolver flights and media URLs")
    }
    private fun keyVideoId(key: String): String? = key.split("|").getOrNull(1)

    /** Drop every piece of state that could otherwise veto a fresh request for this URL. */
    private fun forgetUrl(url: String) {
        val videoIds = recent.snapshot().mapNotNull { (key, resolved) ->
            if (resolved.stream.url == url) keyVideoId(key) else null
        }.toSet()
        recent.update { map -> map.entries.removeAll { it.value.stream.url == url } }
        if (videoIds.isNotEmpty()) {
            failed.update { map ->
                map.entries.removeAll { entry ->
                    videoIds.any { id -> entry.key == id || entry.key.startsWith("$id|") }
                }
            }
        }
    }

    private fun cancelFlights(videoId: String) {
        // Cancel while removing in the same CAS update, so a newly registered
        // flight cannot be deleted without also being cancelled.
        inFlight.update { map ->
            map.entries.removeAll { entry ->
                if (keyVideoId(entry.key) == videoId) {
                    entry.value.job.cancel()
                    true
                } else {
                    false
                }
            }
        }
    }

    fun forgetPlaybackUrl(videoId: String) {
        recent.update { map -> map.entries.removeAll { keyVideoId(it.key) == videoId } }
        // Recovery explicitly asks for a fresh answer; a previous failure must not
        // keep vetoing it until the failure-memory TTL expires. Refused profiles
        // stay set aside: forgetting them was what sent recovery back to the same
        // client that had just failed.
        failed.update { map ->
            map.entries.removeAll { it.key == videoId || it.key.startsWith("$videoId|") }
        }
    }

    fun onPlaybackRefused(url: String, responseCode: Int) {
        if (responseCode !in setOf(403, 404, 410)) return
        forgetUrl(url)
        forgetSustainedTrust(url)
        // A mid-stream refusal is evidence about the profile that minted the
        // URL just as much as an opening-range refusal is. Leaving it out let
        // bridge remints and host recoveries walk straight back onto it.
        UpstreamPlaybackExtractor.onRefused(url, excludeClient = true, responseCode = responseCode)
        DebugLog.w("served media URL refused (HTTP $responseCode); next resolution will use a fresh profile")
    }
    /** See [UpstreamPlaybackExtractor.rebuildSession]; also drops this track's remembered URLs. */
    suspend fun rebuildSession(videoId: String) {
        val last = rebuiltAt.load()
        if (last != null && last.elapsedNow() < REBUILD_SPACING) {
            DebugLog.w("$videoId: session was rebuilt ${last.elapsedNow().inWholeSeconds}s ago; not rebuilding again yet")
            return
        }
        rebuiltAt.store(TimeSource.Monotonic.markNow())
        // A flight started before the rebuild must not publish its old URL after
        // the new session is ready. Cancellation also releases all of its waiters.
        cancelFlights(videoId)
        recent.update { map -> map.entries.removeAll { keyVideoId(it.key) == videoId } }
        failed.update { map ->
            map.entries.removeAll { it.key == videoId || it.key.startsWith("$videoId|") }
        }
        rebuild(videoId)
        DebugLog.w("$videoId: every client refused; rebuilt the extraction session")
    }
    fun onFirstRangeRejected(url: String, responseCode: Int, excludeClient: Boolean) {
        forgetUrl(url)
        forgetSustainedTrust(url)
        UpstreamPlaybackExtractor.onRefused(url, excludeClient = excludeClient, responseCode = responseCode)
        DebugLog.w("first media range rejected (HTTP $responseCode); retrying upstream extraction")
    }

    private val sustainedTrusted = CowMap<String, TimeMark>()
    private val SUSTAINED_TRUST = 10.minutes

    private fun profileKey(url: String): String =
        UpstreamPlaybackExtractor.issuedProfile(url) ?: PlayerClient.forStreamUrl(url).clientName

    private fun forgetSustainedTrust(url: String) {
        val profile = profileKey(url)
        sustainedTrusted.update { it - profile }
    }

    /** Test seam for the sustained-range preflight; production uses [Http.probe]. */
    internal var sustainedProbe: suspend (String, Map<String, String>) -> ProbeResult = { url, headers -> Http.probe(url, headers) }

    /**
     * Checks that [url] will still serve bytes beyond googlevideo's opening
     * authorization boundary before playback trusts its client profile.
     * Returns the refusing HTTP status, or null when the profile is usable (or
     * the check was inconclusive and must not stand a working profile down).
     */
    internal suspend fun sustainedRangeRefusal(url: String, headers: Map<String, String>, declaredLength: Long?): Int? {
        if (!url.contains("googlevideo.com")) return null
        val length = declaredLength ?: return null
        if (length <= SUSTAINED_AUTH_BOUNDARY + SUSTAINED_PROBE_READ) return null
        val profile = profileKey(url)
        sustainedTrusted.snapshot()[profile]?.takeIf { it.elapsedNow() < SUSTAINED_TRUST }?.let { return null }
        val result = try {
            withTimeoutOrNull(SUSTAINED_PROBE_TIMEOUT_MS) { sustainedProbe(url, headers) }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            null
        } ?: return null
        if (result.status in REFUSAL_CODES && result.classify() == ProbeVerdict.REFUSED) {
            DebugLog.w("sustained range validation refused (HTTP ${result.status}) for profile $profile")
            return result.status
        }
        // Only an honoured partial response proves sustained access. A 200
        // means the range was ignored, and a probe read from byte zero proves
        // nothing about the boundary even if some body bytes arrived.
        if (result.status == 206 && result.classify() == ProbeVerdict.OK) {
            sustainedTrusted.update { it[profile] = TimeSource.Monotonic.markNow() }
            UpstreamPlaybackExtractor.onSustainedVerified(profile)
        }
        return null
    }

    internal fun resetSustainedTrustForTest() { sustainedTrusted.clear() }
    private val REFUSAL_CODES = setOf(403, 404, 410)
    private const val SUSTAINED_AUTH_BOUNDARY = 1024L * 1024
    private const val SUSTAINED_PROBE_READ = 16L * 1024
    private const val SUSTAINED_PROBE_TIMEOUT_MS = 4_000L
    private const val MAX_SUSTAINED_PROFILE_ATTEMPTS = 4
    internal class AudioFormat(
        val url: String?,
        val signatureCipher: String?,
        val mimeType: String,
        val kbps: Int,
        val bitrateBps: Int,
    )

    /** Playable renditions within the selected data budget, ranked by codec preference.
     * Broken cipher solving makes unciphered formats preferable within that
     * budget; it never authorizes silently downloading an over-budget stream.
     *
     * [codecPreference] reshapes the ranking without ever widening the budget:
     * [YtmCodecPreference.OPUS] and [YtmCodecPreference.AAC] put their codec
     * family first and let bitrate order the rest; [YtmCodecPreference.AUTO]
     * takes the highest bitrate and prefers Opus only when bitrates tie.
     */
    internal fun rankForPlayback(
        response: JsonObject,
        maxKbps: Int,
        signatureBroken: Boolean = SignatureSolver.isBroken,
        codecPreference: YtmCodecPreference = YtmCodecPreference.AUTO,
    ): List<AudioFormat> {
        val within = audioFormats(response).filter {
            (it.bitrateBps > 0 && it.bitrateBps.toLong() <= maxKbps.toLong() * 1_000L) ||
                (it.bitrateBps == 0 && maxKbps == Int.MAX_VALUE)
        }
        val uncipheredFirst = compareByDescending<AudioFormat> { it.url != null }
        val fidelity = when (codecPreference) {
            YtmCodecPreference.AUTO -> compareByDescending<AudioFormat> { it.bitrateBps }
                .thenByDescending { it.mimeType.contains("opus", ignoreCase = true) }
                .then(uncipheredFirst)
            YtmCodecPreference.OPUS -> compareByDescending<AudioFormat> {
                it.mimeType.contains("opus", ignoreCase = true)
            }.thenByDescending { it.bitrateBps }.then(uncipheredFirst)
            YtmCodecPreference.AAC -> compareByDescending<AudioFormat> {
                it.mimeType.contains("mp4a", ignoreCase = true)
            }.thenByDescending { it.bitrateBps }.then(uncipheredFirst)
        }
        return within.sortedWith(if (signatureBroken) uncipheredFirst.then(fidelity) else fidelity)
    }

    private fun audioFormats(response: JsonObject): List<AudioFormat> {
        val streamingData = response["streamingData"] as? JsonObject ?: return emptyList()
        val adaptive = (streamingData["adaptiveFormats"] as? JsonArray).orEmpty()
        val legacy = (streamingData["formats"] as? JsonArray).orEmpty()
        return (adaptive + legacy).filterIsInstance<JsonObject>().mapNotNull { it.toAudioFormat() }
    }

    /**
     * How many formats the response held, playable or not.
     *
     * For the line that says what a client did *not* give us. Counting the audio
     * entries here would make the number agree with the filter and say nothing; the
     * useful number is what arrived.
     */
    private fun countFormats(response: JsonObject): Int {
        val streamingData = response["streamingData"] as? JsonObject ?: return 0
        val adaptive = (streamingData["adaptiveFormats"] as? JsonArray).orEmpty()
        val legacy = (streamingData["formats"] as? JsonArray).orEmpty()
        return adaptive.size + legacy.size
    }

    /**
     * Audio-only, or muxed MP4 that still carries AAC — the remaining guest format
     * when adaptive audio is SABR-only.
     */
    private fun JsonObject.toAudioFormat(): AudioFormat? {
        val mime = (get("mimeType") as? JsonPrimitive)?.contentOrNull ?: return null
        val audioOnly = mime.startsWith("audio/")
        val muxedAac = mime.startsWith("video/mp4") && mime.contains("mp4a", ignoreCase = true)
        if (!audioOnly && !muxedAac) return null
        // AAC and Opus are both supported by the Apple native decoder.
        val url = (get("url") as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() }
        val cipher = (get("signatureCipher") as? JsonPrimitive)?.contentOrNull
            ?: (get("cipher") as? JsonPrimitive)?.contentOrNull
        if (url == null && cipher == null) return null
        val bps = ((get("bitrate") as? JsonPrimitive)?.intOrNull ?: 0).coerceAtLeast(0)
        return AudioFormat(url, cipher, mime, bps / 1000, bps)
    }

}

/** Reject ignored Range requests: accepting a bounded 200 body would truncate audio. */
internal fun validateFirstMediaRange(response: RawHttpBytes, expectedMimeType: String? = null): ByteArray {
    val bytes = response.body ?: ByteArray(0)
    val verdict = ProbeResult(
        status = response.status,
        contentType = response.contentType,
        bodyArrived = bytes.isNotEmpty(),
    ).classify(expectedMimeType)
    if (response.status != 206 || verdict != ProbeVerdict.OK || bytes.size < MIN_FIRST_RANGE_BYTES) {
        throw InvalidFirstMediaRangeException(response.status,
            "Invalid first media range: HTTP ${response.status}, content-type ${response.contentType ?: "missing"}"
        )
    }
    // Reject a broken WebM before ready() exposes it to the gapless deck.
    // The existing invalid-range path can still remint or change clients here.
    if (!bytes.hasValidWebmOpening(response.contentType ?: expectedMimeType)) {
        throw InvalidFirstMediaRangeException(response.status, "Invalid first media range: missing WebM Segment")
    }
    return bytes
}

private fun ByteArray.hasValidWebmOpening(mime: String?): Boolean {
    fun octet(i: Int) = this[i].toInt() and 255
    val ebml = octet(0) == 0x1a && octet(1) == 0x45 && octet(2) == 0xdf && octet(3) == 0xa3
    if (!ebml) return mime?.substringBefore(';')?.trim()?.endsWith("/webm", ignoreCase = true) != true
    // EBML sizes use a leading width bit followed by up to 56 payload bits.
    val first = octet(4)
    if (first == 0) return false
    val width = first.countLeadingZeroBits() - 23
    var length = (first and (255 shr width)).toLong()
    for (i in 1 until width) length = (length shl 8) or octet(4 + i).toLong()
    if (length > size - 8 - width) return false
    val start = 4 + width + length.toInt()
    return octet(start) == 0x18 && octet(start + 1) == 0x53 &&
        octet(start + 2) == 0x80 && octet(start + 3) == 0x67
}

internal const val MIN_FIRST_RANGE_BYTES = 4 * 1024
internal class InvalidFirstMediaRangeException(val responseCode: Int, message: String) : Exception(message)

@OptIn(ExperimentalAtomicApi::class)
private class CowMap<K : Any, V : Any> {

    private val ref = AtomicReference<Map<K, V>>(emptyMap())

    fun snapshot(): Map<K, V> = ref.load()

    fun update(block: (MutableMap<K, V>) -> Unit) {
        while (true) {
            val current = ref.load()
            val next = LinkedHashMap(current)
            block(next)
            if (ref.compareAndSet(current, next)) return
        }
    }

    fun clear() {
        ref.store(emptyMap())
    }
}
