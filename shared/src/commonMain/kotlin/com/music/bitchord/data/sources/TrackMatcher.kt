package com.music.bitchord.data.sources

import com.music.bitchord.data.model.Song
import kotlin.math.abs

/**
 * Port of upstream `data/sources/TrackMatcher.kt` — decides whether one
 * catalogue's track is the same recording as another's, and what to ask that
 * catalogue for in the first place.
 *
 * Split out of [SourceResolver] because it is the only part of the source layer
 * that is a judgement rather than plumbing, and because both of its failure modes
 * are silent:
 *
 *  - **Too loose** and the wrong recording plays under the right title — a cover,
 *    a remix, an hour-long loop — with nothing on screen to say so.
 *  - **Too strict** and the source the user configured is quietly never used, which
 *    is what "Paniyon Sa (From "Satyamev Jayate")" by Atif Aslam did against a
 *    catalogue holding the same audio as "Paniyon Sa" by Atif Aslam, Tulsi Kumar.
 *
 * The way out of both is to be explicit about *what part of a title carries
 * identity*. Services disagree constantly about the packaging — the film a song is
 * from, the "Official Audio" tag, which of the credited singers make it into the
 * title — and agree about the recording underneath. So the title is taken apart
 * into three pieces:
 *
 *  - [TitleParts.words] — the title proper. Must agree exactly.
 *  - [TitleParts.versions] — the words that mean *a different take*: remix, live,
 *    acoustic. Must agree exactly, **in both directions**: "Song (Live)" is not
 *    "Song", and neither is the other way round.
 *  - [TitleParts.context] — everything else, thrown away with the brackets. Never
 *    a veto, only a tie-break, because one service writing the film name into the
 *    title is not a disagreement about the audio.
 *
 * Artist and duration are then checked against that.
 */
object TrackMatcher {

    /** The recording being looked for, as much of it as the queue knows. */
    data class Target(
        val title: String,
        val artist: String = "",
        /** Runtime in whole seconds; null when the queue row never carried one. */
        val durationSec: Int? = null,
        /** Release name, when the queue knows it. Used to separate catalogue collisions. */
        val album: String? = null,
        /** Explicit/clean edition, null when the originating catalogue did not say. */
        val isExplicit: Boolean? = null,
        /** Music-video timing includes visual intros/outros that catalogue audio omits. */
        val isVideo: Boolean = false,
    )

    fun targetOf(song: Song): Target = Target(
        title = song.title,
        artist = song.artist,
        durationSec = secondsOf(song.durationText),
        album = song.albumName,
        isExplicit = song.isExplicit,
        isVideo = song.isVideo,
    )

    // ── Asking ──────────────────────────────────────────────────────────────

    /**
     * What to put to a source's search box, best query first.
     *
     * The raw title is deliberately *not* one of them. A YouTube title carries the
     * packaging — `Paniyon Sa (From "Satyamev Jayate")` — and handing that verbatim
     * to a catalogue that lists the track as `Paniyon Sa` is asking it to match on
     * words it has never stored. Most search backends score that as a poor hit or
     * no hit at all, and the track was then written off as missing before any of
     * the matching below ever ran.
     *
     * Two queries, not one: the second drops the artist, for the catalogues that
     * credit a track to the composer or the film rather than the singer and would
     * otherwise score every result down.
     *
     * A title printed in two scripts (`又三郎 - Matasaburo`) also asks for each
     * half on its own, without the artist: a catalogue files the track under one
     * script or the other, and the two together match neither.
     */
    fun queries(target: Target): List<String> {
        val parts = parseTitle(target.title, target.artist)
        val title = searchable(parts.words, parts.versions)
        if (title.isBlank()) return emptyList()
        val artist = primaryArtist(target.artist)
        val out = if (artist.isBlank()) mutableListOf(title) else mutableListOf("$title $artist", title)
        parts.scriptHalves.forEach { half -> out += searchable(half, parts.versions) }
        return out.filter { it.isNotBlank() }.distinct()
    }

    /** The title with the packaging taken off, version markers kept. */
    internal fun searchableTitle(title: String, artist: String = ""): String =
        parseTitle(title, artist).let { searchable(it.words, it.versions) }

    private fun searchable(words: List<String>, versions: Set<String>): String =
        (words + versions).joinToString(" ")

    /** The first credited artist — who a catalogue is most likely to file the track under. */
    internal fun primaryArtist(artist: String): String =
        artist.lowercase().split(ARTIST_SEPARATORS).firstOrNull()?.trim().orEmpty()

    /** Whether both credits name at least one of the same artists. */
    internal fun sharesArtist(wanted: String, got: String): Boolean {
        val want = artistNames(wanted)
        val have = artistNames(got)
        return want.isNotEmpty() && have.isNotEmpty() &&
            want.any { w -> have.any { h -> sameArtist(w, h) } }
    }

    // ── Judging ─────────────────────────────────────────────────────────────

    /**
     * The best of [candidates] that is genuinely [target], or null if none is.
     *
     * Best, not first. A search for a track routinely answers with the single, the
     * album cut, a sped-up edit and a karaoke version, in whatever order the
     * backend felt like — and taking the first acceptable one means the ranking of
     * somebody else's search engine decides which copy plays. Scoring them all and
     * taking the top lets the runtime and the fuller artist credit break that tie
     * instead.
     */
    fun best(candidates: List<Song>, target: Target): Song? = ranked(candidates, target).firstOrNull()

    /**
     * The catalogue counterpart for a music-video upload the listener picked
     * deliberately — the player switching a video to its official audio.
     *
     * A different question from [best], and a different rule: the runtime is not
     * evidence here, because a video's timing is not the audio's. What has to
     * agree is the title core, the version markers, and the artist — and a
     * *different* artist rules it out, since a cover with the same title is the
     * thing this exists to avoid.
     */
    fun bestOfficialAudioForVideo(candidates: List<Song>, target: Target): Song? = candidates
        .filter { candidate -> sameOfficialTitleAndArtist(candidate, target) }
        // Duration only ranks here; it never decides. A video is routinely longer
        // than the audio it is showing.
        .sortedByDescending { candidate ->
            val wanted = target.durationSec
            val got = secondsOf(candidate.durationText)
            if (wanted == null || got == null) 0 else -abs(wanted - got)
        }
        .firstOrNull()

    /**
     * Official music videos that may show [target], likeliest first.
     *
     * Only candidates: the player compares the recordings before it shows one.
     * So the title need not be printed the same way — one may carry a subtitle
     * the other leaves out, or say "Album Version" — but it must be the same
     * artist, and never a take that says it is another one. Runtime orders and
     * does not refuse, since a video may open with a scene.
     */
    fun rankedOfficialVideos(candidates: List<Song>, target: Target): List<Song> {
        val wanted = parseTitle(target.title, target.artist)
        return candidates.mapNotNull { candidate ->
            val credit = creditOf(candidate)
            val got = parseTitle(candidate.title, credit)
            val exact = sameTitle(wanted, got)
            when {
                !sharesArtist(target.artist, credit) || !sameTake(wanted, got) -> null
                !exact && !oneTitleHoldsTheOther(wanted, got) -> null
                else -> candidate to (exact && wanted.versions == got.versions)
            }
        }.sortedWith(
            compareByDescending<Pair<Song, Boolean>> { it.second }
                .thenBy { (candidate, _) -> runtimeGap(candidate, target) },
        ).map { it.first }
    }

    /**
     * Uploads that say they are [target]'s official music video though YouTube
     * has not tied them to the artist, as with most labels outside its music
     * partners. Anyone can upload, so the row has to name the artist and the
     * whole title, and either say it is the official video or come from the
     * artist's own channel. The recordings are compared afterwards as well.
     */
    fun claimedOfficialVideos(candidates: List<Song>, target: Target): List<Song> {
        val wanted = parseTitle(target.title, target.artist)
        val title = wanted.words.filter { it !in JOINING_WORDS }
        val artists = artistNames(target.artist).filter { it.isNotEmpty() }
        if (title.isEmpty() || artists.isEmpty()) return emptyList()
        return candidates.mapNotNull { candidate ->
            val channel = creditOf(candidate)
            val own = sharesArtist(target.artist, channel)
            // Every word of the row, brackets and credits included.
            val words = candidate.title.lowercase().replace("&", " and ").split(ANY_BREAK)
                .map(::alnum).filter { it.isNotEmpty() && it !in JOINING_WORDS }
            val named = own || artists.any { runOf(words, it) }
            val claims = OFFICIAL_CLAIM.containsMatchIn(candidate.title)
            val got = parseTitle(candidate.title, target.artist)
            // An artist called like the song must be named beside it.
            val rest = if (own) words else words - artists.firstOrNull { runOf(words, it) }.orEmpty().toSet()
            val titled = runOf(rest, title) || sameTitle(wanted, got)
            if (named && titled && (claims || own) && sameTake(wanted, got)) candidate to own else null
        }.sortedByDescending { it.second }.map { it.first }
    }

    /** The channel or artist of a row, without the view count search adds. */
    private fun creditOf(candidate: Song): String = candidate.artist.substringBefore("•").trim()

    private fun runtimeGap(candidate: Song, target: Target): Int {
        val wanted = target.durationSec
        val got = secondsOf(candidate.durationText)
        return if (wanted == null || got == null) Int.MAX_VALUE else abs(wanted - got)
    }

    /** No marker on one side alone that names another take of the song. */
    private fun sameTake(wanted: TitleParts, got: TitleParts): Boolean =
        (wanted.versions - got.versions + (got.versions - wanted.versions)).all { it in SAME_TAKE_WORDS }

    /** One title is the other with a subtitle or a credit around it. */
    private fun oneTitleHoldsTheOther(wanted: TitleParts, got: TitleParts): Boolean {
        val a = wanted.words.filter { it !in JOINING_WORDS }
        val b = got.words.filter { it !in JOINING_WORDS }
        val shorter = if (a.size <= b.size) a else b
        if (shorter.joinToString("").length < 5) return false
        return runOf(a, b) || runOf(b, a)
    }

    private fun sameOfficialTitleAndArtist(candidate: Song, target: Target): Boolean {
        val wanted = parseTitle(target.title, target.artist)
        val got = parseTitle(candidate.title, candidate.artist)
        return sameTitle(wanted, got) &&
            wanted.versions == got.versions && sharesArtist(target.artist, candidate.artist)
    }

    /**
     * [candidates] that are genuinely [target], most confident first.
     *
     * Confidence orders what the caller is *given*; it does not decide what gets
     * spent. A catalogue may hold one recording and offer it at several qualities,
     * and that choice belongs to [SourceResolver], which knows what was asked for.
     */
    fun ranked(candidates: List<Song>, target: Target): List<Song> =
        candidates
            .mapNotNull { candidate -> score(candidate, target)?.let { candidate to it } }
            // A runtime-identical cover is only a last-resort explanation for
            // catalogues crediting the same master differently. If this search also
            // returned anything carrying the requested artist, the different-artist
            // rows have no reason to stay in contention. Apart from preventing
            // covers winning ties, this avoids opening their stream URLs while a
            // correct lossy result waits to be returned.
            .let { scored ->
                val credited = scored.filter { (_, score) ->
                    // Only a real credit match — the zero that "no credit stated"
                    // scores is not evidence of one.
                    score >= ARTIST_SHARED
                }
                credited.ifEmpty { scored }
            }
            .sortedByDescending { it.second }
            .map { it.first }

    /**
     * How confident this is the same recording, or null when it is not one.
     *
     * Null is the common answer and the safe one: it costs a source its turn, and
     * the next source — ultimately YouTube, which by definition has the track —
     * still plays what the user asked for.
     */
    fun score(candidate: Song, target: Target): Int? {
        val wanted = parseTitle(target.title, target.artist)
        val got = parseTitle(candidate.title, candidate.artist)
        if (!sameTitle(wanted, got)) return null
        // Direction matters both ways round: asking for the album cut must not land
        // on the live take, and asking for the live take must not land on the album
        // cut.
        if (wanted.versions != got.versions) return null

        val creditedArtist = artistScore(target.artist, candidate.artist)
        val duration = durationScore(
            wanted = target.durationSec,
            got = secondsOf(candidate.durationText),
            // A music video may carry a long visual intro or outro. That drift is
            // credible only when the catalogue row names the same artist; duration
            // must never make an unrelated artist into the song. YouTube does not
            // reliably label official music videos as video rows — square release
            // artwork is common — so the flag cannot be the only way through the
            // wider window. An exact title/version plus a shared artist is strong
            // enough; a different artist still gets the ordinary 30-second ceiling.
            allowVideoDrift = creditedArtist != null,
        ) ?: return null
        val artist = creditedArtist
            // The credits don't merely differ in spelling, they name different
            // people — and sometimes that is because they are describing the same
            // recording from different ends of it. Film catalogues are full of this:
            // one files "Jhak Maar Ke" under Pritam, who *wrote* it, while every
            // store files it under Neeraj Shridhar, who *sang* it. Neither is wrong
            // and nothing in either credit hints at the other, so a matcher that
            // insists on an overlap refuses the correct track every time.
            //
            // What breaks the tie is length. Two recordings sharing an exact title
            // and agreeing on their runtime to the second are the same master; a
            // cover, a remix or a re-recording essentially never lands there. So an
            // exact runtime may stand in for a shared credit, and *only* an exact
            // one: with no runtime on either side there is nothing corroborating
            // anything and the strict refusal stands. The match still scores below
            // a genuine credit match, so it never wins where a properly-credited copy
            // exists. A music video's runtime includes visuals and therefore cannot
            // vouch for a row credited to completely different people.
            ?: CREDITS_DISAGREE.takeIf {
                !target.isVideo && withinSeconds(candidate, target, CREDIT_OVERRIDE_SEC)
            }
            ?: return null
        val explicit = explicitScore(target.isExplicit, candidate.isExplicit) ?: return null
        return BASE + artist + duration +
            albumScore(target.album, candidate.albumName) + explicit +
            contextScore(wanted, got)
    }

    /**
     * Whether otherwise-valid rows describe more than one release while the
     * requested track gives us no release with which to choose between them.
     *
     * JioSaavn has catalogue collisions where title and artist are identical but
     * the audio is not. Picking the runtime-nearest row is unsafe there: a
     * different recording can be only a second nearer than the wanted one. The
     * caller uses this as a conservative source miss and leaves the track on
     * YouTube instead of guessing.
     */
    fun hasConflictingAlbums(candidates: List<Song>, target: Target): Boolean {
        if (!target.album.isNullOrBlank()) return false
        val comparable = if (target.durationSec != null) {
            candidates.filter { withinSeconds(it, target, DURATION_LIMIT_SEC) }
        } else {
            candidates
        }
        // No catalogue audio is within the normal song window. This is the shape of
        // an unlabelled music video with a long visual intro/outro; release
        // disagreement cannot be resolved from that video runtime and must not veto
        // the search engine's top same-artist result.
        if (target.durationSec != null && comparable.isEmpty()) return false
        return comparable.mapNotNull { albumKey(it.albumName) }.distinct().size > 1
    }

    /**
     * Resolves a release collision only when one candidate is plainly more
     * specifically credited than every other close-duration candidate.
     *
     * A film's original release often names the complete vocal ensemble while
     * compilation rows reduce it to the lead singer or add composer/lyricist
     * credits. That is useful evidence, but not enough to guess on a tie: a unique,
     * fuller credit may win; otherwise the caller must keep its fallback.
     */
    fun uniquelyMostCreditedCloseMatch(candidates: List<Song>, target: Target): Song? {
        val close = candidates.filter { withinSeconds(it, target, DURATION_LIMIT_SEC) }
        if (close.size < 2) return null
        val ranked = close.map { it to artistNames(it.artist).size }
        val topCredits = ranked.maxOfOrNull { it.second } ?: return null
        // A single name cannot establish that a row is the canonical recording
        // rather than a compilation's abbreviated credit.
        if (topCredits < 2) return null
        val winners = ranked.filter { it.second == topCredits }.map { it.first }
        return winners.singleOrNull()
    }

    /**
     * Whether [candidate] states a runtime, and one within [seconds] of [target]'s.
     *
     * Both halves are requirements. A candidate that doesn't say how long it is
     * fails this — for the callers that ask, an unstated runtime is not a near
     * miss, it is a candidate that cannot be checked, and the whole reason to ask
     * is that the check is the last thing standing between a listener and the wrong
     * recording.
     */
    fun withinSeconds(candidate: Song, target: Target, seconds: Int): Boolean {
        val wanted = target.durationSec ?: return false
        val got = secondsOf(candidate.durationText) ?: return false
        return abs(wanted - got) <= seconds
    }

    /** For the callers that only want a yes or a no. */
    fun matches(candidate: Song, title: String, artist: String, durationSec: Int? = null): Boolean =
        score(candidate, Target(title, artist, durationSec)) != null

    // ── Title ───────────────────────────────────────────────────────────────

    /**
     * A title split into the part that is the recording's identity and the parts
     * that are the listing's.
     */
    internal data class TitleParts(
        /** The title proper, lowercased, one entry per word. */
        val words: List<String>,
        /** [words] with everything but letters and digits removed — what identity is compared on. */
        val core: String,
        /** Markers that mean a different take of the same song: `remix`, `live`, `acoustic`. */
        val versions: Set<String>,
        /** Words dropped with the packaging. A hint for scoring, never a veto. */
        val context: Set<String>,
        /**
         * The two halves of a title printed in two scripts — `又三郎 - Matasaburo` —
         * each as its own words. Empty for every other title.
         *
         * Japanese releases are routinely filed under one script in one catalogue
         * and the other script in the next, so either half alone is the title as
         * far as identity goes: it is searched for on its own and matched on its own.
         */
        val scriptHalves: List<List<String>> = emptyList(),
    ) {
        /** [core] and the core of each [scriptHalves] entry: any of them is this title. */
        val cores: Set<String>
            get() = setOf(core) + scriptHalves.map { coreOf(it) }
    }

    internal fun parseTitle(raw: String, artist: String = ""): TitleParts {
        // A plain set rather than a sorted one: upstream used `sortedSetOf` here,
        // which does not exist in common Kotlin. Nothing depended on the ordering —
        // versions are only ever compared with `==` against another set, and set
        // equality ignores order — and joining them into a search query would read
        // no better for being alphabetical.
        val versions = mutableSetOf<String>()
        val context = mutableSetOf<String>()
        var text = raw.lowercase().replace("&", " and ")

        // Bracketed asides, innermost first: `(From "Satyamev Jayate")`,
        // `[Official Audio]`, `(Live at Wembley)`.
        repeat(BRACKET_PASSES) {
            text = BRACKETED.replace(text) { match: MatchResult ->
                classify(match.groupValues[1], versions, context)
                " "
            }
        }
        // A dash separates both translations and distinct subtitles. Keep unknown
        // text in the title so "Suite - Dawn" cannot match "Suite - Dusk".
        val segments = text.split(DASH).map { it.trim() }.filter { it.isNotEmpty() }
        val titleSegments = if (segments.size > 1 && isArtistName(segments.first(), artist)) {
            segments.drop(1)
        } else segments
        val retained = titleSegments.filterIndexed { index, segment ->
            val tokens = segment.split(WORD_SPLIT).map(::alnum)
            when {
                index == 0 -> true
                tokens.any { it in VERSION_WORDS } -> {
                    classify(segment, versions, context)
                    false
                }
                else -> !isArtistName(segment, artist)
            }
        }
        text = retained.joinToString(" ")
        // Only offer standalone aliases for a genuine cross-script pair.
        val scriptHalves = retained.map(::wordsOf).takeIf { halves ->
            halves.size == 2 &&
                halves.none { half -> half.any { it in VERSION_WORDS } } &&
                halves.map { scriptOf(coreOf(it)) }.toSet() == setOf(Script.LATIN, Script.OTHER)
        }.orEmpty()

        // `feat.`, `ft.`, `with` tails, which are credits rather than identity.
        text = FEATURING.replace(text, " ")

        // Trailing labels an upload hangs on a title with no brackets to hold them:
        // `Song Official Video`, `Song Lyrics`.
        val trailing = TRAILING_NOISE
        while (true) {
            val words = text.trim().split(WORD_SPLIT).filter { it.isNotEmpty() }
            val last = words.lastOrNull()?.let(::alnum) ?: break
            if (words.size <= 1 || last !in trailing) break
            text = words.dropLast(1).joinToString(" ")
        }

        val words = wordsOf(text)

        return TitleParts(
            words = words,
            core = coreOf(words),
            versions = versions.toSet(),
            context = context,
            scriptHalves = scriptHalves,
        )
    }

    /** The title words of [text]: letters and digits only, packaging words dropped. */
    private fun wordsOf(text: String): List<String> = text.split(WORD_SPLIT)
        .map(::alnum)
        .filter { it.isNotEmpty() && it !in NOISE_WORDS }

    /** "Jack and Jill" and "Jack & Jill" are one title. */
    private fun coreOf(words: List<String>): String =
        words.filter { it !in JOINING_WORDS }.joinToString("")

    /** Whether two titles share a core — the whole title, or one script's half of it. */
    private fun sameTitle(wanted: TitleParts, got: TitleParts): Boolean {
        if (wanted.core.isEmpty() || got.core.isEmpty()) return false
        val theirs = got.cores
        return wanted.cores.any { it.isNotEmpty() && it in theirs }
    }

    /**
     * Sorts one aside into identity or packaging.
     *
     * A segment naming a take — `Remix`, `Live at Wembley`, `Slowed + Reverb` — is
     * identity and is kept. Everything else is packaging: the film, the label,
     * `Official Video`, the remaster note. The phrases in [NEUTRAL_SEGMENTS] are the
     * exceptions that read like takes and aren't: `Album Version` and `Radio Edit`
     * describe the ordinary release, and treating them as versions would stop a
     * source ever matching the plain listing of the same track.
     */
    private fun classify(segment: String, versions: MutableSet<String>, context: MutableSet<String>) {
        val words = segment.split(WORD_SPLIT)
            .map(::alnum)
            .filter { it.isNotEmpty() }
        if (words.isEmpty()) return
        if (words.joinToString("") in NEUTRAL_SEGMENTS) return
        val marks = words.filter { it in VERSION_WORDS }
        if (marks.isNotEmpty()) {
            versions += marks
            return
        }
        // The length gate is for Latin glue words; one kanji can be a whole word.
        context += words.filter { (it.length > 2 || scriptOf(it) == Script.OTHER) && it !in NOISE_WORDS }
    }

    /** Whether [text] is nothing but (part of) [artist] — the "Artist - Title" upload shape. */
    private fun isArtistName(text: String, artist: String): Boolean {
        if (artist.isBlank()) return false
        val words = text.split(WORD_SPLIT).map(::alnum).filter { it.isNotEmpty() }
        if (words.isEmpty()) return false
        val credited = artist.lowercase().split(WORD_SPLIT)
            .map(::alnum)
            .filter { it.isNotEmpty() }
            .toSet()
        return words.all { it in credited }
    }

    // ── Artist ──────────────────────────────────────────────────────────────

    /**
     * Points for the credit agreeing, or null when it disagrees.
     *
     * The disagreement that matters is a cover: same title, different singer. The
     * agreement that has to survive is a *partial* credit, because which of a
     * duet's singers reaches the title is a formatting choice — "Atif Aslam" and
     * "Atif Aslam, Tulsi Kumar" are one recording with two spellings of its credit,
     * and refusing that pairing is what kept a source out of the way of the very
     * tracks it held.
     *
     * A side with no credit at all scores zero rather than failing: there is
     * nothing to disagree with, and the title has already had to match exactly.
     */
    private fun artistScore(wanted: String, got: String): Int? {
        val want = artistNames(wanted)
        val have = artistNames(got)
        if (want.isEmpty() || have.isEmpty()) return 0
        // "ヨルシカ" and "Yorushika" are one artist that no letter-by-letter
        // comparison can see. A credit in one script against a credit in the other
        // is no evidence either way — the zero a missing credit scores, which is
        // exactly what the non-Latin side scored before its letters were kept.
        if (!sharesArtist(wanted, got)) return if (differentScripts(want, have)) 0 else null
        return if (want == have) ARTIST_EXACT else ARTIST_SHARED
    }

    /**
     * The credited artists, each as its own list of words.
     *
     * Words rather than one run-together string, so containment is checked on whole
     * names: "Queen" is inside "Queensrÿche" as text and is not one of its artists,
     * while "Atif Aslam" is genuinely one of "Atif Aslam, Tulsi Kumar". Single
     * letters go — an initialled "A. R. Rahman" and a plain "AR Rahman" are the same
     * person.
     */
    internal fun artistNames(value: String): Set<List<String>> = value
        .lowercase()
        .split(ARTIST_SEPARATORS)
        .map { name ->
            name.split(WORD_SPLIT)
                .map(::alnum)
                // Single letters go ("A. R. Rahman"), but not a one-character
                // name in a script whose characters are whole words.
                .filter { it.length > 1 || scriptOf(it) == Script.OTHER }
        }
        .filter { it.isNotEmpty() }
        .toSet()

    private fun sameArtist(a: List<String>, b: List<String>): Boolean =
        runOf(a, b) || runOf(b, a)

    /** Whether [outer] contains [inner] as a run of whole words. */
    private fun runOf(outer: List<String>, inner: List<String>): Boolean {
        if (inner.isEmpty() || inner.size > outer.size) return false
        return (0..outer.size - inner.size).any { at ->
            outer.subList(at, at + inner.size) == inner
        }
    }

    // ── Duration ────────────────────────────────────────────────────────────

    /**
     * Points for the runtimes agreeing, or null when they are too far apart to be
     * the same recording.
     *
     * The strongest signal available, and the one that catches what titles cannot:
     * the ten-minute loop, the album-side upload, the snippet. Only consulted when
     * both sides state a runtime.
     */
    private fun durationScore(wanted: Int?, got: Int?, allowVideoDrift: Boolean = false): Int? {
        if (wanted == null || got == null) return 0
        val drift = abs(wanted - got)
        return when {
            drift > DURATION_LIMIT_SEC && allowVideoDrift && drift <= VIDEO_DURATION_LIMIT_SEC -> 0
            drift > DURATION_LIMIT_SEC -> null
            drift <= DURATION_TIGHT_SEC -> DURATION_TIGHT
            else -> DURATION_LOOSE
        }
    }

    // ── Album and explicit ──────────────────────────────────────────────────

    /**
     * Exact release agreement is deliberately stronger than the difference between
     * a tight and a loose runtime, so the known album beats a different release
     * whose duration happens to be one second closer. A disagreement is not a veto:
     * compilations and reissues can contain the same master, and
     * title/artist/runtime still have to do their usual work.
     */
    private fun albumScore(wanted: String?, got: String?): Int {
        val want = albumKey(wanted) ?: return 0
        val have = albumKey(got) ?: return 0
        return if (want == have) ALBUM_EXACT else 0
    }

    /**
     * Clean and uncensored editions can be otherwise metadata-identical. When both
     * catalogues state the flag they must agree; an unknown source is not rejected
     * for having made no claim.
     */
    private fun explicitScore(wanted: Boolean?, got: Boolean?): Int? = when {
        wanted == null || got == null -> 0
        wanted != got -> null
        else -> EXPLICIT_EXACT
    }

    /** Punctuation, spacing and a trailing edition label are formatting, not release identity. */
    private fun albumKey(value: String?): String? {
        var text = value?.lowercase()?.trim().orEmpty()
        if (text.isEmpty()) return null
        repeat(BRACKET_PASSES) { text = BRACKETED.replace(text, " ") }
        val words = text.split(WORD_SPLIT)
            .map(::alnum)
            .filter { it.isNotEmpty() && it !in ALBUM_NOISE_WORDS }
        return words.joinToString("").takeIf { it.isNotEmpty() }
    }

    /** "3:45" or "1:02:03" as whole seconds; null for anything else. */
    internal fun secondsOf(text: String?): Int? {
        val parts = text?.trim()?.split(':')?.takeIf { it.size in 2..3 } ?: return null
        val numbers = parts.map { it.trim().toIntOrNull() ?: return null }
        return numbers.fold(0) { total, part -> total * 60 + part }.takeIf { it > 0 }
    }

    // ── Context ─────────────────────────────────────────────────────────────

    /** A nudge when both listings mention the same film or album in their asides. */
    private fun contextScore(wanted: TitleParts, got: TitleParts): Int =
        if (wanted.context.any { it in got.context }) CONTEXT_SHARED else 0

    /**
     * Whether two runtimes differ by more than [DURATION_LIMIT_SEC], meaning they
     * cannot be the same recording.
     */
    fun isSevereMismatch(expectedSec: Int?, actualSec: Int?): Boolean {
        if (expectedSec == null || actualSec == null) return false
        return abs(actualSec - expectedSec) > DURATION_LIMIT_SEC
    }

    // ── Weights ─────────────────────────────────────────────────────────────

    /** Everything that reaches scoring has already matched on title and version. */
    private const val BASE = 100
    private const val ARTIST_EXACT = 25
    private const val ARTIST_SHARED = 10

    /**
     * Carried by a match the runtime vouched for rather than the credit. A penalty,
     * not a pass: any candidate whose credit genuinely agrees beats it by at least
     * 25, so this only ever decides what plays when nothing properly credited
     * exists.
     */
    private const val CREDITS_DISAGREE = -30

    /**
     * How exactly two runtimes must agree before that is allowed to stand in for a
     * shared credit. To the second, near enough — this is the only evidence there
     * is in that case, so it has to be the strong kind.
     */
    private const val CREDIT_OVERRIDE_SEC = 2
    private const val DURATION_TIGHT = 40
    private const val DURATION_LOOSE = 15
    private const val ALBUM_EXACT = 35
    private const val EXPLICIT_EXACT = 20
    private const val CONTEXT_SHARED = 20

    /** Within this many seconds is the same master, allowing for trimmed silence. */
    private const val DURATION_TIGHT_SEC = 3

    /**
     * Past this, two tracks sharing a title are not sharing a recording. Wide
     * enough for a fade or an intro a service trims differently, narrow enough to
     * rule out an extended cut or a full-album upload.
     */
    const val DURATION_LIMIT_SEC = 30

    /** Visual intros/outros can make a video substantially longer than its audio master. */
    private const val VIDEO_DURATION_LIMIT_SEC = 90

    private const val BRACKET_PASSES = 3

    private val BRACKETED = Regex("""[(\[]([^()\[\]]*)[)\]]""")
    private val DASH = Regex("""[\s　]+[-–—|－]+[\s　]+""")
    private val FEATURING = Regex("""\b(feat|ft|featuring|with)\b.*""")
    // U+3000 is the ideographic space Japanese titles use; `\s` does not match it.
    private val WORD_SPLIT = Regex("""[\s　.·]+""")
    private val ARTIST_SEPARATORS =
        Regex("""\s*(?:[,&/;·|]|\band\b|\bx\b|\bvs\.?\b|\bfeat\.?\b|\bft\.?\b|\bfeaturing\b|\bwith\b)\s*""")

    /**
     * What makes a listing a different *recording* rather than a different listing
     * of the same one. A title carrying one of these on one side only is refused
     * outright.
     */
    private val VERSION_WORDS = setOf(
        "remix", "remixes", "rmx", "refix", "flip", "bootleg", "mashup", "medley",
        "live", "concert", "unplugged", "acoustic", "instrumental", "karaoke",
        // A stem is not the song. "Vocals Only", "Acapella", "Backing Track" and
        // friends carry the right title and the right artist and are not remotely
        // the recording anybody asked for.
        "vocals", "vocal", "acapella", "acappella", "backing", "stems", "stem",
        "cover", "demo", "reprise", "remake", "rework", "extended", "edit",
        "version", "mix", "dub", "vip", "session", "sessions",
        "sped", "slowed", "reverb", "nightcore", "lofi", "orchestral", "symphonic",
        "part", "pt", "chapter",
    )

    /**
     * Asides that read like a version and describe the ordinary release — the
     * exception list to [VERSION_WORDS]. Without it, "Song (Album Version)" and
     * "Song" would be two different recordings.
     */
    private val NEUTRAL_SEGMENTS = setOf(
        "albumversion", "originalversion", "originalmix", "singleversion",
        "radioversion", "radioedit", "stereoversion", "monoversion",
        "studioversion", "fullversion", "standardversion", "explicitversion",
        "deluxeversion", "originaltrack",
    )

    /** Packaging words, worth nothing as a tie-break because everything has them. */
    private val NOISE_WORDS = setOf(
        "official", "video", "audio", "lyrics", "lyric", "lyrical", "visualizer",
        "song", "songs", "full", "music", "the", "and", "from", "feat", "ft",
        "featuring", "with", "new", "latest", "free", "download", "remaster",
        "remastered", "explicit", "clean", "bonus", "track", "deluxe", "original",
        "album", "single", "hd", "hq", "4k", "mp3",
    )

    private val ALBUM_NOISE_WORDS = setOf(
        "album", "deluxe", "edition", "expanded", "remaster", "remastered",
        "version", "explicit", "clean", "bonus", "anniversary",
    )

    /** Trailing labels an upload hangs on a title with no brackets to hold them. */
    private val TRAILING_NOISE = setOf(
        "song", "songs", "video", "audio", "lyrics", "lyric", "lyrical",
        "official", "full", "hd", "hq", "4k", "mp3", "ost", "soundtrack",
    )

    /** Markers that describe how a recording was cut or labelled, not another take. */
    private val SAME_TAKE_WORDS = setOf("version", "edit", "extended", "mix")

    /** How uploads say "official video", in the languages they are titled in. */
    private val OFFICIAL_CLAIM = Regex(
        """\b(official|oficial|officiel|offizielles?|ufficiale|officieel|oficjalny|resmi)\b[^|]*\b(video|videos|clip|klip|teledysk|vid[eé]o|mv|m/v|hd|4k)\b""" +
            """|\b(video|clip|v[ií]deo ?clip|vid[eé]o|klip|mv|m/v)\b[^|]*\b(official|oficial|officiel|ufficiale|officieel|resmi)\b""" +
            """|(^|[\s\[(])m/?v($|[\s\])])|官方|公式|공식|뮤직비디오|официальн|премьера клипа""",
        RegexOption.IGNORE_CASE,
    )
    private val ANY_BREAK = Regex("""[\s　.·,;:|/\\()\[\]{}"“”‘’'\-–—_~!?]+""")

    /** Dropped from the core so that "Jack and Jill" and "Jack & Jill" are one title. */
    private val JOINING_WORDS = setOf("and")

    // ── Characters ──────────────────────────────────────────────────────────

    /**
     * [word] reduced to what identity is compared on: its letters and digits, in
     * any script.
     *
     * Upstream keeps `\p{L}\p{N}` and folds accents with `java.text.Normalizer`;
     * common Kotlin has neither a Unicode regex class this port can rely on nor a
     * normalizer, so this keeps [Char.isLetterOrDigit] — which is Unicode-aware on
     * every target — and folds by table. Keeping only `a–z0–9` here, as this port
     * used to, erased every Japanese, Korean, Chinese, Cyrillic, … character: a
     * title written in them became an empty query and no source was ever asked.
     */
    private fun alnum(word: String): String = buildString(word.length) {
        for (c in word) if (c.isLetterOrDigit()) append(fold(c))
    }

    /** Full-width ASCII to ASCII (`ＬｉＳＡ` → `lisa`), accented Latin to plain. */
    private fun fold(c: Char): Char = when (c) {
        in '！'..'～' -> (c.code - 0xFEE0).toChar().lowercaseChar()
        else -> LATIN_FOLD[c] ?: c
    }

    private val LATIN_FOLD: Map<Char, Char> = buildMap {
        fun plain(to: Char, accented: String) = accented.forEach { put(it, to) }
        plain('a', "àáâãäåāăą")
        plain('c', "çćĉċč")
        plain('d', "ďđ")
        plain('e', "èéêëēĕėęě")
        plain('g', "ĝğġģ")
        plain('h', "ĥħ")
        plain('i', "ìíîïĩīĭįı")
        plain('j', "ĵ")
        plain('k', "ķ")
        plain('l', "ĺļľŀł")
        plain('n', "ñńņň")
        plain('o', "òóôõöøōŏő")
        plain('r', "ŕŗř")
        plain('s', "śŝşš")
        plain('t', "ţťŧ")
        plain('u', "ùúûüũūŭůűų")
        plain('w', "ŵ")
        plain('y', "ýÿŷ")
        plain('z', "źżž")
    }

    private enum class Script { LATIN, OTHER, MIXED, NONE }

    /** Which script the letters of an already-[alnum]'d string are in. Digits don't count. */
    private fun scriptOf(text: String): Script {
        val latin = text.any { it in 'a'..'z' }
        val other = text.any { it.isLetter() && it !in 'a'..'z' }
        return when {
            latin && other -> Script.MIXED
            latin -> Script.LATIN
            other -> Script.OTHER
            else -> Script.NONE
        }
    }

    /** Whether one credit is written only in Latin letters and the other has none. */
    private fun differentScripts(a: Set<List<String>>, b: Set<List<String>>): Boolean {
        val left = scriptOf(a.flatten().joinToString(""))
        val right = scriptOf(b.flatten().joinToString(""))
        return setOf(left, right) == setOf(Script.LATIN, Script.OTHER)
    }
}
