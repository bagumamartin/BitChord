package com.music.bitchord.data.lyrics

import com.music.bitchord.data.DebugLog
import kotlin.concurrent.atomics.AtomicReference
import kotlin.concurrent.atomics.ExperimentalAtomicApi
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Where the player gets its lyrics. Every enabled source is asked at the same
 * time; answers follow [order] rather than whichever request happens to finish
 * first. When a YouTube video id is available, exact-video sources are considered
 * first and supply the reference text for any title-matched timing upgrade.
 *
 * ## Matching on the recording
 *
 * Everything above matches a *name*, and a name is ambiguous in a way that
 * matters: a single and its album cut share a title, an artist and very nearly a
 * length, and routinely differ in the words. An ISRC names one recording and
 * settles it. Two sources accept one — [BiniLyrics] and [LyricsPlus] — and
 * [BiniLyrics] is also the one that hands them out, reporting the ISRC of
 * whatever its own search matched.
 *
 * So the recording is settled *before* anybody is asked for words: one small
 * search against [BiniLyrics], whose answer is a name every other source can
 * use. It costs a round trip at the head of the lookup, which is why it is
 * capped at [IDENTIFY_TIMEOUT_MS] and why its result is kept against the video
 * id — a track asked about twice pays for this once. A downloaded or local file
 * can skip it entirely: its own tags name the recording, which is what the
 * `isrc` parameter is for.
 *
 * If the playing item has a YouTube video id, sources keyed to that exact video
 * are considered before title-matched catalogs. Another provider's timing is
 * borrowed only when its words substantially agree with the exact-video text,
 * so a nearby version cannot displace the actual recording's lyrics.
 *
 * Only run when the user has [LyricsSource.BINI_LYRICS] enabled. It is a request
 * to a third party like any other, and a source somebody has turned off is a
 * source this app does not contact — not even for something it would only use to
 * help the sources they left on.
 *
 * ## Ordering inside the race
 *
 * A word-timed answer wins within its identity tier. Exact-video line timing is
 * kept as a fallback while catalog word timing is considered, and any catalog
 * timing is used only when its words agree with the exact-video lyric text.
 */
object LyricsRepository {

    /** Lyrics, and which source they turned out to come from. */
    data class Result(val source: LyricsSource, val lines: List<LyricLineDto>)

    /**
     * How much timing a lyric document already carries, ordered from least
     * processing needed (complete syllable/word sync) down to plain text.
     */
    internal enum class TimingTier(val rank: Int) {
        PLAIN(0),
        LINE_SYNC(1),
        PARTIAL_WORD_SYNC(2),
        COMPLETE_WORD_SYNC(3),
    }

    internal data class TimingProfile(
        val tier: TimingTier,
        val wordCoverage: Double,
        val timedLineCoverage: Double,
    ) : Comparable<TimingProfile> {
        override fun compareTo(other: TimingProfile): Int {
            val tierDiff = tier.rank.compareTo(other.tier.rank)
            if (tierDiff != 0) return tierDiff
            val wordDiff = wordCoverage.compareTo(other.wordCoverage)
            if (wordDiff != 0) return wordDiff
            return timedLineCoverage.compareTo(other.timedLineCoverage)
        }
    }

    private const val COMPLETE_WORD_SYNC_THRESHOLD = 0.85

    /**
     * Classifies how completely timed a lyric document is so we prefer
     * already-processed word/syllable-synced scripts over partially timed or
     * unprocessed ones, avoiding wasted on-device alignment.
     */
    internal fun timingProfile(lines: List<LyricLineDto>): TimingProfile {
        val sung = lines.filter { !it.isGap && it.text.isNotBlank() }
        if (sung.isEmpty()) return TimingProfile(TimingTier.PLAIN, 0.0, 0.0)
        val multiWord = sung.filter(::isMultiWordLine)
        val wordSyncedCount = if (multiWord.isNotEmpty()) {
            multiWord.count { it.isWordSynced }
        } else {
            sung.count { it.isWordSynced }
        }
        val denom = if (multiWord.isNotEmpty()) multiWord.size else sung.size
        val wordCoverage = wordSyncedCount.toDouble() / denom.toDouble()
        val timedLines = sung.count(::hasAnyTiming)
        val timedLineCoverage = timedLines.toDouble() / sung.size.toDouble()
        val tier = when {
            wordSyncedCount > 0 && wordCoverage >= COMPLETE_WORD_SYNC_THRESHOLD -> TimingTier.COMPLETE_WORD_SYNC
            sung.any { it.isWordSynced } -> TimingTier.PARTIAL_WORD_SYNC
            timedLines > 0 -> TimingTier.LINE_SYNC
            else -> TimingTier.PLAIN
        }
        return TimingProfile(tier, wordCoverage, timedLineCoverage)
    }

    private fun isMultiWordLine(line: LyricLineDto): Boolean {
        val tokens = line.text.trim().split(Regex("\\s+")).count { it.isNotEmpty() }
        if (tokens >= 2) return true
        // CJK and Thai lines have no spaces between words.
        var unspaced = 0
        for (ch in line.text) {
            val code = ch.code
            if (code in 0x3040..0x30FF || code in 0x3400..0x9FFF || code in 0xAC00..0xD7AF || code in 0x0E00..0x0E7F) {
                unspaced++
                if (unspaced >= 2) return true
            }
        }
        return false
    }

    /**
     * [sources] is the listener's pick from Settings; anything not in it is not
     * contacted at all. An empty set means no lyrics, which is the same answer as
     * switching the feature off. [order] is tried first-to-last; a source missing
     * from it (an upgrade that added one after the order was last saved) falls in
     * after everything named, in [LyricsSource]'s own order.
     *
     * [prioritizeSyllableSync] decides what happens once *something* has come
     * back: off, the first source's answer is taken as-is, word-synced or not. On,
     * complete word/syllable sync wins immediately; partial word sync and line
     * sync are ranked by coverage so we pick the script requiring the least
     * local reprocessing while keeping exact-video text agreement intact.
     *
     * [fetchAllSources] queries every enabled source concurrently (used by the
     * manual provider picker). When false (default automatic playback), catalog
     * providers are queried in small staged waves and later waves are skipped
     * once a complete word-synced (or accepted) match is found.
     */
    suspend fun lyrics(
        videoId: String,
        title: String,
        artist: String,
        durationMs: Long,
        album: String? = null,
        sources: Set<LyricsSource> = LyricsSource.entries.toSet(),
        order: List<LyricsSource> = LyricsSource.entries,
        prioritizeSyllableSync: Boolean = true,
        isrc: String? = null,
        fetchAllSources: Boolean = false,
        metered: Boolean = false,
        /** Called from the provider job itself, including for lazily-started ones. */
        onSourceStarted: (suspend (LyricsSource) -> Unit)? = null,
        /**
         * Reports a completed provider attempt. A null result is a genuine miss; a
         * cancelled race loser is deliberately not reported as one.
         */
        onSourceResult: (suspend (LyricsSource, Result?) -> Unit)? = null,
        /** Lets callers turn a cancelled race loser back into "not fetched". */
        onSourceCancelled: (suspend (LyricsSource) -> Unit)? = null,
        /** A provider-wide refusal is not a per-track miss. */
        onSourceBlocked: (suspend (LyricsSource) -> Unit)? = null,
    ): Result? = lyrics(
        videoId = videoId,
        title = title,
        artist = artist,
        durationMs = durationMs,
        album = album,
        sources = sources,
        order = order,
        prioritizeSyllableSync = prioritizeSyllableSync,
        isrc = isrc,
        fetchAllSources = fetchAllSources,
        metered = metered,
        onSourceStarted = onSourceStarted,
        onSourceResult = onSourceResult,
        onSourceCancelled = onSourceCancelled,
        onSourceBlocked = onSourceBlocked,
        fetcher = null,
    )

    /** Internal fixture seam for race-policy tests; production passes null. */
    internal suspend fun lyrics(
        videoId: String,
        title: String,
        artist: String,
        durationMs: Long,
        album: String? = null,
        sources: Set<LyricsSource> = LyricsSource.entries.toSet(),
        order: List<LyricsSource> = LyricsSource.entries,
        prioritizeSyllableSync: Boolean = true,
        isrc: String? = null,
        fetchAllSources: Boolean = false,
        metered: Boolean = false,
        onSourceStarted: (suspend (LyricsSource) -> Unit)? = null,
        onSourceResult: (suspend (LyricsSource, Result?) -> Unit)? = null,
        onSourceCancelled: (suspend (LyricsSource) -> Unit)? = null,
        onSourceBlocked: (suspend (LyricsSource) -> Unit)? = null,
        fetcher: (suspend (LyricsSource) -> List<LyricLineDto>?)?,
    ): Result? = coroutineScope {
        val configuredSequence = order.filter { it in sources } +
            LyricsSource.entries.filter { it in sources && it !in order }
        val sequence = identityAwareOrder(configuredSequence, videoId)

        // Every source but [SimpMusicLyrics] is asked for a name, and YouTube's is
        // not the name anyone catalogued. Cleaned once, here, rather than by
        // whichever source thought to do it for itself — which is how the answer
        // ended up depending on which provider happened to be enabled.
        val searchTitle = title.forLyricsSearch(artist)
        val searchArtist = artist.artistForLyricsSearch()

        // Settled before anyone is asked for words, so every source that can name
        // the recording does. What the caller knows beats what we worked out last
        // time, and both beat asking again.
        val known = isrc?.takeIf { it.isNotBlank() } ?: isrcs[videoId]
        val hit = if (known == null) {
            identify(videoId, searchTitle, searchArtist, durationMs, album, sequence)
        } else {
            null
        }
        val recording = known ?: hit?.isrc?.takeIf { it.isNotBlank() }
        if (recording != null) {
            DebugLog.d("lyrics: recording is $recording")
        }

        fun launchWave(wave: List<LyricsSource>): List<Pair<LyricsSource, Deferred<Result?>>> =
            wave.map { source ->
                source to async(if (fetcher != null) kotlin.coroutines.EmptyCoroutineContext else Dispatchers.Default) {
                    onSourceStarted?.invoke(source)
                    try {
                        val fetched = if (fetcher != null) {
                            fetcher(source)
                        } else {
                            fetch(
                                source, videoId, searchTitle, searchArtist, durationMs, album,
                                recording, hit,
                            )
                        }
                        val found = fetched?.let { rawLines ->
                            val lines = LyricsMatching.normalize(rawLines.withBackgroundVocals())
                            lines.takeIf { LyricsMatching.hasPlausibleDuration(it, durationMs) }
                                ?.let { Result(source, it) }
                                ?: run {
                                    DebugLog.d("${source.name} returned an implausible lyric timeline; ignoring it")
                                    null
                                }
                        }
                        onSourceResult?.invoke(source, found)
                        found
                    } catch (cancelled: CancellationException) {
                        onSourceCancelled?.invoke(source)
                        throw cancelled
                    } catch (blocked: SimpMusicBlockedException) {
                        DebugLog.d("${source.name} is blocked for third-party apps")
                        onSourceBlocked?.invoke(source)
                        null
                    } catch (e: Exception) {
                        DebugLog.d("${source.name} failed: ${e.message}")
                        onSourceResult?.invoke(source, null)
                        null
                    }
                }
            }

        // Partition sources into staged waves so normal playback never blasts
        // all 17 providers simultaneously when the first 2–4 already return
        // complete word/syllable-synced lyrics.
        val waves: List<List<LyricsSource>> = if (fetchAllSources) {
            listOf(sequence)
        } else {
            val exact = sequence.filter { it in VIDEO_ID_SOURCES }
            val catalog = sequence.filterNot { it in VIDEO_ID_SOURCES }
            val firstCatalogBatch = if (metered) 2 else 3
            val laterBatch = if (metered) 2 else 4
            val built = mutableListOf<List<LyricsSource>>()
            val firstWave = exact + catalog.take(firstCatalogBatch)
            if (firstWave.isNotEmpty()) built.add(firstWave)
            val rest = catalog.drop(firstCatalogBatch)
            if (rest.isNotEmpty()) built.addAll(rest.chunked(laterBatch))
            built
        }

        var exactVideoBest: Pair<Result, TimingProfile>? = null
        var exactVideoLineSynced: Pair<Result, TimingProfile>? = null
        var exactVideoUnsynced: Result? = null
        var bestCatalog: Pair<Result, TimingProfile>? = null
        var catalogTimedFallback: Pair<Result, TimingProfile>? = null
        var catalogUnsyncedFallback: Result? = null

        for ((waveIndex, wave) in waves.withIndex()) {
            val racing = launchWave(wave)
            try {
                if (!prioritizeSyllableSync && !fetchAllSources) {
                    for ((_, job) in racing) {
                        val found = job.awaitResult() ?: continue
                        return@coroutineScope found
                    }
                    continue
                }

                // Cap wait on non-final waves (and on follow-up waves once a
                // line-synced fallback is already in hand) so a single slow or
                // hung provider in Wave 1 cannot stall lyrics display.
                val hasFallback = exactVideoBest != null || bestCatalog != null
                    || exactVideoLineSynced != null || catalogTimedFallback != null
                val waveTimeoutMs: Long? = when {
                    fetchAllSources -> null
                    waveIndex == waves.lastIndex && !hasFallback -> null
                    hasFallback -> 2_500L
                    else -> 3_500L
                }

                val collectWave: suspend () -> Result? = {
                    val exactJobs = racing.filter { (source, _) -> source in VIDEO_ID_SOURCES }
                    val catalogJobs = racing.filterNot { (source, _) -> source in VIDEO_ID_SOURCES }
                    var immediate: Result? = null

                    for ((_, job) in exactJobs) {
                        val found = job.awaitResult() ?: continue
                        val profile = timingProfile(found.lines)
                        if (profile.tier == TimingTier.COMPLETE_WORD_SYNC) {
                            if (exactVideoBest == null || profile > exactVideoBest!!.second) {
                                exactVideoBest = found to profile
                            }
                            if (!fetchAllSources) {
                                immediate = found
                                break
                            }
                        } else if (profile.tier == TimingTier.PARTIAL_WORD_SYNC) {
                            if (exactVideoBest == null || profile > exactVideoBest!!.second) {
                                exactVideoBest = found to profile
                            }
                        } else if (profile.tier == TimingTier.LINE_SYNC) {
                            if (exactVideoLineSynced == null || profile > exactVideoLineSynced!!.second) {
                                exactVideoLineSynced = found to profile
                            }
                        } else if (exactVideoUnsynced == null) {
                            exactVideoUnsynced = found
                        }
                    }

                    if (immediate == null) {
                        // Keep exact-video text as the reference while checking catalog
                        // candidates for higher timing completeness.
                        val exactText = exactVideoBest?.first ?: exactVideoUnsynced ?: exactVideoLineSynced?.first
                        for ((_, job) in catalogJobs) {
                            val found = job.awaitResult() ?: continue
                            val profile = timingProfile(found.lines)
                            val agrees = exactText == null || LyricsMatching.documentsAgree(exactText.lines, found.lines)
                            if (profile.tier == TimingTier.COMPLETE_WORD_SYNC) {
                                if (!agrees) {
                                    DebugLog.d("ignoring title-matched timed lyrics: words disagree with exact-video lyrics")
                                    continue
                                }
                                if (bestCatalog == null || profile > bestCatalog!!.second) {
                                    bestCatalog = found to profile
                                }
                                if (!fetchAllSources) {
                                    immediate = found
                                    break
                                }
                            } else if (profile.tier == TimingTier.PARTIAL_WORD_SYNC) {
                                if (!agrees) {
                                    DebugLog.d("ignoring title-matched partial word lyrics: words disagree with exact-video lyrics")
                                    continue
                                }
                                if (bestCatalog == null || profile > bestCatalog!!.second) {
                                    bestCatalog = found to profile
                                }
                            } else if (profile.tier == TimingTier.LINE_SYNC) {
                                if (agrees && (catalogTimedFallback == null || profile > catalogTimedFallback!!.second)) {
                                    catalogTimedFallback = found to profile
                                }
                            } else if (catalogUnsyncedFallback == null) {
                                catalogUnsyncedFallback = found
                            }
                        }
                    }
                    immediate
                }

                val winner = if (waveTimeoutMs != null) {
                    withTimeoutOrNull(waveTimeoutMs) { collectWave() }
                } else {
                    collectWave()
                }
                if (winner != null) {
                    return@coroutineScope winner
                }
            } finally {
                // Cancel any unfinished jobs in this wave before returning or
                // advancing so stale network work stops immediately.
                racing.forEach { it.second.cancel() }
            }

            if (fetchAllSources) break

            // On metered/cellular connections, stop after we already have a
            // solid timed fallback (partial word sync or whole-line sync). On
            // Wi-Fi, allow at most one follow-up wave once a timed fallback is
            // already in hand so songs without syllable sync show promptly.
            val hasTimedFallback = exactVideoBest != null || bestCatalog != null
                || exactVideoLineSynced != null || catalogTimedFallback != null
            if (hasTimedFallback && (metered || waveIndex >= 1)) {
                break
            }
        }

        // Choose the candidate requiring the least local reprocessing while
        // respecting exact-video identity and preferring whole lines over
        // chopped video captions.
        val bestWord = when {
            exactVideoBest != null && bestCatalog != null ->
                if (bestCatalog!!.second > exactVideoBest!!.second) bestCatalog!!.first else exactVideoBest!!.first
            else -> exactVideoBest?.first ?: bestCatalog?.first
        }
        if (bestWord != null) return@coroutineScope bestWord

        val whole = catalogTimedFallback?.first
        val scraps = exactVideoLineSynced?.first
        if (whole != null && scraps != null && LyricsMatching.isChopped(scraps.lines, beside = whole.lines)) {
            DebugLog.d("${scraps.source.name} is chopped into captions; using ${whole.source.name}")
            return@coroutineScope whole
        }

        scraps ?: whole ?: exactVideoUnsynced ?: catalogUnsyncedFallback
    }

    private suspend fun fetch(
        source: LyricsSource,
        videoId: String,
        title: String,
        artist: String,
        durationMs: Long,
        album: String?,
        isrc: String?,
        /** What [identify] already found, where it ran; saves a second search. */
        hit: BiniLyrics.Hit?,
    ): List<LyricLineDto>? = when (source) {
        LyricsSource.BETTER_LYRICS -> BetterLyrics.lyrics(title, artist, durationMs, album)
        LyricsSource.BETTER_LYRICS_PORTATO -> BetterLyrics.portato(title, artist, durationMs, album)
        LyricsSource.LYRICS_PLUS -> LyricsPlus.lyrics(title, artist, durationMs, album, isrc)
        LyricsSource.LRC_RED -> LrcRed.lyrics(title, artist, durationMs, isrc ?: hit?.isrc)
        LyricsSource.BINI_LYRICS ->
            (hit?.let { BiniLyrics.lyricsFor(it) }
                ?: BiniLyrics.lyrics(title, artist, durationMs, album, isrc))
                ?.also { remember(videoId, it.isrc) }
                ?.lines
        LyricsSource.SIMP_MUSIC -> SimpMusicLyrics.lyrics(videoId, durationMs)
        LyricsSource.YOUTUBE_MUSIC_TIMED -> YouTubeMusicTimedLyrics.lyrics(videoId)
        LyricsSource.YOUTUBE_TRANSCRIPT -> YouTubeTranscriptLyrics.lyrics(videoId)
        LyricsSource.YOUTUBE_MUSIC -> YouTubeMusicLyrics.lyrics(videoId)
        LyricsSource.LRCLIB -> LrcLib.lyrics(title, artist, durationMs)
        LyricsSource.MUSIXMATCH -> Musixmatch.lyrics(title, artist, durationMs)
        LyricsSource.PAXSENIX -> PaxSenix.lyrics(title, artist, durationMs, album)
        LyricsSource.PAXSENIX_SPOTIFY -> PaxSenix.spotifyLyrics(title, artist, durationMs)
        LyricsSource.PAXSENIX_MUSIXMATCH -> PaxSenix.musixmatchLyrics(title, artist, durationMs)
        LyricsSource.SPICY_LYRICS -> SpicyLyrics.lyrics(title, artist, durationMs, isrc ?: hit?.isrc)
        LyricsSource.KUGOU -> KuGou.lyrics(title, artist, durationMs, album)
        LyricsSource.UNISON -> Unison.lyrics(title, artist, durationMs, album)
        // No album and no duration: it matches on a name and does its own
        // paging, and sending a length it cannot use only narrows the results.
        LyricsSource.MEGALOBIZ -> Megalobiz.lyrics(title, artist)
        LyricsSource.GENIUS -> Genius.lyrics(title, artist)
    }

    private suspend fun Deferred<Result?>.awaitResult(): Result? = try {
        await()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        null
    }

    private fun hasAnyTiming(line: LyricLineDto): Boolean =
        line.timeMs > 0L || line.words.any { it.startMs > 0L || it.endMs > 0L } ||
            line.background?.let(::hasAnyTiming) == true

    internal fun identityAwareOrder(sequence: List<LyricsSource>, videoId: String): List<LyricsSource> {
        if (!isVideoId(videoId)) return sequence
        return sequence.filter { it in VIDEO_ID_SOURCES } + sequence.filterNot { it in VIDEO_ID_SOURCES }
    }

    internal val VIDEO_ID_SOURCES = setOf(
        LyricsSource.SIMP_MUSIC,
        LyricsSource.YOUTUBE_MUSIC_TIMED,
        LyricsSource.YOUTUBE_TRANSCRIPT,
        LyricsSource.YOUTUBE_MUSIC,
    )

    /**
     * Whichever source won, its lines get the same last pass: the answering
     * vocal split off the lead so it can be drawn under it. Done here rather than
     * in each parser because most of them write it as a bracket and only
     * [TtmlLyrics] knows it structurally — [withBackgroundVocals] leaves that
     * one's own split alone.
     */
    /**
     * Longest the lookup will wait to find out which recording this is.
     *
     * Short on purpose. Knowing the recording makes every match better, but not
     * knowing it only puts things back where they were a release ago, and a
     * lyrics panel sitting empty because one host is having a slow morning is a
     * worse failure than a fuzzy match.
     */
    private const val IDENTIFY_TIMEOUT_MS = 2_500L

    /**
     * The one request made before the race: which recording is this?
     *
     * Skipped entirely when the source that answers it is switched off, and given
     * up on rather than waited out — see [IDENTIFY_TIMEOUT_MS]. What it finds is
     * remembered, so a track pays for this once rather than once per lookup, and
     * the hit is handed back so [BiniLyrics] need not search twice.
     */
    private suspend fun identify(
        videoId: String,
        title: String,
        artist: String,
        durationMs: Long,
        album: String?,
        sequence: List<LyricsSource>,
    ): BiniLyrics.Hit? {
        if (LyricsSource.BINI_LYRICS !in sequence) return null
        if (!title.isUsableLyricsQuery()) return null
        val hit = withTimeoutOrNull(IDENTIFY_TIMEOUT_MS) {
            withContext(Dispatchers.Default) {
                try {
                    BiniLyrics.identify(title, artist, durationMs, album)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    null
                }
            }
        }
        if (hit == null) return null
        remember(videoId, hit.isrc)
        return hit
    }

    /** How many recordings to keep in hand; see [isrcs]. */
    private const val REMEMBERED = 100

    /**
     * The recording behind a video id, once something has worked it out.
     *
     * Bounded, least-recently-used, and in memory only. This is a shortcut, not a
     * store: losing it costs one fuzzy match, which is what every lookup did
     * before any of this, and keeping it on disk would mean keeping a wrong answer
     * on disk too.
     */
    private val isrcs = BoundedLru<String, String>(REMEMBERED)

    private fun remember(videoId: String, isrc: String?) {
        if (isrc.isNullOrBlank() || videoId.isEmpty()) return
        isrcs[videoId] = isrc
    }

    /** Visible for tests: what is remembered for [videoId], if anything. */
    internal fun rememberedIsrc(videoId: String): String? = isrcs[videoId]

    internal fun forget() = isrcs.clear()
}

/**
 * A small access-ordered map with a ceiling.
 *
 * A `LinkedHashMap` with access ordering is the obvious thing here, and it is
 * JVM-only — this has to build for Kotlin/Native too. Locking it is the other
 * option and is not worth it: every map this is used for is bounded at
 * [REMEMBERED] entries and written a handful of times per track, so replacing
 * the whole thing per mutation costs less than the contention a lock would, and
 * the same reasoning is already spelled out on `StreamResolver`'s own copy-on-
 * write map.
 *
 * Access-ordered rather than insertion-ordered because a track's ISRC is looked
 * up more than once — a repeat play, a pause, the read-ahead — and the entry
 * worth keeping is the one somebody is still using.
 */
@OptIn(ExperimentalAtomicApi::class)
internal class BoundedLru<K : Any, V : Any>(private val capacity: Int) {

    private val ref = AtomicReference<Map<K, V>>(emptyMap())

    operator fun get(key: K): V? {
        val current = ref.load()
        val found = current[key] ?: return null
        // Already at the most-recent end, which is most of the time: the common
        // case must not pay for a rewrite.
        if (current.keys.lastOrNull() == key) return found
        val next = LinkedHashMap(current)
        next.remove(key)
        next[key] = found
        ref.compareAndSet(current, next)
        return found
    }

    operator fun set(key: K, value: V) {
        while (true) {
            val current = ref.load()
            val next = LinkedHashMap(current)
            next.remove(key)
            next[key] = value
            while (next.size > capacity) {
                val coldest = next.keys.firstOrNull() ?: break
                next.remove(coldest)
            }
            if (ref.compareAndSet(current, next)) return
        }
    }

    fun clear() = ref.store(emptyMap())

    val size: Int get() = ref.load().size
}
