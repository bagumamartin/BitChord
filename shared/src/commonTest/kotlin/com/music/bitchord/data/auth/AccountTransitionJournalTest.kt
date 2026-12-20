package com.music.bitchord.data.auth

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The journal survives a process restart because it is only ever read back
 * from storage — nothing is cached in the journal object itself. Upstream
 * `AccountTransitionJournalTest`, ported whole, with the same in-memory store
 * standing in for the encrypted prefs.
 */
class AccountTransitionJournalTest {

    private class Store {
        val strings = HashMap<String, String>()
        val longs = HashMap<String, Long>()

        fun journal(now: () -> Long = { 42L }) = AccountTransitionJournal(
            fromKey = "from",
            toKey = "to",
            startedKey = "at",
            readString = { strings[it] },
            writeString = { key, value -> if (value == null) strings.remove(key) else strings[key] = value },
            readLong = { longs[it] ?: 0L },
            writeLong = { key, value -> longs[key] = value },
            now = now,
        )
    }

    @Test
    fun transition_survives_a_simulated_process_restart() {
        val store = Store()
        store.journal().begin("account-a", "account-b")
        // A fresh journal over the same storage is what the next process gets.
        val afterRestart = store.journal().pending()!!
        assertEquals("account-a", afterRestart.from)
        assertEquals("account-b", afterRestart.to)
        assertEquals(42L, afterRestart.startedAt)
        assertTrue(store.journal().hasPending())
    }

    @Test
    fun clear_is_visible_to_the_next_process() {
        val store = Store()
        store.journal().begin("a", "b")
        store.journal().clear()
        assertNull(store.journal().pending())
        assertFalse(store.journal().hasPending())
        assertEquals(0, store.strings.size)
        assertEquals(0L, store.longs["at"])
    }

    @Test
    fun blank_target_is_not_journaled() {
        val store = Store()
        store.journal().begin("a", " ")
        assertNull(store.journal().pending())
        assertFalse(store.journal().hasPending())
    }

    @Test
    fun repeated_begin_replaces_the_previous_transition() {
        val store = Store()
        store.journal { 1L }.begin("a", "b")
        store.journal { 2L }.begin("b", "c")
        val pending = store.journal().pending()!!
        assertEquals("b", pending.from)
        assertEquals("c", pending.to)
        assertEquals(2L, pending.startedAt)
    }

    @Test
    fun a_null_source_is_journaled_as_null() {
        // The first sign-in ever switches from no account; the journal must
        // record that honestly rather than inventing an id.
        val store = Store()
        store.journal().begin(null, "b")
        val pending = store.journal().pending()!!
        assertNull(pending.from)
        assertEquals("b", pending.to)
    }
}
