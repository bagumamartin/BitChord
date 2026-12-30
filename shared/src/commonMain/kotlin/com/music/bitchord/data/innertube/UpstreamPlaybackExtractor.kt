package com.music.bitchord.data.innertube

import com.metrolist.innertubex.InnerTube
import com.metrolist.innertubex.InnerTubeLogger
import com.metrolist.innertubex.cipher.PlayerConfigRepository
import com.metrolist.innertubex.cipher.RemotePlayerConfigStore
import com.metrolist.innertubex.cipher.YouTubeCipherService
import com.metrolist.innertubex.extraction.AudioCodecPreference
import com.metrolist.innertubex.extraction.AudioQuality
import com.metrolist.innertubex.extraction.ContentHints
import com.metrolist.innertubex.extraction.ExtractedStream
import com.metrolist.innertubex.extraction.InnerTubeExtractor
import com.metrolist.innertubex.extraction.generateClientPlaybackNonce
import com.metrolist.innertubex.models.YouTubeClient
import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.proxy.ProxyHttpClients
import com.music.bitchord.data.proxy.ProxyRouter
import com.music.bitchord.data.settings.AppSettings
import com.music.bitchord.data.settings.YtmCodecPreference
import io.ktor.client.statement.bodyAsText
import kotlin.concurrent.atomics.AtomicReference
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import kotlin.time.TimeSource
import kotlin.time.TimeMark
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** One ready AVC/MP4 rendition of the video side, for the adaptive playlist. */
internal data class VideoRendition(
    val url: String,
    val width: Int,
    val height: Int,
    val itag: Int?,
    val codecs: String?,
    val bitrate: Int?,
)

/**
 * The video side of a track: one AVC/MP4 rendition the Apple picture player can
 * actually decode.
 *
 * The extraction stack returns the single rendition *it* selected, which is
 * often VP9/WebM; `AVPlayer` cannot render that. So the video side is chosen
 * here from the same visitor-backed profile's player response, AVC only, and
 * only when the URL is a ready media URL. Null means the track has no usable
 * video side and the artwork stays.
 */
internal data class VideoSide(
    val url: String,
    val width: Int?,
    val height: Int?,
    val itag: Int?,
    val mimeType: String,
    val codecs: String?,
    val bitrate: Int?,
    val headers: Map<String, String>,
    val availableVideoHeights: List<Int>,
    val urlHasNParameter: Boolean,
    val clientName: String,
    val profileId: String,
    val musicVideoType: String?,
    val renditions: List<VideoRendition> = emptyList(),
    val alignmentAudioUrl: String? = null,
)

/** Same maintained extraction stack as Android upstream, on the shared Darwin transport. */
@OptIn(ExperimentalAtomicApi::class)
internal object UpstreamPlaybackExtractor {
    /** Upstream's deck caps a music video at 1080p (videoDeck.ts `maxHeight`). */
    private const val MAX_VIDEO_HEIGHT = 1080

    /**
     * The visitor-backed profile the audio path actually resolves through. Its
     * automatic video selection is refused ("legacy direct playback verified
     * for normal audio only"), but a direct request to it answers with both
     * AVC/MP4 and VP9/WebM renditions; only the former is decoded here.
     */
    private val VIDEO_CLIENT = YouTubeClient.VISIONOS_0_1
    private const val VIDEO_PROFILE = "VISIONOS_0_1"

    /** The extractor's own n-parameter test, which is private there. */
    private val N_PARAMETER_REGEX = Regex("(?:[?&]|%26)n(?:=|%3[dD])", RegexOption.IGNORE_CASE)
    private val CODECS_REGEX = Regex("codecs=\"([^\"]+)\"")

    private class Session(
        val generation: Long,
        val proxyGeneration: Long,
        val innerTube: InnerTube,
        val extractor: InnerTubeExtractor,
        val cipher: YouTubeCipherService,
    )
    private data class Issued(val id: String, val profile: String, val generation: Long)
    private val refreshScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val issued = AtomicReference<Map<String, Issued>>(emptyMap())
    private val excluded = AtomicReference<Map<String, TimeMark>>(emptyMap())
    // A profile that is refused track after track is not a per-track problem:
    // an account whose signed-in links are refused past the opening megabyte
    // would pay a failed preflight on every new song. Three distinct refused
    // tracks stand the profile down everywhere for half an hour; one served
    // range puts it straight back.
    private val refusedTracks = AtomicReference<Map<String, Set<String>>>(emptyMap())
    private val demotedUntil = AtomicReference<Map<String, TimeMark>>(emptyMap())
    fun onRefused(url: String, excludeClient: Boolean = true, responseCode: Int? = null) {
        val origin = issued.load()[url] ?: return
        if (origin.generation != Innertube.sessionGeneration) return
        // The URL was minted for a visitor googlevideo has now refused.
        if (origin.profile == CleanVisionClient.PROFILE) CleanVisionClient.forgetVisitor()
        if (excludeClient) while (true) {
            val old = excluded.load()
            val next = (if (old.size >= 64) emptyMap() else old) +
                ("${origin.generation}:${origin.id}:${origin.profile}" to TimeSource.Monotonic.markNow())
            if (excluded.compareAndSet(old, next)) break
        }
        if (excludeClient) noteCrossTrackRefusal(origin.generation, origin.profile, origin.id)
        DebugLog.w("media refused for ${origin.id} via profile ${origin.profile}" +
            "${responseCode?.let { " (HTTP $it)" } ?: ""}; profile set aside")
        refreshScope.launch {
            lock.withLock { session?.takeIf { it.generation == origin.generation }?.cipher }
                ?.let { runCatching { it.refreshAfterStreamRejection() } }
        }
    }

    /** The upstream profile that minted [url], for diagnostics and exclusion. */
    internal fun issuedProfile(url: String): String? = issued.load()[url]?.profile
    /**
     * Starts extraction over for [videoId]: a new player config, cipher and
     * PoToken binding. Profiles that refused this track stay excluded for the
     * exclusion window, so a fresh load must choose a different one.
     *
     * For when every client refused the same track within seconds. That is far
     * more often a session that has fallen out of favour (a stale player config,
     * a token bound to an old challenge) than a track that cannot play; the
     * rebuild refreshes the session while keeping each refusal's verdict.
     */
    suspend fun rebuildSession(videoId: String) {
        lock.withLock {
            session?.let { it.innerTube.close(); it.cipher.dispose() }
            session = null
        }
        // A rebuilt session gets a new player config and visitor, but a profile
        // that just refused sustained ranges for this track keeps that verdict:
        // clearing it made recovery walk straight back onto the same profile.
        while (true) {
            val old = issued.load()
            val next = old.filterValues { it.id != videoId }
            if (issued.compareAndSet(old, next)) break
        }
        PlaybackTokenBridge.invalidate()
        CleanVisionClient.forgetVisitor()
    }
    private val lock = Mutex()
    private var session: Session? = null
    private val logger = InnerTubeLogger { event ->
        // Library diagnostics may contain signed URLs. The shared redactor is
        // applied before anything reaches the system log; never print details maps.
        DebugLog.d("ITX ${event.tag}: ${event.message}")
    }
    private suspend fun current(): Session {
        val generation = Innertube.sessionGeneration
        val proxyGeneration = ProxyRouter.generation
        if (Innertube.cookie != null) Innertube.ensureSessionScope()
        Innertube.checkSession(generation)
        return lock.withLock {
            session?.takeIf { it.generation == generation && it.proxyGeneration == proxyGeneration }?.let { return@withLock it }
            session?.let { it.innerTube.close(); it.cipher.dispose() }
            val snapshot = Innertube.requestSession()
            // InnerTubeX takes one HttpClient for all its requests — YouTube
            // metadata, cipher config, and googlevideo media. Those hosts are
            // built-in sources that follow the global proxy setting, so the
            // client the route table decides for a YouTube URL is the right
            // one for every request this session makes. The session is rebuilt
            // when the proxy generation changes, so a mid-session proxy edit
            // takes effect on the next call rather than being ignored.
            val httpClient = ProxyHttpClients.clientFor("https://www.youtube.com/")
            val tube = InnerTube(httpClient, logger = logger)
            tube.replaceSession(snapshot.cookie, snapshot.visitor, snapshot.dataSyncId,
                snapshot.authUser ?: "0", useLoginForBrowse = snapshot.cookie != null,
                delegatedSessionId = snapshot.pageId)
            val repository = object : PlayerConfigRepository {
                override val enabled = true
                override val sourceUrl = "https://raw.githubusercontent.com/ZemerTeam/zemer-cipher/master/library/src/main/assets/player_configs.json"
                override val defaultSourceUrl = sourceUrl
                override var cachedJson = ""
                override var cachedAtMs = 0L
                override var cachedSourceUrl = ""
                override var cachedEtag = ""
            }
            val store = RemotePlayerConfigStore(httpClient, repository, logger)
            val cipher = YouTubeCipherService(httpClient, store, logger)
            cipher.setPreprocessedPlayerCache(
                read = { PreprocessedPlayerStore.read(it) },
                write = { key, value -> PreprocessedPlayerStore.write(key, value) },
            )
            val extractor = InnerTubeExtractor(
                configParser = com.metrolist.innertubex.extraction.YtConfigParserImpl(httpClient, tube, store, cipherService = cipher),
                cipherService = cipher, innerTube = tube, tokenProvider = PlaybackTokenBridge.tokenProvider(), logger = logger)
            Session(generation, proxyGeneration, tube, extractor, cipher).also { session = it }
        }
    }
    // A cached result may bypass extraction. Expire the tap hint in that case.
    private val liveTap = AtomicReference<Pair<String, TimeMark>?>(null)

    fun hintLiveStation(videoId: String) {
        liveTap.store(videoId to TimeSource.Monotonic.markNow())
    }

    private fun consumeLiveTap(videoId: String): Boolean {
        val tap = liveTap.load() ?: return false
        return tap.first == videoId && liveTap.compareAndSet(tap, null) && tap.second.elapsedNow() < 15.seconds
    }

    suspend fun extract(
        videoId: String,
        maxKbps: Int,
        codecPreference: YtmCodecPreference = YtmCodecPreference.AUTO,
    ): StreamResolver.ResolvedStream? =
        extractWithPaths(
            videoId, maxKbps, codecPreference,
            authenticated = Innertube.cookie != null,
            liveStation = consumeLiveTap(videoId),
            accountRefused = accountRefused(videoId),
            cleanVision = ::cleanFirst,
            vendor = ::extractVendorStream,
        )

    /** Signed-out playback keeps the reliable anonymous fast path; accounts try authenticated formats first. */
    internal suspend fun extractWithPaths(
        videoId: String,
        maxKbps: Int,
        codecPreference: YtmCodecPreference,
        authenticated: Boolean,
        liveStation: Boolean = false,
        accountRefused: Boolean = false,
        cleanVision: suspend (String, Int, YtmCodecPreference) -> StreamResolver.ResolvedStream?,
        vendor: suspend (String, Int, YtmCodecPreference) -> StreamResolver.ResolvedStream?,
    ): StreamResolver.ResolvedStream? {
        if (!authenticated || liveStation || accountRefused) {
            cleanVision(videoId, maxKbps, codecPreference)?.let {
                // A station can turn into a replay. Preserve account quality for files.
                if (!authenticated || accountRefused || it.mimeType == "application/vnd.apple.mpegurl") return it
            }
        }
        var failure: Throwable? = null
        val stream = try {
            vendor(videoId, maxKbps, codecPreference)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            failure = e
            null
        }
        if (stream != null) return stream
        if (authenticated) cleanVision(videoId, maxKbps, codecPreference)?.let { return it }
        failure?.let { throw it }
        return null
    }

    private suspend fun extractVendorStream(
        videoId: String,
        maxKbps: Int,
        codecPreference: YtmCodecPreference,
    ): StreamResolver.ResolvedStream? {
        val stream = extractStream(videoId, maxKbps, codecPreference) ?: return null
        // A signed-in client may only return a rolling fragment. Ask the
        // visionOS client for the live playlist before issuing a file URL.
        val metadata = stream.mediaMetadata
        if (metadata?.isLive == true && (metadata.durationSeconds ?: 0) <= 0) {
            // The account client can identify the broadcast but its fragment
            // cannot be played as a file. A declined clean request invalidates
            // its visitor, so the signed-in fallback can retry once with a fresh one.
            return cleanFirst(videoId, maxKbps, codecPreference)
        }
        check(stream.sabrBootstrap == null) { "This audio engine requires a progressive stream" }
        if (!withinBudget(stream.bitrate, maxKbps)) {
            DebugLog.d("$videoId: upstream ${stream.profileId} exceeded the ${maxKbps}kbps budget")
            return null
        }
        rememberIssued(stream.audioUrl, videoId, stream.profileId, Innertube.sessionGeneration)
        DebugLog.d("$videoId: upstream ${stream.profileId} selected ${(stream.bitrate ?: 0) / 1000}kbps")
        return StreamResolver.ResolvedStream(stream.audioUrl, (stream.bitrate ?: 0) / 1000,
            stream.mimeType.orEmpty() + (stream.codecs?.let { "; codecs=\"$it\"" } ?: ""),
            stream.headers, stream.loudnessDb, stream.mediaMetadata?.durationSeconds?.takeIf { it > 0 },
            stream.profileId)
    }

    /**
     * Whether to ask as a Premium account, which YouTube serves its 256 kbps
     * Opus without the proof it wants from everyone else. A budget under that
     * could not keep it, and AAC has a rung of its own that needs none of this.
     */
    internal fun premiumRoute(
        premium: Boolean, authenticated: Boolean, maxKbps: Int, codec: YtmCodecPreference,
    ): Boolean = premium && authenticated && maxKbps >= PREMIUM_OPUS_KBPS && codec != YtmCodecPreference.AAC

    private const val PREMIUM_OPUS_KBPS = 256

    internal fun withinBudget(bitrateBps: Int?, maxKbps: Int): Boolean {
        if (maxKbps == Int.MAX_VALUE) return true
        return bitrateBps != null && bitrateBps > 0 &&
            bitrateBps.toLong() <= maxKbps.toLong() * 1_000L
    }

    private fun YtmCodecPreference.toVendor(): AudioCodecPreference = when (this) {
        YtmCodecPreference.AUTO -> AudioCodecPreference.AUTO
        YtmCodecPreference.OPUS -> AudioCodecPreference.OPUS
        YtmCodecPreference.AAC -> AudioCodecPreference.AAC
    }

    /**
     * [CleanVisionClient] for anonymous reliability and as the signed-in fallback,
     * unless it already failed this track at the CDN. Null hands the track to the
     * extraction stack or returns its failure.
     */
    private suspend fun cleanFirst(
        videoId: String,
        maxKbps: Int,
        codecPreference: YtmCodecPreference,
    ): StreamResolver.ResolvedStream? {
        val generation = Innertube.sessionGeneration
        if (excludedProfiles(generation, videoId).contains(CleanVisionClient.PROFILE)) return null
        val served = CleanVisionClient.resolve(videoId, maxKbps, codecPreference) as? CleanVisionClient.Outcome.Served ?: return null
        Innertube.checkSession(generation)
        rememberIssued(served.stream.url, videoId, CleanVisionClient.PROFILE, generation)
        DebugLog.d("$videoId: clean visionOS selected ${served.stream.kbps}kbps")
        return served.stream
    }

    private fun excludedProfiles(generation: Long, videoId: String): Set<String> {
        val perTrack = excluded.load().filter { (key, at) ->
            key.startsWith("$generation:$videoId:") && at.elapsedNow() < EXCLUSION_WINDOW
        }.keys.map { it.substringAfterLast(":") }.toSet()
        val stoodDown = demotedUntil.load().filterValues { it.elapsedNow() < DEMOTION_WINDOW }.keys
        return perTrack + stoodDown
    }

    /**
     * Two signed-in profiles refused is the account's links being refused, not
     * one client's. Every client counts twice (with and without a token), so
     * walking the rest used up all of a track's attempts on the same answer and
     * never reached the anonymous client that would have played it.
     */
    internal fun accountRefused(videoId: String): Boolean =
        (excludedProfiles(Innertube.sessionGeneration, videoId) - CleanVisionClient.PROFILE).size >= 2

    private fun noteCrossTrackRefusal(generation: Long, profile: String, videoId: String) {
        // One track that keeps being refused is the per-track exclusion's job;
        // this memory is about distinct tracks piling up, so a track counts once.
        val key = "$generation:$profile"
        while (true) {
            val old = refusedTracks.load()
            val videos = old[key] ?: emptySet()
            if (videoId in videos) return
            if (videos.size + 1 < DEMOTION_THRESHOLD) {
                val next = if (old.size >= 16) emptyMap() else old + (key to (videos + videoId))
                if (refusedTracks.compareAndSet(old, next)) return
            } else {
                if (refusedTracks.compareAndSet(old, old - key)) {
                    demote(profile)
                    DebugLog.w("profile $profile refused on ${videos.size + 1} tracks; standing it down for all tracks")
                    return
                }
            }
        }
    }

    /** One served sustained range clears the memory: the profile is healthy again. */
    internal fun onSustainedVerified(profile: String) {
        drop(refusedTracks, "${Innertube.sessionGeneration}:$profile")
        drop(demotedUntil, profile)
    }

    private fun demote(profile: String) {
        while (true) {
            val old = demotedUntil.load()
            val next = (if (old.size >= 16) emptyMap() else old) + (profile to TimeSource.Monotonic.markNow())
            if (demotedUntil.compareAndSet(old, next)) return
        }
    }

    private fun <V> drop(map: AtomicReference<Map<String, V>>, key: String) {
        while (true) {
            val old = map.load()
            if (map.compareAndSet(old, old - key)) return
        }
    }

    private val EXCLUSION_WINDOW = 10.minutes
    private val DEMOTION_WINDOW = 30.minutes
    private const val DEMOTION_THRESHOLD = 3
    private val ALIGNMENT_AUDIO_TTL = 30.minutes
    private val alignmentAudioCache = AtomicReference<Map<String, Pair<TimeMark, String>>>(emptyMap())

    /**
     * Picks the best low-bitrate ready audio-only URL from an already-fetched
     * `adaptiveFormats` array (<= 64 kbps preferred, else lowest bitrate) so
     * video-timeline alignment avoids a redundant `/youtubei/v1/player` RTT.
     * HE-AAC (`mp4a.40.5`) only when there is nothing else: it decodes about
     * 40 ms later than the other renditions, which puts the picture off.
     */
    internal fun lowBitrateAudioUrl(formats: List<JsonElement>): String? {
        var bestUnderCap: Pair<Int, String>? = null
        var lowestAny: Pair<Int, String>? = null
        var lowestLate: Pair<Int, String>? = null
        for (element in formats) {
            val format = element as? kotlinx.serialization.json.JsonObject ?: continue
            val mime = format["mimeType"]?.jsonPrimitive?.contentOrNull ?: continue
            if (!mime.startsWith("audio/", ignoreCase = true)) continue
            val url = format["url"]?.jsonPrimitive?.contentOrNull ?: continue
            if (!isReadyMediaUrl(url)) continue
            val bps = format["bitrate"]?.jsonPrimitive?.intOrNull ?: 0
            if (mime.contains("mp4a.40.5", ignoreCase = true)) {
                if (bps > 0 && (lowestLate == null || bps < lowestLate.first)) lowestLate = bps to url
                continue
            }
            if (bps in 1..64_000) {
                if (bestUnderCap == null || bps > bestUnderCap.first) bestUnderCap = bps to url
            }
            if (bps > 0 && (lowestAny == null || bps < lowestAny.first)) lowestAny = bps to url
        }
        return (bestUnderCap ?: lowestAny ?: lowestLate)?.second
    }

    internal fun rememberAlignmentAudio(
        videoId: String,
        formats: List<JsonElement>,
        generation: Long = Innertube.sessionGeneration,
    ): String? {
        val url = lowBitrateAudioUrl(formats) ?: return null
        val key = "$generation|$videoId"
        val now = TimeSource.Monotonic.markNow()
        while (true) {
            val old = alignmentAudioCache.load()
            val next = (if (old.size >= 64) old.filterValues { it.first.elapsedNow() < ALIGNMENT_AUDIO_TTL } else old) +
                (key to (now to url))
            if (alignmentAudioCache.compareAndSet(old, next)) return url
        }
    }

    internal fun cachedAlignmentAudioUrl(
        videoId: String,
        generation: Long = Innertube.sessionGeneration,
    ): String? =
        alignmentAudioCache.load()["$generation|$videoId"]
            ?.takeIf { it.first.elapsedNow() < ALIGNMENT_AUDIO_TTL }
            ?.second

    /** Internal seam for resolver tests and the diagnostic profile lookup. */
    internal fun rememberIssued(url: String, videoId: String, profile: String, generation: Long = Innertube.sessionGeneration) {
        remember(url, Issued(videoId, profile, generation))
    }

    internal fun resetRefusalsForTest() {
        excluded.store(emptyMap())
        issued.store(emptyMap())
        refusedTracks.store(emptyMap())
        demotedUntil.store(emptyMap())
    }

    internal fun isExcludedForTest(videoId: String, profile: String): Boolean =
        excludedProfiles(Innertube.sessionGeneration, videoId).contains(profile)

    private fun remember(url: String, origin: Issued) {
        while (true) {
            val old = issued.load()
            val next = (if (old.size >= 64) emptyMap() else old) + (url to origin)
            if (issued.compareAndSet(old, next)) break
        }
    }

    /**
     * The track's AVC/MP4 video side. The direct profile remains the fast path;
     * if its response is ciphered, refused, or offers no ready AVC rendition,
     * the maintained extractor gets a bounded chance to recover one. WebM is
     * excluded in both selection and SABR variants because AVPlayer cannot
     * decode it, and the Apple-only AVC/MP4 check remains authoritative.
     */
    suspend fun videoSide(videoId: String): VideoSide? {
        val session = current()
        return firstVideoSide(
            videoId = videoId,
            direct = { visitor -> directVideoSide(session, videoId, visitor) },
            visitor = { fresh -> if (fresh) Innertube.mintAnonymousVisitor() else Innertube.ensureVisitorData() },
            extracted = {
                extractVideoSide(session, videoId, VIDEO_PROFILE) ?: extractVideoSide(session, videoId, null)
            },
        )
    }

    /**
     * Null only when YouTube described the video and it has no usable picture.
     * A refusal (the bot check, a dropped connection) says nothing about the
     * video, so it is thrown: reported as null it was remembered as "this song
     * has no music video" until the app was reopened. A visitor id YouTube has
     * stopped trusting is refused for every video, so one fresh one is tried.
     */
    internal suspend fun firstVideoSide(
        videoId: String,
        direct: suspend (visitor: String?) -> VideoSide?,
        visitor: suspend (fresh: Boolean) -> String?,
        extracted: suspend () -> VideoSide?,
    ): VideoSide? {
        var refusal: VideoSideRefused? = null
        for (fresh in listOf(false, true)) {
            try {
                refusal = null
                direct(visitor(fresh))?.let { return it }
                break
            } catch (e: VideoSideRefused) {
                refusal = e
            }
        }
        extracted()?.let { return it }
        refusal?.let {
            DebugLog.d("$videoId: video side refused: ${it.message}")
            throw it
        }
        return null
    }

    /** YouTube would not say what the video offers; asking later may work. */
    internal class VideoSideRefused(reason: String) : Exception(reason)

    /** Capabilities for the Apple picture player, independent of audio WebM support. */
    internal fun videoHints(clientOverride: String? = VIDEO_PROFILE): ContentHints =
        ContentHints(
            wantVideo = true,
            maxVideoHeight = MAX_VIDEO_HEIGHT,
            playbackClientOverrideId = clientOverride,
        ).withStreamCapabilities(
            allowHls = false,
            allowSabr = false,
            allowBoundedRange = true,
            allowProgressive = false,
            allowWebmVideo = false,
        )

    private suspend fun extractVideoSide(
        session: Session,
        videoId: String,
        clientOverride: String?,
    ): VideoSide? {
        val stream = try {
            session.extractor.extract(
                videoId = videoId,
                hints = videoHints(clientOverride),
                excludedClients = excludedProfiles(session.generation, videoId) - CleanVisionClient.PROFILE,
                audioQuality = AudioQuality.LOW,
                clientPlaybackNonce = generateClientPlaybackNonce(),
            )
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            DebugLog.d("$videoId: video extraction via ${clientOverride ?: "automatic selection"} failed: ${e.message}")
            return null
        }
        Innertube.checkSession(session.generation)
        val side = stream?.toAvcVideoSide() ?: return null
        DebugLog.d("$videoId: extracted video side itag=${side.itag} ${side.width}x${side.height} via ${side.profileId}")
        return side
    }

    private fun ExtractedStream.toAvcVideoSide(): VideoSide? {
        val url = videoUrl ?: return null
        val width = videoWidth ?: return null
        val height = videoHeight ?: return null
        if (width <= 0 || height <= 0 || height > MAX_VIDEO_HEIGHT || !isReadyMediaUrl(url)) return null
        if (sabrBootstrap != null || sabrVideoBootstrap != null) return null
        val mimeType = videoMimeType.orEmpty() + (videoCodecs?.let { "; codecs=\"$it\"" } ?: "")
        if (!isAvcVideo(mimeType, videoCodecs)) return null
        val codecs = videoCodecs ?: CODECS_REGEX.find(mimeType)?.groupValues?.getOrNull(1)
        // The extractor selected one rendition; that is all this path can offer.
        return VideoSide(
            url = url,
            width = width,
            height = height,
            itag = videoItag,
            mimeType = mimeType,
            codecs = codecs,
            bitrate = videoBitrate,
            headers = headers,
            availableVideoHeights = availableVideoHeights,
            urlHasNParameter = N_PARAMETER_REGEX.containsMatchIn(url),
            clientName = clientName,
            profileId = profileId,
            musicVideoType = mediaMetadata?.musicVideoType,
            renditions = listOf(VideoRendition(url, width, height, videoItag, codecs, videoBitrate)),
        )
    }

    /** AVC in MP4 only; WebM, AV1 and muxed audio/video are not offered to AVPlayer. */
    internal fun isAvcVideo(mimeType: String, codecs: String? = null): Boolean =
        mimeType.startsWith("video/mp4", ignoreCase = true) &&
            !mimeType.contains("mp4a", ignoreCase = true) &&
            (mimeType + " " + codecs.orEmpty()).contains("avc1", ignoreCase = true)

    private suspend fun directVideoSide(
        session: Session,
        videoId: String,
        visitor: String?,
    ): VideoSide? {
        val response = try {
            session.innerTube.player(VIDEO_CLIENT, videoId, requestVisitorData = visitor)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            throw VideoSideRefused("request failed: ${e.message}")
        }
        Innertube.checkSession(session.generation)
        val root = try {
            Json.parseToJsonElement(response.bodyAsText()).jsonObject
        } catch (e: Throwable) {
            throw VideoSideRefused("response was not JSON")
        }
        val playability = root["playabilityStatus"]?.jsonObject
        val status = playability?.get("status")?.jsonPrimitive?.contentOrNull
        // ERROR is a video that is gone. The rest, the bot check among them,
        // are about who is asking.
        if (status == "ERROR") return null
        if (status != null && status != "OK") {
            throw VideoSideRefused("$status ${playability["reason"]?.jsonPrimitive?.contentOrNull.orEmpty()}")
        }
        val formats = root["streamingData"]?.jsonObject?.get("adaptiveFormats")?.jsonArray ?: return null
        val alignmentAudio = rememberAlignmentAudio(videoId, formats, session.generation)
        val chosen = parseDirectVideoSide(root, alignmentAudioUrl = alignmentAudio)
        if (chosen == null) {
            DebugLog.d("$videoId: no direct AVC/MP4 video side; trying maintained extraction")
        } else {
            DebugLog.d("$videoId: video side itag=${chosen.itag} ${chosen.width}x${chosen.height} ${(chosen.bitrate ?: 0) / 1000}kbps, ${chosen.renditions.size} renditions")
        }
        return chosen
    }

    internal fun parseDirectVideoSide(
        root: kotlinx.serialization.json.JsonObject,
        alignmentAudioUrl: String? = null,
    ): VideoSide? {
        val formats = root["streamingData"]?.jsonObject?.get("adaptiveFormats")?.jsonArray ?: return null
        val musicVideoType = root["videoDetails"]?.jsonObject?.get("musicVideoType")?.jsonPrimitive?.contentOrNull
        val heights = mutableSetOf<Int>()
        for (element in formats) {
            val format = element.jsonObject
            val mimeType = format["mimeType"]?.jsonPrimitive?.contentOrNull ?: continue
            if (!mimeType.startsWith("video/")) continue
            val height = format["height"]?.jsonPrimitive?.intOrNull
            if (height != null && height > 0) heights += height
        }
        val renditions = avcRenditions(formats)
        val best = renditions.maxByOrNull { it.bitrate ?: 0 } ?: return null
        return VideoSide(
            url = best.url,
            width = best.width,
            height = best.height,
            itag = best.itag,
            mimeType = "video/mp4" + (best.codecs?.let { "; codecs=\"$it\"" } ?: ""),
            codecs = best.codecs,
            bitrate = best.bitrate,
            headers = emptyMap(),
            availableVideoHeights = heights.sorted(),
            urlHasNParameter = false,
            clientName = VIDEO_CLIENT.clientName,
            profileId = VIDEO_PROFILE,
            musicVideoType = musicVideoType,
            renditions = renditions,
            alignmentAudioUrl = alignmentAudioUrl,
        )
    }

    /**
     * Every ready AVC/MP4 rendition up to [maxHeight], the best bitrate per
     * height, shortest first. WebM, AV1, muxed audio/video, throttled (`n`)
     * URLs and heights above the cap are left out: AVPlayer cannot decode
     * them or the CDN will not serve them at line rate.
     */
    internal fun avcRenditions(formats: List<JsonElement>, maxHeight: Int = MAX_VIDEO_HEIGHT): List<VideoRendition> {
        val byHeight = mutableMapOf<Int, VideoRendition>()
        for (element in formats) {
            val format = element.jsonObject
            val mimeType = format["mimeType"]?.jsonPrimitive?.contentOrNull ?: continue
            if (!mimeType.startsWith("video/")) continue
            if (!isAvcVideo(mimeType)) continue
            val height = format["height"]?.jsonPrimitive?.intOrNull
            val width = format["width"]?.jsonPrimitive?.intOrNull
            if (width == null || width <= 0 || height == null || height <= 0 || height > maxHeight) continue
            val url = format["url"]?.jsonPrimitive?.contentOrNull ?: continue
            if (!isReadyMediaUrl(url)) continue
            val bitrate = format["bitrate"]?.jsonPrimitive?.intOrNull
            val rendition = VideoRendition(
                url = url,
                width = width,
                height = height,
                itag = format["itag"]?.jsonPrimitive?.intOrNull,
                codecs = CODECS_REGEX.find(mimeType)?.groupValues?.getOrNull(1),
                bitrate = bitrate,
            )
            val current = byHeight[height]
            if (current == null || (bitrate ?: 0) > (current.bitrate ?: 0)) byHeight[height] = rendition
        }
        return byHeight.values.sortedBy { it.height }
    }

    /** A media URL that can be fetched as it stands: an allowed host and no `n` left to transform. */
    internal fun isReadyMediaUrl(value: String): Boolean =
        isAllowedVideoUrl(value) && !N_PARAMETER_REGEX.containsMatchIn(value)

    /** The extractor's own media-host rule: https, port 443, `/videoplayback` on a Google host. */
    private fun isAllowedVideoUrl(value: String): Boolean =
        runCatching {
            val url = io.ktor.http.Url(value)
            url.protocol == io.ktor.http.URLProtocol.HTTPS &&
                url.port == 443 &&
                (url.host == "googlevideo.com" || url.host.endsWith(".googlevideo.com")) &&
                url.encodedPath == "/videoplayback"
        }.getOrDefault(false)

    private suspend fun extractStream(
        videoId: String,
        maxKbps: Int,
        codecPreference: YtmCodecPreference,
    ): ExtractedStream? {
        val session = current()
        val authenticated = session.innerTube.hasSapCookieAuth()
        val stream = session.extractor.extract(
            videoId = videoId,
            hints = ContentHints(
                wantVideo = false,
                maxAudioKbps = maxKbps,
                audioCodecPreference = codecPreference.toVendor(),
            ).withPremium(
                premiumRoute(AppSettings.youtubePremiumAudio.value, authenticated, maxKbps, codecPreference),
            ).withStreamCapabilities(allowHls = false, allowSabr = false, allowBoundedRange = true),
            excludedClients = excludedProfiles(session.generation, videoId) - CleanVisionClient.PROFILE,
            audioQuality = when {
                authenticated -> AudioQuality.HIGH
                maxKbps <= 64 -> AudioQuality.LOW
                else -> AudioQuality.AUTO
            },
            clientPlaybackNonce = generateClientPlaybackNonce()) ?: return null
        Innertube.checkSession(session.generation)
        return stream
    }
}
