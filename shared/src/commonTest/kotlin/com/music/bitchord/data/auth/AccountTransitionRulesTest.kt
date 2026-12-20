package com.music.bitchord.data.auth

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The transition state machine, asked directly. Upstream
 * `AccountTransitionRulesTest`, ported whole.
 *
 * These rules decide what the next launch does with a switch that died
 * mid-flight — resume it, roll it back, or forget it — so they are pure
 * functions with no storage behind them, and tested as such.
 */
class AccountTransitionRulesTest {

    @Test
    fun no_transition_is_complete() {
        assertTrue(AccountTransitionRules.isComplete(null, "acct1"))
    }

    @Test
    fun transition_is_complete_once_the_target_is_active() {
        val t = AccountTransition("a", "b", 1L)
        assertTrue(AccountTransitionRules.isComplete(t, "b"))
        assertFalse(AccountTransitionRules.isComplete(t, "a"))
    }

    @Test
    fun recoverable_only_when_the_target_still_exists() {
        val t = AccountTransition("a", "b", 1L)
        assertTrue(AccountTransitionRules.isRecoverable(t, setOf("a", "b")))
        assertFalse(AccountTransitionRules.isRecoverable(t, setOf("a")))
    }

    @Test
    fun rollback_target_is_the_source_when_the_target_vanished() {
        val t = AccountTransition("a", "b", 1L)
        assertEquals("a", AccountTransitionRules.rollbackTarget(t, setOf("a")))
        assertNull(AccountTransitionRules.rollbackTarget(t, setOf("a", "b")))
    }

    @Test
    fun clear_only_when_the_target_became_active() {
        val t = AccountTransition("a", "b", 1L)
        assertTrue(AccountTransitionRules.shouldClear(t, "b"))
        assertFalse(AccountTransitionRules.shouldClear(t, "a"))
    }

    @Test
    fun a_null_source_rolls_back_to_nothing() {
        // The first sign-in ever journals from null; if its target then
        // vanishes there is nothing to roll back to, and the answer must be
        // null rather than an empty-string account id.
        val t = AccountTransition(null, "b", 1L)
        assertNull(AccountTransitionRules.rollbackTarget(t, setOf("a")))
    }
}
