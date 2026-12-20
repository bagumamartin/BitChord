package com.music.bitchord.data.auth

import com.music.bitchord.data.DebugLog
import com.music.bitchord.data.innertube.Innertube
import com.music.bitchord.data.settings.PlatformSettings
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * The signed-in accounts, and which YouTube identity is active, as Swift sees
 * it. Upstream `AuthStore` + `AccountSessions` + `AccountTransition`, ported
 * whole.
 *
 * ## Why accounts are stored as one JSON blob
 *
 * The alternative is a key per account, and a key per account means a key whose
 * *name* is an account id — which then has to be escaped, enumerated to find,
 * and removed when the last account goes. One JSON value under one key has
 * none of that: the accounts are a list, the list is the value, and clearing the
 * store is clearing the store.
 *
 * ## Why the whole blob is one secret
 *
 * A cookie is a credential: it grants full access to the account, so it belongs
 * in the Keychain rather than in `NSUserDefaults`. Upstream reaches the same
 * place with `EncryptedPrefs`, which is Android's Keystore-backed store, and
 * degrades to plain prefs when the Keystore is unavailable — a degradation this
 * port does not need, because the Keychain is always there.
 *
 * One key rather than one per account, deliberately. A key per account would
 * need the key's *name* to be an account id, which then has to be escaped,
 * enumerated to find, and removed when the last account goes. One value under
 * one key has none of that. It also means the existing `SECRET_KEYS` backup and
 * export path covers the accounts with no new entry, which a dynamic set of keys
 * could not do without that list becoming dynamic too.
 *
 * ## Why the id chains live in [AccountSessions] and not here
 *
 * They decide which account a selection refers to after a relaunch, and getting
 * one wrong does not produce an error — it produces a selection that silently
 * applies to the wrong account. That is testable arithmetic, so it is tested
 * there rather than buried in a store.
 */
object AccountStore {

    private val json = Json { ignoreUnknownKeys = true }

    private const val KEY = "account_sessions"
    private const val KEY_TRANSITION_FROM = "account_transition_from"
    private const val KEY_TRANSITION_TO = "account_transition_to"
    private const val KEY_TRANSITION_STARTED_AT = "account_transition_started_at"

    /**
     * The journal of an in-flight account switch, persisted beside the accounts
     * it moves between. Written before a switch moves anything and cleared once
     * the target is active, so a process death in between is detectable on the
     * next launch — see [recoverPendingTransition]. Upstream keeps the same
     * journal in its `EncryptedPrefs`; here the secrets seam is the Keychain.
     */
    private val transitionJournal = AccountTransitionJournal(
        fromKey = KEY_TRANSITION_FROM,
        toKey = KEY_TRANSITION_TO,
        startedKey = KEY_TRANSITION_STARTED_AT,
        readString = { key -> PlatformSettings.getSecret(key) },
        writeString = { key, value -> PlatformSettings.putSecret(key, value) },
        readLong = { key -> PlatformSettings.getSecret(key)?.toLongOrNull() ?: 0L },
        writeLong = { key, value -> PlatformSettings.putSecret(key, value.toString()) },
    )

    /** The active account belongs with the accounts it selects. Older installs
     * stored only the list; [load] accepts that shape and upgrades on next save. */
    @Serializable
    private data class StoredState(
        val accounts: List<GoogleAccountSession>,
        val activeAccountId: String? = null,
    )

    /**
     * The active selection, kept here as well as inside the blob.
     *
     * Redundant on purpose: the selection is read on every single request's
     * header path, and walking a JSON list to find it would be the app's hottest
     * string operation. The blob stays the record; this is a cache of one field
     * of it, written on every change and cleared with it.
     */
    private var activeAccountId: String? = null
    private var activeProfileId: String? = null

    /** Every stored account, in the order it was added. */
    fun accounts(): List<GoogleAccountSession> = load()

    /** The account the selection names, or the first one when it names none. */
    fun activeAccount(): GoogleAccountSession? {
        val all = accounts()
        if (all.isEmpty()) return null
        return all.firstOrNull { it.accountId == activeAccountId } ?: all.first()
    }

    /**
     * The YouTube identity to listen as, and the account it belongs to.
     *
     * A record rather than a `Pair<GoogleAccountSession, YouTubeProfile>`, and
     * that is not a style choice. Kotlin/Native's Objective-C export cannot
     * express a non-null generic type parameter, so a `Pair` arrives in Swift
     * as `KotlinPair<A?, B?>` — both sides optional no matter what Kotlin says —
     * and the caller is left force-unwrapping values that are never nil. A named
     * record says what it is and keeps its nullability honest: one optional
     * answer, rather than two optional fields inside a non-optional box.
     *
     * Null when nothing is selected *or* when the account has no profiles: a
     * Google account always has at least one identity in the real world, so an
     * account with an empty list is a half-written record, and answering null
     * sends the request as the shell's own identity rather than as a channel
     * that does not exist.
     */
    fun activeSelection(): ActiveSelection? {
        val account = activeAccount() ?: return null
        val profile = account.profiles.firstOrNull { it.profileId == activeProfileId }
            ?: account.profiles.firstOrNull()
            ?: return null
        return ActiveSelection(account, profile)
    }

    /** Reapply the saved cookie and channel at launch or after a rejected
     * candidate. No write is made, so a locked Keychain is left untouched.
     * Recovery of an interrupted switch is [recoverPendingTransition], which
     * the launch path calls before this. */
    fun restore() {
        accounts()
        apply()
    }

    // ---- Account-switch journal --------------------------------------------

    /** Records that a switch to [to] is beginning. Called before anything moves. */
    fun beginTransition(from: String?, to: String) = transitionJournal.begin(from, to)

    /** Clears the journal once the switch has completed or been abandoned. */
    fun clearTransition() = transitionJournal.clear()

    fun hasPendingTransition(): Boolean = transitionJournal.hasPending()

    fun pendingTransition(): AccountTransition? = transitionJournal.pending()

    /**
     * Finishes or rolls back an account switch that died mid-flight. Called at
     * launch, before the saved state is put into effect, so the first cookie
     * applied is the recovered one. Upstream
     * `MainViewModel.recoverPendingAccountTransition`, ported whole.
     *
     * Returns false when no switch was in flight. A switch whose target is
     * still stored is resumed from the target's own recorded state; one whose
     * target is gone rolls back to the source; one whose target already became
     * active (the process died after the save but before the journal was
     * cleared) is simply forgotten. A resume that cannot be persisted leaves
     * the journal in place for the next launch rather than half-applying.
     */
    fun recoverPendingTransition(): Boolean {
        val transition = pendingTransition() ?: return false
        val all = accounts()
        val available = all.map { it.accountId }.toSet()
        when {
            AccountTransitionRules.shouldClear(transition, activeAccountId) -> {
                clearTransition()
            }
            AccountTransitionRules.isRecoverable(transition, available) -> {
                val target = all.first { it.accountId == transition.to }
                select(
                    target.accountId,
                    target.activeProfileId ?: target.profiles.firstOrNull()?.profileId,
                )
            }
            else -> {
                val rollback = AccountTransitionRules.rollbackTarget(transition, available)
                clearTransition()
                if (rollback != null && rollback in available) {
                    val source = all.first { it.accountId == rollback }
                    select(
                        source.accountId,
                        source.activeProfileId ?: source.profiles.firstOrNull()?.profileId,
                    )
                }
            }
        }
        return true
    }

    /**
     * Records a signed-in account, replacing any with the same id, and selects
     * it.
     *
     * The account is stored with whatever profiles Google reported. A re-login
     * replaces the record rather than merging into it: a channel the listener
     * has since lost access to must not keep being offered, and a merge would
     * have no way to tell that apart from one they kept.
     */
    fun record(
        accountId: String,
        cookie: String,
        name: String = "",
        email: String = "",
        profiles: List<YouTubeProfile> = emptyList(),
    ): Boolean {
        if (cookie.isBlank()) return false
        val all = accounts().toMutableList()
        val id = accountId.ifBlank { sessionIdOf(cookie, null) }
        val session = GoogleAccountSession(
            accountId = id,
            cookie = cookie,
            name = name,
            email = email,
            profiles = profiles,
            activeProfileId = profiles.firstOrNull()?.profileId,
        )
        val at = all.indexOfFirst { it.accountId == id }
        if (at >= 0) all[at] = session else all.add(session)
        // Journal the switch before the selection moves, so a process death
        // before the save is recovered on the next launch rather than leaving
        // the new account's state interleaved with the old one's.
        val switching = activeAccountId != id
        if (switching) beginTransition(activeAccountId, id)
        activeAccountId = id
        activeProfileId = session.activeProfileId
        if (!save(all)) {
            // The journal stays recorded: recovery resumes or rolls back.
            load()
            return false
        }
        apply()
        if (switching) clearTransition()
        return true
    }

    /** Forgets an account. The selection moves to whatever is left, or to none. */
    /** Update channel metadata without reapplying cookies or switching listeners. */
    fun refreshProfiles(accountId: String, profiles: List<YouTubeProfile>): Boolean {
        val all = accounts()
        val account = all.firstOrNull { it.accountId == accountId } ?: return false
        if (activeAccountId != accountId || profiles.isEmpty()) return false
        if (activeProfileId != null && profiles.none { it.profileId == activeProfileId }) return false
        if (account.profiles == profiles) return true
        return save(all.map { if (it.accountId == accountId) it.copy(profiles = profiles) else it })
    }

    fun forget(accountId: String): Boolean {
        val all = accounts().filterNot { it.accountId == accountId }
        if (activeAccountId == accountId) {
            activeAccountId = all.firstOrNull()?.accountId
            activeProfileId = all.firstOrNull()?.activeProfileId
        }
        if (!save(all)) {
            load()
            return false
        }
        apply()
        // A journal naming the forgotten account can never complete or roll
        // back to it, and the selection has already moved to whatever remains:
        // clear it here rather than replaying a dead switch on the next launch.
        val pending = pendingTransition()
        if (pending != null && (pending.to == accountId || pending.from == accountId)) {
            clearTransition()
        }
        return true
    }

    /**
     * Selects an identity, and tells Innertube about it.
     *
     * The two are done together on purpose. A selection the requests do not
     * know about is the worst state this can be in: the menu says one channel
     * and the library is the other's, and nothing on screen contradicts
     * anything.
     */
    fun select(accountId: String?, profileId: String?): Boolean {
        val all = accounts()
        val account = all.firstOrNull { it.accountId == accountId }
            ?: return false
        // Set only after the account is known to exist, so a selection naming a
        // forgotten account cannot leave the headers pointing at a cookie that
        // is no longer stored.
        // An account switch is journaled before anything moves; a profile change
        // inside one account is not a switch — the session epoch already
        // isolates it — so it carries no journal entry.
        val switching = activeAccountId != account.accountId
        if (switching) beginTransition(activeAccountId, account.accountId)
        activeAccountId = account.accountId
        val profile = account.profiles.firstOrNull { it.profileId == profileId }
        activeProfileId = profile?.profileId
        if (!save(all.map {
            if (it.accountId == account.accountId) {
                it.copy(activeProfileId = activeProfileId)
            } else {
                it
            }
        })) {
            // The journal stays recorded: recovery resumes or rolls back.
            load()
            return false
        }
        apply()
        if (switching) clearTransition()
        return true
    }

    /**
     * Moves the selection one step through every stored identity.
     *
     * Returns false at either end rather than wrapping — see [adjacentProfile].
     */
    fun step(forward: Boolean): Boolean {
        val all = accounts()
        val next = adjacentProfile(all, activeAccountId, activeProfileId, forward) ?: return false
        return select(next.first, next.second)
    }

    /**
     * Puts the selection into effect: the chosen cookie on [Innertube], and the
     * chosen channel as an override.
     *
     * Both halves, always together. Applying the cookie without the channel
     * would browse as the account's *default* identity while the menu claimed a
     * different one — the specific half-applied state that is worse than
     * either.
     */
    private fun apply() {
        val account = activeAccount()
        if (account == null) {
            Innertube.cookie = null
            Innertube.adoptPageScope(null, null, null)
            return
        }
        Innertube.cookie = account.cookie
        val profile = activeSelection()?.profile
        Innertube.adoptPageScope(profile?.pageId, profile?.dataSyncId, profile?.authUser)
        DebugLog.d(
            "acting as channel pageId=${profile?.pageId ?: "none"} " +
                "authUser=${profile?.authUser ?: "as-is"} (account=${account.accountId})",
        )
    }

    private fun load(): List<GoogleAccountSession> {
        val raw = PlatformSettings.getSecret(KEY) ?: return emptyList()
        val state = runCatching { json.decodeFromString(StoredState.serializer(), raw) }.getOrNull()
            ?: StoredState(
                accounts = runCatching {
                    json.decodeFromString(ListSerializer(GoogleAccountSession.serializer()), raw)
                }.getOrDefault(emptyList()),
            )
        val valid = state.accounts
            // A record with no cookie is unusable — there is nothing to sign a
            // request with — so it is dropped rather than surfaced as an account
            // that cannot be selected.
            .filter { it.cookie.isNotBlank() }
        val active = valid.firstOrNull { it.accountId == state.activeAccountId } ?: valid.firstOrNull()
        activeAccountId = active?.accountId
        activeProfileId = active?.activeProfileId
        return valid
    }

    private fun save(all: List<GoogleAccountSession>): Boolean {
        if (all.isEmpty()) {
            if (!PlatformSettings.writeSecret(KEY, null)) return false
            val verified = PlatformSettings.readSecret(KEY)
            if (!verified.available || verified.value != null) return false
            activeAccountId = null
            activeProfileId = null
            return true
        }
        val encoded = json.encodeToString(
            StoredState.serializer(), StoredState(all, activeAccountId)
        )
        if (!PlatformSettings.writeSecret(KEY, encoded)) return false
        val verified = PlatformSettings.readSecret(KEY)
        val saved = verified.available && verified.value == encoded
        if (!saved) DebugLog.w("could not persist account sessions")
        return saved
    }
}
