package com.music.bitchord.data.lyrics

import kotlinx.coroutines.delay
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** Race-policy fixtures; no provider network or global transport is involved. */
class LyricsRepositoryTest {

    @Test
    fun `agreeing LRCLIB word sync wins even when it finishes after exact line sync`() = runTest {
        val result = repositoryResult(prioritizeSyllableSync = true) { source ->
            when (source) {
                LyricsSource.YOUTUBE_MUSIC_TIMED -> exactLines
                LyricsSource.LRCLIB -> {
                    delay(20)
                    wordSync(exactLines)
                }
                else -> null
            }
        }

        assertEquals(LyricsSource.LRCLIB, result?.source)
        assertTrue(result?.lines?.any { it.isWordSynced } == true)
    }

    @Test
    fun `disagreeing catalog word sync cannot displace exact video lyrics`() = runTest {
        val result = repositoryResult(prioritizeSyllableSync = true) { source ->
            when (source) {
                LyricsSource.YOUTUBE_MUSIC_TIMED -> exactLines
                LyricsSource.LRCLIB -> wordSync(differentLines)
                else -> null
            }
        }

        assertEquals(LyricsSource.YOUTUBE_MUSIC_TIMED, result?.source)
        assertEquals(exactLines.map { it.text }, result?.lines?.map { it.text })
    }

    @Test
    fun `disabling word sync preference preserves source order`() = runTest {
        val result = repositoryResult(prioritizeSyllableSync = false) { source ->
            when (source) {
                LyricsSource.YOUTUBE_MUSIC_TIMED -> exactLines
                LyricsSource.LRCLIB -> wordSync(exactLines)
                else -> null
            }
        }

        assertEquals(LyricsSource.YOUTUBE_MUSIC_TIMED, result?.source)
        assertTrue(result?.lines?.none { it.isWordSynced } == true)
    }

    @Test
    fun `a video's chopped captions give way to whole lines`() = runTest {
        val captions = exactLines.flatMap { line ->
            line.text.split(" ").chunked(2).mapIndexed { index, words ->
                LyricLineDto(line.timeMs + index * 500L, words.joinToString(" "))
            }
        }
        val result = repositoryResult(prioritizeSyllableSync = true) { source ->
            if (source == LyricsSource.LRCLIB) exactLines else captions
        }
        assertEquals(LyricsSource.LRCLIB, result?.source)

        // A catalogue with half the song missing does not replace them.
        val partial = repositoryResult(prioritizeSyllableSync = true) { source ->
            if (source == LyricsSource.LRCLIB) exactLines.take(1) else captions
        }
        assertEquals(LyricsSource.YOUTUBE_MUSIC_TIMED, partial?.source)
    }

    @Test
    fun `complete word sync beats partial word sync and short-circuits later waves`() = runTest {
        val queried = mutableListOf<LyricsSource>()
        val partialWordLines = listOf(
            wordSync(listOf(exactLines[0]))[0],
            exactLines[1], // untimed second line -> 50% coverage (partial)
        )
        val sources = setOf(
            LyricsSource.BETTER_LYRICS,
            LyricsSource.LYRICS_PLUS,
            LyricsSource.LRCLIB,
            LyricsSource.MUSIXMATCH,
            LyricsSource.GENIUS,
        )
        val order = listOf(
            LyricsSource.BETTER_LYRICS,
            LyricsSource.LYRICS_PLUS,
            LyricsSource.LRCLIB,
            LyricsSource.MUSIXMATCH,
            LyricsSource.GENIUS,
        )
        val result = LyricsRepository.lyrics(
            videoId = "",
            title = "Fixture song",
            artist = "Fixture artist",
            durationMs = 0L,
            sources = sources,
            order = order,
            prioritizeSyllableSync = true,
            fetchAllSources = false,
            fetcher = { source ->
                queried.add(source)
                when (source) {
                    LyricsSource.BETTER_LYRICS -> partialWordLines
                    LyricsSource.LYRICS_PLUS -> {
                        delay(15)
                        wordSync(exactLines) // 100% complete word sync in Wave 1
                    }
                    else -> exactLines
                }
            },
        )

        assertEquals(LyricsSource.LYRICS_PLUS, result?.source)
        assertTrue(LyricsSource.MUSIXMATCH !in queried, "Wave 2 source should not be queried after Wave 1 complete word sync")
        assertTrue(LyricsSource.GENIUS !in queried, "Wave 2 source should not be queried after Wave 1 complete word sync")
    }

    @Test
    fun fetchAllSourcesPopulatesEverySourceWithoutEarlyCancellation() = runTest {
        val reported = mutableSetOf<LyricsSource>()
        val result = LyricsRepository.lyrics(
            videoId = "dQw4w9WgXcQ",
            title = "Fixture song",
            artist = "Fixture artist",
            durationMs = 0L,
            sources = setOf(
                LyricsSource.YOUTUBE_MUSIC_TIMED,
                LyricsSource.BETTER_LYRICS,
                LyricsSource.LYRICS_PLUS,
                LyricsSource.MUSIXMATCH,
            ),
            order = listOf(
                LyricsSource.YOUTUBE_MUSIC_TIMED,
                LyricsSource.BETTER_LYRICS,
                LyricsSource.LYRICS_PLUS,
                LyricsSource.MUSIXMATCH,
            ),
            prioritizeSyllableSync = true,
            fetchAllSources = true,
            onSourceResult = { source, _ -> reported.add(source) },
            fetcher = { source ->
                when (source) {
                    LyricsSource.BETTER_LYRICS -> wordSync(exactLines)
                    LyricsSource.MUSIXMATCH -> {
                        delay(25)
                        exactLines
                    }
                    else -> {
                        delay(10)
                        exactLines
                    }
                }
            },
        )

        assertEquals(LyricsSource.BETTER_LYRICS, result?.source)
        assertEquals(
            setOf(
                LyricsSource.YOUTUBE_MUSIC_TIMED,
                LyricsSource.BETTER_LYRICS,
                LyricsSource.LYRICS_PLUS,
                LyricsSource.MUSIXMATCH,
            ),
            reported,
            "Picker mode must let every enabled source finish and report its state",
        )
    }

    private suspend fun repositoryResult(
        prioritizeSyllableSync: Boolean,
        fetcher: suspend (LyricsSource) -> List<LyricLineDto>?,
    ): LyricsRepository.Result? = LyricsRepository.lyrics(
        videoId = "dQw4w9WgXcQ",
        title = "Fixture song",
        artist = "Fixture artist",
        durationMs = 0L,
        sources = setOf(LyricsSource.YOUTUBE_MUSIC_TIMED, LyricsSource.LRCLIB),
        order = listOf(LyricsSource.YOUTUBE_MUSIC_TIMED, LyricsSource.LRCLIB),
        prioritizeSyllableSync = prioritizeSyllableSync,
        fetcher = fetcher,
    )

    private fun wordSync(lines: List<LyricLineDto>): List<LyricLineDto> = lines.map { line ->
        val words = line.text.split(" ").mapIndexed { index, text ->
            val start = line.timeMs + index * 100L
            LyricWordDto(startMs = start, endMs = start + 80L, text = text)
        }
        line.copy(words = words, sungUntilMs = null)
    }

    private companion object {
        val exactLines = listOf(
            LyricLineDto(1000L, "one two three four five six seven", sungUntilMs = 3000L),
            LyricLineDto(5000L, "eight nine ten eleven twelve thirteen fourteen", sungUntilMs = 7000L),
        )
        val differentLines = listOf(
            LyricLineDto(1000L, "alpha beta gamma delta epsilon zeta eta", sungUntilMs = 3000L),
            LyricLineDto(5000L, "theta iota kappa lambda mu nu xi", sungUntilMs = 7000L),
        )
    }
}
