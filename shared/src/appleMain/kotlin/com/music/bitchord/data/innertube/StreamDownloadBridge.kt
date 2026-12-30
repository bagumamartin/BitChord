package com.music.bitchord.data.innertube

import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.http.Http
import com.music.bitchord.data.http.HttpStatusException
import com.music.bitchord.data.http.ProbeResult
import com.music.bitchord.data.http.RawHttpBytes
import com.music.bitchord.data.proxy.ProxyHttpClients
import com.music.bitchord.data.settings.YtmCodecPreference
import io.ktor.client.plugins.timeout
import io.ktor.client.request.header
import io.ktor.client.request.prepareGet
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpHeaders
import io.ktor.utils.io.readAvailable
import kotlinx.cinterop.CPointer
import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.convert
import kotlinx.cinterop.usePinned
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withTimeoutOrNull
import platform.Foundation.NSMutableData
import platform.Foundation.NSFileManager
import platform.Foundation.NSLock
import platform.Foundation.NSTemporaryDirectory
import platform.Foundation.NSUUID
import platform.Foundation.writeToFile
import platform.posix.FILE
import platform.posix.fclose
import platform.posix.fflush
import platform.posix.fopen
import platform.posix.fwrite

/**
 * Swift-facing bridge for downloading audio streams.
 *
 * Goes through [Http.getBytes], so the media fetch shares its connection context
 * with the `player` request that minted the URL and with the probe that cleared
 * it. That is upstream's rule and the reason [Http] is one client:
 *
 *  > googlevideo binds a stream URL to the connection context of the `player`
 *  > request that minted it. If Innertube and the media fetch used separate HTTP
 *  > stacks they could resolve to different addresses (v4 vs v6) and the media
 *  > fetch would come back 403.
 *
 * (An earlier version ran a client of its own, on the theory that URLSession has
 * a different TLS fingerprint from Ktor's Darwin engine. That was a symptom of
 * the split, not a cause of it — and with one client there is no longer a second
 * fingerprint to differ.)
 *
 * Upstream's ExoPlayer starts as soon as the first bounded range arrives, and
 * [streamToFile] matches that: the first chunk is on disk and [ready] fires so
 * the engine can play while later chunks keep appending.
 */
object StreamDownloadBridge {

    private val bridgeScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val jobsLock = NSLock()
    private val downloadJobs = mutableMapOf<String, Job>()

    fun interface DownloadCallback {
        fun onResult(path: String?, message: String?)
    }
    fun interface ProgressCallback {
        fun onProgress(received: Long, total: Long)
    }

    fun downloadWithProgress(downloadId: String, url: String, headers: Map<String, String>, progress: ProgressCallback, callback: DownloadCallback) {
        startStream(downloadId, url, headers, ready = DownloadCallback { _, _ -> }, done = callback, progress = progress)
    }

    /** Wait for the whole file, then [callback]. Prefetch / cache path. */
    fun download(downloadId: String, url: String, headers: Map<String, String>, callback: DownloadCallback) {
        startStream(downloadId, url, headers, ready = DownloadCallback { _, _ -> }, done = callback)
    }

    /** Stops the active network/file job for one download, if it has started. */
    fun cancel(downloadId: String) {
        jobsLock.lock()
        val job = downloadJobs.remove(downloadId)
        jobsLock.unlock()
        job?.cancel()
    }

    /**
     * Progressive fetch. [ready] fires once the first chunk is on disk, so play can
     * start; [done] fires when the last chunk is written, or on error.
     *
     * The chunk size is [PlayerClient.rangeBytesFor] — the most this URL's own
     * client will serve in one range, and deliberately the same figure
     * [Http.probe] asks for. A probe smaller than the real fetch cannot see a
     * refusal the real fetch would meet, which is what "it loads and then doesn't
     * play" is made of.
     *
     * It was a fixed 2 MiB, which was wrong in both directions. Against most
     * clients that is twice what they will serve in one range, so every chunk
     * past the first was asking for a refusal; and against `ANDROID_VR` and
     * `TVHTML5_SIMPLY` — which cap at half a megabyte — it was asking for four
     * times too much, so a working client produced a track that died one megabyte
     * in. The figure is a property of the URL's client, not a constant.
     *
     * A 403 on a chunk is reported to [StreamResolver.onPlaybackRefused] rather
     * than retried blindly. Retrying the same URL against the same client is how a
     * session talks itself into being throttled, and the resolver already knows how
     * to forget the URL and stand the client down — which is the response that
     * actually changes the next attempt.
     */
    fun streamToFile(
        url: String,
        headers: Map<String, String>,
        ready: DownloadCallback,
        done: DownloadCallback,
    ) {
        DirectStreamDownload.create(bridgeScope, url, headers, ready, done).start()
    }

    fun streamSourceRequest(requestId: String, url: String, headers: Map<String, String>, ready: DownloadCallback, done: DownloadCallback) {
        val job = DirectStreamDownload.create(bridgeScope, url, headers, ready, done)
        register(requestId, job)
        job.start()
    }

    fun streamTrackRequest(requestId: String, videoId: String, maxKbps: Int, codecPreference: String,
                           url: String, headers: Map<String, String>, expectedMimeType: String?,
                           firstRangeRetry: Int, ready: DownloadCallback, done: DownloadCallback) {
        startStream(requestId, url, headers, ready, done, videoId, maxKbps,
            YtmCodecPreference.fromName(codecPreference), expectedMimeType, firstRangeRetry)
    }

    private fun register(id: String, job: Job) {
        jobsLock.lock(); downloadJobs[id] = job; jobsLock.unlock()
        job.invokeOnCompletion {
            jobsLock.lock()
            if (downloadJobs[id] === job) downloadJobs.remove(id)
            jobsLock.unlock()
        }
    }

    /**
     * [streamToFile] for a YouTube track, which lets a refusal *mid-track* be
     * answered with a fresh URL for the same rendition, resumed at the same byte.
     * Without the id the bridge can only give up, and the listener hears the song
     * stop part-way through.
     */
    fun streamTrackToFile(
        videoId: String,
        maxKbps: Int,
        url: String,
        headers: Map<String, String>,
        expectedMimeType: String?,
        firstRangeRetry: Int,
        ready: DownloadCallback,
        done: DownloadCallback,
        codecPreference: String = "AUTO",
    ) {
        startStream(null, url, headers, ready, done, videoId = videoId, maxKbps = maxKbps,
            codecPreference = YtmCodecPreference.fromName(codecPreference),
            expectedMimeType = expectedMimeType, firstRangeRetry = firstRangeRetry)
    }

    /**
     * The device's network path changed (Wi-Fi ↔ cellular, VPN up, captive portal
     * cleared). A request in flight on the old interface would otherwise sit out
     * its whole timeout before failing; every active stream drops it and asks again
     * at the same offset, and any stream waiting out a backoff retries now.
     */
    fun networkChanged() {
        networkGeneration.value = networkGeneration.value + 1
        StreamResolver.onNetworkChanged()
        DebugLog.d("network path changed; active streams will re-request at their offsets")
    }

    private val networkGeneration = MutableStateFlow(0L)
    private val networkAvailable = MutableStateFlow(true)
    internal suspend fun awaitConnectivity() { networkAvailable.first { it } }

    fun networkStatus(available: Boolean) {
        if (networkAvailable.value != available) {
            networkAvailable.value = available
            networkChanged()
        }
    }

    private class NetworkChanged : Exception("network path changed")

    /**
     * One range, abandoned early if the network path changes underneath it.
     * Returns null when it was abandoned for that reason.
     */
    private suspend fun fetchRange(url: String, headers: Map<String, String>, maxBytes: Int): RawHttpBytes? {
        val startGeneration = networkGeneration.value
        return coroutineScope {
            val fetch = async { Http.getBytesRaw(url, headers, maxBytes, CHUNK_TIMEOUT_MS) }
            val watcher = launch {
                networkGeneration.first { it != startGeneration }
                fetch.cancel(CancellationException("network changed"))
            }
            try {
                fetch.await()
            } catch (e: CancellationException) {
                currentCoroutineContext().ensureActive()
                null
            } finally {
                watcher.cancel()
            }
        }
    }

    // Only the first playback range gets a second attempt. Both requests
    // use identical credentials and byte offsets. Only validated bytes win.
    internal suspend fun <T : Any> openingRange(fetch: suspend () -> T): T = coroutineScope {
        val first = async { runCatching { fetch() } }
        val fast = withTimeoutOrNull(1_200) { first.await() }
        if (fast != null) return@coroutineScope fast.getOrThrow()
        val second = async { runCatching { fetch() } }
        try {
            val (result, other) = select {
                first.onAwait { it to second }
                second.onAwait { it to first }
            }
            result.getOrElse { original ->
                currentCoroutineContext().ensureActive()
                other.await().getOrElse { throw original }
            }
        } finally {
            first.cancel()
            second.cancel()
        }
    }

    internal fun rangeSize(offset: Long, chunk: Long, webmPlayback: Boolean): Long = when {
        offset == 0L && webmPlayback -> minOf(chunk, 48L * 1024)
        offset == 0L || (webmPlayback && offset < FIRST_RANGE_BYTES) -> minOf(chunk, FIRST_RANGE_BYTES)
        else -> chunk
    }

    /** Sleep [millis], or less if the network path changes first. */
    private suspend fun backoff(millis: Long) {
        val startGeneration = networkGeneration.value
        withTimeoutOrNull(millis) { networkGeneration.first { it != startGeneration } }
    }

    @OptIn(ExperimentalForeignApi::class)
    private fun startStream(
        downloadId: String?,
        url: String,
        headers: Map<String, String>,
        ready: DownloadCallback,
        done: DownloadCallback,
        videoId: String? = null,
        maxKbps: Int = Int.MAX_VALUE,
        codecPreference: YtmCodecPreference = YtmCodecPreference.AUTO,
        expectedMimeType: String? = null,
        firstRangeRetry: Int = 0,
        progress: ProgressCallback? = null,
    ) {
        val job = bridgeScope.launch(start = CoroutineStart.LAZY) {
            var tmpPath: String? = null
            var file: CPointer<FILE>? = null
            try {
                var currentUrl = url
                var currentHeaders = headers
                var chunkSize = minOf(PlayerClient.rangeBytesFor(url), 1024L * 1024)
                var declaredLength = PlayerClient.lengthFromUrl(url)
                val playback = downloadId?.startsWith("playback:") == true && videoId != null
                val webmPlayback = playback && expectedMimeType?.startsWith("audio/webm", ignoreCase = true) == true
                DebugLog.d(
                    "stream starting: profile=${profileOf(url)} itag=${itagOf(url) ?: "?"} " +
                        "length=${declaredLength ?: "unknown"}"
                )
                check(declaredLength == null || declaredLength in 1..MAX_BYTES) { "Invalid audio download size" }
                val tmpDir = NSTemporaryDirectory()
                val ext = when {
                    url.contains("mime=video", ignoreCase = true) ||
                        url.contains("itag=18") -> "mp4"
                    else -> "m4a"
                }
                val path = "$tmpDir/bitchord-${NSUUID().UUIDString}.$ext"
                tmpPath = path

                // Upstream reads the total out of the URL's own `clen` rather than
                // making a request to find out, so read-ahead knows when it is done.
                writeLengthFile(path, declaredLength)
                NSMutableData().writeToFile("$path.grow", atomically = true)

                var offset = 0L
                var consecutiveEmpty = 0
                var readyFired = false
                var failures = 0
                var remints = 0
                var fullGetTried = false

                suspend fun appendChunk(bytes: ByteArray) {
                    if (file == null) {
                        file = fopen(path, "wb")
                            ?: throw IllegalStateException("open $path failed")
                    }
                    bytes.usePinned { pinned ->
                        val written = fwrite(
                            pinned.addressOf(0),
                            1.convert(),
                            bytes.size.convert(),
                            file,
                        )
                        if (written.toLong() != bytes.size.toLong()) {
                            throw IllegalStateException("short write at offset $offset")
                        }
                    }
                    fflush(file)
                    offset += bytes.size
                    check(offset <= MAX_BYTES) { "Audio exceeds the download size limit" }
                    progress?.onProgress(offset, declaredLength ?: 0)
                    if (!readyFired) {
                        currentCoroutineContext().ensureActive()
                        readyFired = true
                        DebugLog.d(
                            "first chunk ready: $path ($offset bytes, profile=${profileOf(currentUrl)}, " +
                                "itag=${itagOf(currentUrl) ?: "?"})"
                        )
                        ready.onResult(path, null)
                    }
                }

                while (true) {
                    networkAvailable.first { it }
                    currentCoroutineContext().ensureActive()
                    // The first range is small so the decoder has its header and
                    // first frames in a fraction of the time a full range takes;
                    // first sound waits on this one request and nothing else.
                    val want = minOf(rangeSize(offset, chunkSize, webmPlayback),
                        declaredLength?.let { it - offset } ?: chunkSize)
                    check(want > 0) { "Invalid audio range offset" }
                    val rangeEnd = offset + want - 1
                    val rangeHeaders = currentHeaders + ("Range" to "bytes=$offset-$rangeEnd")

                    val data = try {
                        if (offset == 0L) {
                            suspend fun opening(): Pair<ByteArray, Long?> {
                                val response = fetchRange(currentUrl, rangeHeaders, want.toInt() + 1)
                                    ?: throw NetworkChanged()
                                if (response.status !in 200..299) throw HttpStatusException(response.status)
                                val bytes = validateFirstMediaRange(response, expectedMimeType)
                                return bytes to validateAppendedRange(response, offset, want, declaredLength)
                            }
                            val (bytes, total) = if (playback && failures == 0) openingRange { opening() } else opening()
                            declaredLength = total
                            writeLengthFile(path, declaredLength)
                            bytes
                        } else {
                            val response = fetchRange(currentUrl, rangeHeaders, want.toInt() + 1) ?: throw NetworkChanged()
                            declaredLength = validateAppendedRange(response, offset, want, declaredLength)
                            response.body!!
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Throwable) {
                        val code = httpCodeOf(e)
                        if (offset == 0L && !readyFired && videoId != null &&
                            (e is InvalidFirstMediaRangeException || (code != null && code in REFUSAL_CODES))) {
                            val status = (e as? InvalidFirstMediaRangeException)?.responseCode ?: code ?: 0
                            // The client that minted a refused URL is set aside at
                            // once, as upstream does: asking it again spent one of
                            // the few attempts on the answer it had just given.
                            StreamResolver.onFirstRangeRejected(currentUrl, status, excludeClient = true)
                            throw e
                        }
                        if (e is InvalidFirstMediaRangeException) throw e
                        if (e is InvalidMediaRangeException) throw e
                        if (!networkAvailable.value || e is NetworkChanged) continue
                        if (code != null && code in REFUSAL_CODES) {
                            DebugLog.w(
                                "stream refused with $code at offset $offset " +
                                    "(profile=${profileOf(currentUrl)}, itag=${itagOf(currentUrl) ?: "?"}, " +
                                    "length=${declaredLength ?: "unknown"})"
                            )
                            StreamResolver.onPlaybackRefused(currentUrl, code)
                            // Some googlevideo profiles refuse continuation ranges
                            // while still serving the whole file to a plain GET.
                            // Try that once before giving up on the URL.
                            if (!fullGetTried && fullGetFallbackEligible(currentUrl, offset)) {
                                fullGetTried = true
                                try {
                                    DebugLog.w(
                                        "trying non-ranged full GET at offset $offset " +
                                            "(profile=${profileOf(currentUrl)}, itag=${itagOf(currentUrl) ?: "?"})"
                                    )
                                    val total = fetchFullBody(
                                        url = currentUrl,
                                        headers = currentHeaders,
                                        skipBytes = offset,
                                        knownLength = declaredLength,
                                        append = { chunk -> appendChunk(chunk) },
                                    )
                                    if (total != null) {
                                        declaredLength = total
                                        writeLengthFile(path, total)
                                    }
                                    DebugLog.d(
                                        "non-ranged full GET completed at offset $offset " +
                                            "(profile=${profileOf(currentUrl)}, itag=${itagOf(currentUrl) ?: "?"})"
                                    )
                                    break
                                } catch (fullError: CancellationException) {
                                    throw fullError
                                } catch (fullError: Throwable) {
                                    DebugLog.w(
                                        "non-ranged full GET failed at offset $offset: " +
                                            "${fullError::class.simpleName} ${fullError.message ?: ""}"
                                    )
                                }
                            }
                            // Before the first byte the host re-resolves on its own.
                            // Mid-track it cannot without restarting the song, so
                            // the bridge asks for a fresh URL. The same rendition
                            // resumes at this byte; a different rendition has a
                            // different byte layout and the host must fetch a fresh
                            // file and restart at the playback position.
                            val fresh = if (readyFired && videoId != null && remints < MAX_REMINTS) {
                                remints++
                                runCatching { resolveRemint(videoId, maxKbps, codecPreference) }.getOrNull()
                            } else null
                            if (fresh == null) throw e
                            if (!sameRendition(currentUrl, fresh.url)) {
                                if (!readyFired) {
                                    currentUrl = fresh.url
                                    currentHeaders = fresh.headers
                                    chunkSize = minOf(PlayerClient.rangeBytesFor(fresh.url), 1024L * 1024)
                                    declaredLength = PlayerClient.lengthFromUrl(fresh.url)
                                    writeLengthFile(path, declaredLength)
                                    fullGetTried = false
                                    continue
                                }
                                val oldItag = itagOf(currentUrl)
                                val newItag = itagOf(fresh.url)
                                val oldLength = PlayerClient.lengthFromUrl(currentUrl)
                                val newLength = PlayerClient.lengthFromUrl(fresh.url)
                                DebugLog.w(
                                    "stream rendition changed at offset $offset " +
                                        "(profile=${profileOf(currentUrl)}→${profileOf(fresh.url)}, " +
                                        "itag=${oldItag ?: "?"}→${newItag ?: "?"}, " +
                                        "length=${oldLength ?: "?"}→${newLength ?: "?"}); host will fetch a fresh file"
                                )
                                throw RenditionChangedException()
                            }
                            DebugLog.d(
                                "stream re-minted at offset $offset " +
                                    "(profile=${profileOf(currentUrl)}→${profileOf(fresh.url)}, " +
                                    "itag=${itagOf(fresh.url) ?: "?"}); resuming on a fresh URL"
                            )
                            currentUrl = fresh.url
                            currentHeaders = fresh.headers
                            chunkSize = minOf(PlayerClient.rangeBytesFor(fresh.url), 1024L * 1024)
                            fullGetTried = false
                            continue
                        }
                        // Transport trouble (and 5xx/429): the URL is still good,
                        // so ask again for the same bytes rather than ending here.
                        failures++
                        if (failures > MAX_TRANSPORT_RETRIES) {
                            DebugLog.w("stream chunk failed at offset $offset after $failures tries: ${e.message}")
                            throw e
                        }
                        val wait = BACKOFF_MS[minOf(failures - 1, BACKOFF_MS.lastIndex)]
                        DebugLog.d("stream chunk failed at offset $offset (${e.message}); retry $failures in ${wait}ms")
                        if (e !is NetworkChanged) backoff(wait)
                        continue
                    }
                    currentCoroutineContext().ensureActive()
                    failures = 0

                    if (data.isEmpty()) {
                        consecutiveEmpty++
                        DebugLog.d("stream returned an empty chunk ($consecutiveEmpty), stopping")
                        if (consecutiveEmpty >= 2) error("Audio ended before its declared length")
                        continue
                    }
                    consecutiveEmpty = 0
                    appendChunk(data)

                    // With a declared length that is the end; a short range before
                    // it is a connection that gave up early, not the end of the file.
                    if (declaredLength != null) {
                        if (offset >= declaredLength) break
                    } else if (data.size < want) break
                    check(offset <= MAX_BYTES) { "Audio exceeds the download size limit" }
                }

                file?.let { fflush(it); fclose(it) }
                file = null

                if (!readyFired) {
                    currentCoroutineContext().ensureActive()
                    done.onResult(null, "Download returned no bytes")
                    return@launch
                }

                currentCoroutineContext().ensureActive()
                check(declaredLength == null || offset == declaredLength) { "Incomplete audio download" }
                NSMutableData().writeToFile("$path.complete", atomically = true)
                DebugLog.d("stream complete: $path ($offset bytes)")
                currentCoroutineContext().ensureActive()
                done.onResult(path, null)
            } catch (e: CancellationException) {
                // A cancelled row must not leave a partial file that could be
                // mistaken for a completed download or resumed by the player.
                tmpPath?.let { path ->
                    listOf(
                        path, "$path.len", "$path.grow", "$path.complete", "$path.failed",
                        "$path.rendition-changed",
                    ).forEach {
                        NSFileManager.defaultManager.removeItemAtPath(it, null)
                    }
                }
                done.onResult(null, "Download cancelled")
            } catch (e: Throwable) {
                currentCoroutineContext().ensureActive()
                DebugLog.e("stream failed", e)
                // `.failed` before `.complete`: the reader stops waiting either way,
                // but a failed file ends in an error the player can recover from
                // rather than a short track that looks like it finished.
                tmpPath?.let {
                    if (e is RenditionChangedException) {
                        NSMutableData().writeToFile("$it.rendition-changed", atomically = true)
                    }
                    NSMutableData().writeToFile("$it.failed", atomically = true)
                    NSMutableData().writeToFile("$it.complete", atomically = true)
                }
                // A refusal and a transport failure call for opposite responses
                // at the call site: one means "this URL is dead, go and get another",
                // the other means "that attempt failed, here is the same URL to try
                // with better networking". Tagging it here, rather than leaving the
                // host to read the message, is the point of [isRefusal].
                val code = httpCodeOf(e)
                val detail = when (e) {
                    is InvalidFirstMediaRangeException -> "$INVALID_FIRST_RANGE_PREFIX${e.message ?: "media rejected"}"
                    is RenditionChangedException -> "$RENDITION_CHANGED_PREFIX${e.message ?: "rendition changed"}"
                    else -> e.message ?: e.toString()
                }
                done.onResult(
                    null,
                    when {
                        e is RenditionChangedException -> detail
                        code != null && code in REFUSAL_CODES -> "$REFUSED_PREFIX$code $detail"
                        else -> detail
                    },
                )
            } finally {
                file?.let { fclose(it) }
            }
        }
        if (downloadId != null) {
            jobsLock.lock()
            downloadJobs[downloadId] = job
            jobsLock.unlock()
            job.invokeOnCompletion {
                jobsLock.lock()
                if (downloadJobs[downloadId] === job) downloadJobs.remove(downloadId)
                jobsLock.unlock()
            }
        }
        job.start()
    }

    /** Re-resolve with the original playback policy; never resume on an over-budget rendition. */
    internal suspend fun resolveRemint(
        videoId: String,
        maxKbps: Int,
        codecPreference: YtmCodecPreference,
    ): StreamResolver.ResolvedStream? {
        val fresh = StreamResolver.resolve(videoId, maxKbps, codecPreference) ?: return null
        val withinBudget = maxKbps == Int.MAX_VALUE || (fresh.kbps > 0 && fresh.kbps <= maxKbps)
        return fresh.takeIf { withinBudget }
    }

    /** Same itag and same byte length: a byte offset in one is valid in the other. */
    private fun sameRendition(old: String, new: String): Boolean =
        canResumeAtOffset(old, new)

    internal fun canResumeAtOffset(old: String, new: String): Boolean {
        val oldLen = PlayerClient.lengthFromUrl(old) ?: return false
        return oldLen == PlayerClient.lengthFromUrl(new) && itagOf(old) != null && itagOf(old) == itagOf(new)
    }

    internal fun itagOf(url: String): String? =
        Regex("[?&]itag=(\\d+)").find(url)?.groupValues?.get(1)

    internal fun profileOf(url: String): String =
        UpstreamPlaybackExtractor.issuedProfile(url) ?: PlayerClient.forStreamUrl(url).clientName

    internal fun fullGetFallbackEligible(url: String, offset: Long): Boolean =
        offset > 0L && url.contains("googlevideo.com")

    /**
     * Validates the headers of the non-ranged fallback GET. A plain GET should
     * answer 200 (or a 206 whose range starts at zero); either way it must be
     * media the engine can decode, must not be longer than the size limit, and
     * must not disagree with the length the URL declared.
     */
    internal fun validateFullGetResponse(
        status: Int,
        contentType: String?,
        contentRange: String?,
        contentLength: Long?,
        knownLength: Long?,
    ): Long? {
        if (status != 200 && status != 206) throw HttpStatusException(status)
        if (ProbeResult(status, contentType, true).classify() != ProbeVerdict.OK) {
            error("Full audio response was not media")
        }
        var total = contentLength?.takeIf { it > 0 }
        if (status == 206) {
            val range = contentRange?.trim()?.let { Regex("bytes (\\d+)-(\\d+)/(\\d+)").matchEntire(it) }
                ?: error("Missing full audio range identity")
            check(range.groupValues[1].toLong() == 0L) { "Full audio response did not start at zero" }
            val rangeTotal = range.groupValues[3].toLong()
            check(total == null || total == rangeTotal) { "Full audio length disagreed with its range" }
            total = rangeTotal
        }
        check(total == null || total <= MAX_BYTES) { "Audio exceeds the download size limit" }
        check(knownLength == null || total == null || total == knownLength) { "Audio length changed" }
        return total ?: knownLength
    }

    /**
     * Streams a plain GET from byte zero, discarding the [skipBytes] already on
     * disk and appending the rest through [append]. googlevideo binds a URL's
     * ranged reads to its client profile; a full GET is sometimes still served
     * when continuation ranges are refused.
     */
    private suspend fun fetchFullBody(
        url: String,
        headers: Map<String, String>,
        skipBytes: Long,
        knownLength: Long?,
        append: suspend (ByteArray) -> Unit,
    ): Long? {
        var total: Long? = null
        ProxyHttpClients.clientFor(url).prepareGet(url) {
            headers.forEach { (key, value) -> header(key, value) }
            timeout {
                requestTimeoutMillis = 15 * 60_000
                connectTimeoutMillis = 20_000
                socketTimeoutMillis = 30_000
            }
        }.execute { response ->
            val status = response.status.value
            val contentType = response.headers[HttpHeaders.ContentType]
            val contentRange = response.headers[HttpHeaders.ContentRange]
            val contentLength = response.headers[HttpHeaders.ContentLength]?.toLongOrNull()
            total = validateFullGetResponse(status, contentType, contentRange, contentLength, knownLength)
            val channel = response.bodyAsChannel()
            val buffer = ByteArray(64 * 1024)
            var remainingSkip = skipBytes
            var received = 0L
            while (true) {
                currentCoroutineContext().ensureActive()
                val read = channel.readAvailable(buffer, 0, buffer.size)
                if (read < 0) break
                if (read == 0) continue
                received += read
                check(received <= MAX_BYTES) { "Audio exceeds the download size limit" }
                if (remainingSkip > 0) {
                    if (read.toLong() <= remainingSkip) {
                        remainingSkip -= read
                        continue
                    }
                    val start = remainingSkip.toInt()
                    remainingSkip = 0
                    append(buffer.copyOfRange(start, read))
                } else {
                    append(if (read == buffer.size) buffer.copyOf() else buffer.copyOf(read))
                }
            }
            check(remainingSkip == 0L) { "Full audio response ended before the resume offset" }
            total?.let { expected -> check(received == expected) { "Full audio response ended early" } }
        }
        return total
    }

    @OptIn(ExperimentalForeignApi::class)
    private fun writeLengthFile(path: String, length: Long?) {
        val lenPath = "$path.len"
        if (length == null) {
            NSFileManager.defaultManager.removeItemAtPath(lenPath, null)
            return
        }
        val digits = length.toString().encodeToByteArray()
        val lenFile = fopen(lenPath, "wb") ?: return
        digits.usePinned { pinned ->
            fwrite(
                pinned.addressOf(0),
                1.convert(),
                digits.size.convert(),
                lenFile,
            )
        }
        fclose(lenFile)
    }

    private class RenditionChangedException : Exception("rendition changed")

    /** The status code out of [Http]'s refusal message, if it was a refusal. */
    private fun httpCodeOf(e: Throwable): Int? =
        e.message?.let { message ->
            Regex("HTTP (\\d{3})").find(message)?.groupValues?.get(1)?.toIntOrNull()
        }


    /**
     * Whether a [DownloadCallback] message means the server *refused* the range,
     * rather than the attempt failing for some other reason.
     *
     * Asked by the host rather than answered by pattern-matching the message over
     * there: the tag and the question belong to whoever produces the message, so
     * the two cannot drift.
     */
    fun isRefusal(message: String?): Boolean = message?.startsWith(REFUSED_PREFIX) == true

    fun isInvalidFirstRange(message: String?): Boolean = message?.startsWith(INVALID_FIRST_RANGE_PREFIX) == true

    /** The bridge needs the host to fetch a fresh file and restart at its position. */
    fun isRenditionChanged(message: String?): Boolean = message?.startsWith(RENDITION_CHANGED_PREFIX) == true

    /** The status code a refusal carried, when [isRefusal]. */
    fun refusalCode(message: String?): Int? =
        if (message == null || !isRefusal(message)) null
        else message.removePrefix(REFUSED_PREFIX).takeWhile { it.isDigit() }.toIntOrNull()

    private const val REFUSED_PREFIX = "refused: "
    private const val INVALID_FIRST_RANGE_PREFIX = "invalid first range: "
    private const val RENDITION_CHANGED_PREFIX = "rendition changed: "
    private val REFUSAL_CODES = setOf(403, 404, 410)


    /** A ceiling so a URL that never stops returning data cannot fill the disk. */
    private const val MAX_BYTES = 200L * 1024 * 1024

    /** The opening range: enough for the container header and the first frames. */
    private const val FIRST_RANGE_BYTES = 128L * 1024

    /** Per range. A full range is a megabyte; one that takes this long is stuck. */
    private const val CHUNK_TIMEOUT_MS = 15_000L

    /** Roughly 45 s of trying, inside the reader's two-minute patience. */
    private const val MAX_TRANSPORT_RETRIES = 8
    private val BACKOFF_MS = longArrayOf(250, 500, 1_000, 2_000, 4_000, 8_000, 8_000, 8_000)

    /** Fresh URLs one track may ask for mid-stream before giving up. */
    private const val MAX_REMINTS = 2
}
