package com.music.bitchord.data.listentogether

import com.music.bitchord.data.settings.PlatformSettings
import com.music.bitchord.data.settings.SecretRead

/** The credential a device can present to reclaim one server/code membership. */
internal class PartyCredential(
    val serverBase: String,
    val code: String,
    val token: String,
)

/**
 * Persists the non-secret party location separately from its bearer token.
 *
 * The token is usable only for the canonical server and code it was issued for.
 * Secure storage is fail-closed: an unavailable Keychain, a failed write or a
 * bad readback never falls back to the legacy plaintext preference. Metadata is
 * cleared before a credential is discarded so a failed secure delete cannot
 * leave a usable saved membership behind.
 */
internal class PartyMembershipStore(
    private val readSetting: (String) -> String?,
    private val writeSetting: (String, String?) -> Boolean,
    private val readSecret: (String) -> SecretRead,
    private val writeSecret: (String, String?) -> Boolean,
) {

    /** Return a live or saved token only when it belongs to this exact target. */
    fun tokenFor(serverBase: String, code: String, live: PartyCredential? = null): String? {
        if (live != null && live.token.isNotBlank() && live.matches(serverBase, code)) {
            return live.token
        }
        if (!storedLocationMatches(serverBase, code)) return null

        val secure = readSecret(KEY_TOKEN)
        if (!secure.available) return null
        secure.value?.takeIf { it.isNotBlank() }?.let { token ->
            return token.takeIf { removeLegacyToken() }
        }

        val legacy = readSetting(KEY_TOKEN)?.takeIf { it.isNotBlank() } ?: return null
        if (!writeSecret(KEY_TOKEN, legacy)) return null
        val verified = readSecret(KEY_TOKEN)
        if (!verified.available || verified.value != legacy) return null
        return legacy.takeIf { removeLegacyToken() }
    }

    /** Save a new credential, returning false rather than leaving a plaintext fallback. */
    fun save(credential: PartyCredential): Boolean {
        if (credential.token.isBlank()) return false
        val server = PartyPseudonyms.canonicalServer(credential.serverBase)
        val code = canonicalCode(credential.code)
        if (server.isEmpty() || code.isEmpty()) return false

        if (!writeSecret(KEY_TOKEN, credential.token)) return failSave()
        val verified = readSecret(KEY_TOKEN)
        if (!verified.available || verified.value != credential.token) return failSave()

        val serverWritten = writeSetting(KEY_SERVER, server)
        val codeWritten = writeSetting(KEY_CODE, code)
        if (!serverWritten || !codeWritten || !removeLegacyToken()) return failSave()
        return true
    }

    /** Forget the location first, then make a best-effort verified secret delete. */
    fun clear(): Boolean {
        val locationCleared = clearLocation()
        val legacyCleared = writeSetting(KEY_TOKEN, null)
        val secretCleared = writeSecret(KEY_TOKEN, null)
        return locationCleared && legacyCleared && secretCleared
    }

    private fun failSave(): Boolean {
        clearLocation()
        // The legacy value deliberately survives a failed migration. The cleared
        // location makes neither it nor a partially written secure value usable.
        writeSecret(KEY_TOKEN, null)
        return false
    }

    private fun clearLocation(): Boolean {
        val serverCleared = writeSetting(KEY_SERVER, null)
        val codeCleared = writeSetting(KEY_CODE, null)
        return serverCleared && codeCleared
    }

    private fun removeLegacyToken(): Boolean {
        val legacy = readSetting(KEY_TOKEN)?.takeIf { it.isNotBlank() } ?: return true
        if (!writeSetting(KEY_TOKEN, null)) return false
        return readSetting(KEY_TOKEN)?.takeIf { it.isNotBlank() } == null
    }

    private fun storedLocationMatches(serverBase: String, code: String): Boolean {
        val expectedServer = PartyPseudonyms.canonicalServer(serverBase)
        val expectedCode = canonicalCode(code)
        if (expectedServer.isEmpty() || expectedCode.isEmpty()) return false
        val storedServer = readSetting(KEY_SERVER)?.let { PartyPseudonyms.canonicalServer(it) }.orEmpty()
        val storedCode = readSetting(KEY_CODE)?.let { canonicalCode(it) }.orEmpty()
        return storedServer == expectedServer && storedCode == expectedCode
    }

    private fun PartyCredential.matches(serverBase: String, code: String): Boolean =
        PartyPseudonyms.canonicalServer(this.serverBase) == PartyPseudonyms.canonicalServer(serverBase) &&
            canonicalCode(this.code) == canonicalCode(code)

    private fun canonicalCode(raw: String): String = raw.trim().uppercase()

    companion object {
        private const val KEY_SERVER = "party_server"
        private const val KEY_CODE = "party_code"
        private const val KEY_TOKEN = "party_token"

        fun platform(): PartyMembershipStore = PartyMembershipStore(
            readSetting = { key -> PlatformSettings.getString(key, "").ifBlank { null } },
            writeSetting = { key, value ->
                val stored = value.orEmpty()
                PlatformSettings.putString(key, stored)
                PlatformSettings.getString(key, "") == stored
            },
            readSecret = { key -> PlatformSettings.readSecret(key) },
            writeSecret = { key, value -> PlatformSettings.writeSecret(key, value) },
        )
    }
}
