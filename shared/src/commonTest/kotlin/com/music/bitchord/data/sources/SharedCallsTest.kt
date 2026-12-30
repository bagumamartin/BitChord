package com.music.bitchord.data.sources

import com.music.bitchord.data.sources.module.SharedCalls
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlin.time.Duration.Companion.minutes

@OptIn(ExperimentalCoroutinesApi::class)
class SharedCallsTest {
    @Test fun aCallThatThrowsIsAskedAgain() = runTest {
        val calls = SharedCalls<Int>(5.minutes, backgroundScope)
        assertTrue(calls.get("song", { "song" }) { error("offline") }.isFailure)
        assertEquals(7, calls.get("song", { "song" }) { Result.success(7) }.getOrThrow())
    }
}
