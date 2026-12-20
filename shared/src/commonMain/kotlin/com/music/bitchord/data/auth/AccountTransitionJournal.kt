package com.music.bitchord.data.auth

import kotlin.time.Clock
import kotlin.time.ExperimentalTime

/**
 * Persisted journal for an in-flight account transition. Kept separate from
 * [AccountStore] so restart/recovery behavior can be exercised without opening
 * the Keychain: the storage is injected, and the tests supply an in-memory
 * map. Upstream `AccountTransitionJournal`, ported whole.
 *
 * `internal` rather than public so the constructor's function types stay out
 * of the Objective-C export.
 */
internal class AccountTransitionJournal(
    private val fromKey: String,
    private val toKey: String,
    private val startedKey: String,
    private val readString: (String) -> String?,
    private val writeString: (String, String?) -> Unit,
    private val readLong: (String) -> Long,
    private val writeLong: (String, Long) -> Unit,
    private val now: () -> Long = { epochMillis() },
) {
    fun begin(from: String?, to: String) {
        // A blank target cannot be recovered or rolled back meaningfully.
        if (to.isBlank()) return
        writeString(fromKey, from)
        writeString(toKey, to)
        writeLong(startedKey, now())
    }

    fun pending(): AccountTransition? {
        val to = readString(toKey)?.takeIf { it.isNotBlank() } ?: return null
        return AccountTransition(readString(fromKey), to, readLong(startedKey))
    }

    fun hasPending(): Boolean = readString(toKey)?.isNotBlank() == true

    fun clear() {
        writeString(fromKey, null)
        writeString(toKey, null)
        writeLong(startedKey, 0L)
    }
}

@OptIn(ExperimentalTime::class)
private fun epochMillis(): Long = Clock.System.now().toEpochMilliseconds()
