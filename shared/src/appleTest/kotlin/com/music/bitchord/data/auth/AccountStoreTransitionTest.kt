package com.music.bitchord.data.auth

import com.music.bitchord.data.settings.SecretStoreBridge
import com.music.bitchord.data.settings.SecretRead
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Transactional account switches through the real store: the journal
 * [AccountStore] writes before a switch moves anything, and the recovery that
 * finishes or rolls the switch back on the next launch.
 *
 * Uses the real Apple PlatformSettings bridge with an in-memory Keychain
 * implementation, so no test can touch the listener's credentials — the same
 * arrangement as [AccountStorePersistenceTest]. The journal keys are seeded
 * directly where a test needs the state a process death would have left.
 */
class AccountStoreTransitionTest {
    private val secrets = mutableMapOf<String, String>()
    /** Writes to these keys are dropped, the way a locked Keychain drops them. */
    private val refusedKeys = mutableSetOf<String>()

    @BeforeTest
    fun setUp() {
        SecretStoreBridge.setImpl(object : SecretStoreBridge.Impl {
            override fun get(key: String): String? = secrets[key]
            override fun read(key: String): SecretRead = SecretRead(get(key), true)
            override fun put(key: String, value: String?) {
                if (key in refusedKeys) return
                if (value == null) secrets.remove(key) else secrets[key] = value
            }
        })
        refusedKeys.clear()
        AccountStore.restore()
    }

    @AfterTest
    fun tearDown() {
        secrets.clear()
        refusedKeys.clear()
        AccountStore.restore()
        SecretStoreBridge.setImpl(null)
    }

    private fun recordAccount(id: String, profileId: String = "one") {
        assertTrue(AccountStore.record(
            id, "SAPISID=$id-fixture", id.uppercase(),
            profiles = listOf(YouTubeProfile(profileId = profileId, name = "Profile $profileId")),
        ))
    }

    @Test
    fun a_successful_switch_leaves_no_pending_transition() {
        recordAccount("a")
        assertFalse(AccountStore.hasPendingTransition())
        recordAccount("b")
        assertFalse(AccountStore.hasPendingTransition())
        assertTrue(AccountStore.select("a", "one"))
        assertFalse(AccountStore.hasPendingTransition())
        assertNull(secrets["account_transition_to"])
    }

    @Test
    fun a_profile_change_within_one_account_is_not_a_switch() {
        recordAccount("a", profileId = "one")
        assertTrue(AccountStore.record(
            "a", "SAPISID=a-fixture", "A",
            profiles = listOf(
                YouTubeProfile(profileId = "one", name = "One"),
                YouTubeProfile(profileId = "two", name = "Two"),
            ),
        ))
        assertTrue(AccountStore.select("a", "two"))
        // No journal entry is written for a change that never leaves the account.
        assertFalse(AccountStore.hasPendingTransition())
        assertNull(secrets["account_transition_to"])
    }

    @Test
    fun a_failed_switch_stays_journaled_and_the_next_launch_resumes_it() {
        recordAccount("a")
        recordAccount("b")
        // The blob refuses writes but the journal keys still take them: this is
        // the process dying between the journal write and the blob save.
        refusedKeys += "account_sessions"
        assertFalse(AccountStore.select("a", "one"))
        val pending = AccountStore.pendingTransition()
        assertEquals("b", pending?.from)
        assertEquals("a", pending?.to)
        // The in-memory selection fell back to what the blob still says.
        assertEquals("b", AccountStore.activeSelection()?.account?.accountId)

        // Next launch: the target still exists, so the switch is resumed from
        // the target's own recorded state and the journal is cleared.
        refusedKeys.clear()
        assertTrue(AccountStore.recoverPendingTransition())
        assertEquals("a", AccountStore.activeSelection()?.account?.accountId)
        assertEquals("one", AccountStore.activeSelection()?.profile?.profileId)
        assertFalse(AccountStore.hasPendingTransition())
    }

    @Test
    fun recovery_rolls_back_to_the_source_when_the_target_is_gone() {
        recordAccount("a")
        recordAccount("b")
        assertTrue(AccountStore.select("a", "one"))
        // A death mid-switch to an account that is no longer stored: the
        // journal outlives the target.
        secrets["account_transition_from"] = "a"
        secrets["account_transition_to"] = "ghost"
        secrets["account_transition_started_at"] = "1"

        assertTrue(AccountStore.recoverPendingTransition())
        assertFalse(AccountStore.hasPendingTransition())
        // Rolled back to the source, which is still stored.
        assertEquals("a", AccountStore.activeSelection()?.account?.accountId)
    }

    @Test
    fun recovery_forgets_a_switch_whose_target_is_already_active() {
        recordAccount("a")
        recordAccount("b")
        // Died after the blob save named b active but before the journal was
        // cleared: the switch is done, and must not be replayed.
        secrets["account_transition_from"] = "a"
        secrets["account_transition_to"] = "b"
        secrets["account_transition_started_at"] = "1"

        assertTrue(AccountStore.recoverPendingTransition())
        assertFalse(AccountStore.hasPendingTransition())
        assertEquals("b", AccountStore.activeSelection()?.account?.accountId)
        // No new journal was begun by the recovery itself.
        assertNull(secrets["account_transition_to"])
    }

    @Test
    fun forgetting_an_account_named_by_a_pending_transition_clears_the_journal() {
        recordAccount("a")
        recordAccount("b")
        refusedKeys += "account_sessions"
        assertFalse(AccountStore.select("a", "one"))
        assertTrue(AccountStore.hasPendingTransition())
        refusedKeys.clear()

        // The target of the dead switch is forgotten: the journal names an
        // account that can never be activated, so it is cleared with it.
        assertTrue(AccountStore.forget("a"))
        assertFalse(AccountStore.hasPendingTransition())
        assertEquals("b", AccountStore.activeSelection()?.account?.accountId)
    }

    @Test
    fun recovery_without_a_journal_is_a_no_op() {
        recordAccount("a")
        assertFalse(AccountStore.recoverPendingTransition())
        assertEquals("a", AccountStore.activeSelection()?.account?.accountId)
        assertFalse(AccountStore.hasPendingTransition())
    }

    @Test
    fun a_resume_that_cannot_be_persisted_leaves_the_journal_for_the_next_launch() {
        recordAccount("a")
        recordAccount("b")
        refusedKeys += "account_sessions"
        assertFalse(AccountStore.select("a", "one"))
        assertTrue(AccountStore.hasPendingTransition())

        // The launch recovery tries to resume, the blob still refuses writes,
        // and the journal must survive so the launch after that tries again.
        assertTrue(AccountStore.recoverPendingTransition())
        assertTrue(AccountStore.hasPendingTransition())
        assertEquals("b", AccountStore.activeSelection()?.account?.accountId)
    }
}
