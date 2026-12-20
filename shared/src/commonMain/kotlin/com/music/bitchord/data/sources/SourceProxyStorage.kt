package com.music.bitchord.data.sources

import com.music.bitchord.data.proxy.ProxyMode
import com.music.bitchord.data.settings.SecretRead

/**
 * The proxy password half of a source's secrets — mirrors [SourceRefreshStorage]
 * for the renewal link.
 *
 * A custom proxy's password is a credential, so it never rests in the stored
 * source document: [SourceRegistry.writeStored] blanks it on write and this
 * class keeps the real value in the Keychain secret tier under
 * `source-proxy.<configId>`. Only an explicit edit or removal may change the
 * secret; list edits (a toggle, a reorder) never rewrite it, and a config
 * whose secret could not be read — a locked Keychain — is left alone rather
 * than overwritten with a blank.
 */
internal class SourceProxyStorage(
    private val read: (String) -> SecretRead,
    private val write: (String, String?) -> Boolean,
) {

    /**
     * The config with its proxy password read back from the secret tier.
     *
     * Reads for every user-added source, not only CUSTOM ones: the endpoint
     * fields are retained while INHERIT/DIRECT is selected so switching back
     * to CUSTOM does not lose the password. The unavailable flag is raised
     * only when the route actually needs the password, so a source with no
     * proxy never nags about a Keychain it does not use.
     */
    fun restore(config: SourceConfig): SourceConfig {
        if (!config.kind.isUserAdded) return config
        val result = read(SourceRegistry.proxySecretAccount(config.id))
        return if (result.available) {
            config.copy(
                proxy = config.proxy.copy(password = result.value.orEmpty()),
                proxyPasswordUnavailable = false,
            )
        } else {
            config.copy(
                proxyPasswordUnavailable = config.proxy.mode == ProxyMode.CUSTOM &&
                    config.proxy.username.isNotEmpty(),
            )
        }
    }

    fun commit(next: List<SourceConfig>, previous: List<SourceConfig>, preferences: () -> Unit) {
        data class Change(val key: String, val before: String?, val after: String?)
        val changes = mutableListOf<Change>()
        val old = previous.associateBy { it.id }
        for (config in next) {
            // A secret that could not be read is never rewritten with a blank.
            if (config.proxyPasswordUnavailable) continue
            val prior = old[config.id]
            if (config.proxy.password == prior?.proxy?.password ||
                (prior == null && config.proxy.password.isBlank())
            ) continue
            val key = SourceRegistry.proxySecretAccount(config.id)
            val before = read(key)
            check(before.available) { "Unlock your device or Keychain before changing the proxy password" }
            val after = config.proxy.password.ifBlank { null }
            if (before.value != after) changes += Change(key, before.value, after)
        }
        for (removed in previous.filter { before -> next.none { it.id == before.id } }) {
            if (removed.proxyPasswordUnavailable || removed.proxy.password.isBlank()) continue
            val key = SourceRegistry.proxySecretAccount(removed.id)
            val before = read(key)
            check(before.available) { "Unlock your device or Keychain before removing this source" }
            if (before.value != null) changes += Change(key, before.value, null)
        }
        val applied = mutableListOf<Change>()
        try {
            for (change in changes) {
                check(write(change.key, change.after)) { "Could not securely save the proxy password" }
                applied += change
            }
            preferences()
        } catch (_: Exception) {
            // Restore earlier writes if a later write failed; the store may itself be unavailable.
            for (change in applied.asReversed()) runCatching { write(change.key, change.before) }
            throw IllegalStateException("Could not save source settings; unlock your device or Keychain and try again")
        }
    }
}
