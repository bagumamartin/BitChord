package com.music.bitchord.data.listentogether

import com.music.bitchord.data.settings.InstallId

/**
 * Migration policy for a party secret. The key is usable only after it has been
 * written to secure storage and read back successfully. A failed secure write
 * never falls back to plaintext and never removes the old preference before the
 * encrypted copy is verified.
 */
internal class PartySecretStore(
    private val readSecure: () -> String?,
    private val writeSecureVerified: (String) -> Boolean,
    private val readLegacy: () -> String?,
    private val removeLegacy: () -> Unit,
    private val generate: () -> String = { InstallId.mint() },
) {
    fun secretOrNull(): String? {
        readSecure()?.takeIf { it.isNotBlank() }?.let { return it }
        val candidate = readLegacy()?.takeIf { it.isNotBlank() } ?: generate()
        if (!writeSecureVerified(candidate)) return null
        removeLegacy()
        return candidate
    }
}
