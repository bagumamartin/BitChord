package com.music.bitchord.data.listentogether

import com.music.bitchord.data.settings.SecretRead
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class PartyMembershipStoreTest {

    @Test
    fun matchingLiveCredentialIsPreferredEvenWhenSecureStorageIsUnavailable() {
        val storage = FakeStorage().apply { secureAvailable = false }
        val live = PartyCredential("https://parties.example", "ABC123", "live-token")
        assertEquals(
            "live-token",
            storage.store().tokenFor("HTTPS://Parties.Example:443/", "abc123", live),
        )
    }

    @Test
    fun liveCredentialIsNeverForwardedToAnotherServerOrCode() {
        val store = FakeStorage().store()
        val live = PartyCredential("https://parties.example", "ABC123", "live-token")
        assertNull(store.tokenFor("https://other.example", "ABC123", live))
        assertNull(store.tokenFor("https://parties.example", "XYZ789", live))
    }

    @Test
    fun savedCredentialIsScopedToCanonicalServerAndCode() {
        val storage = FakeStorage()
        val store = storage.store()
        assertTrue(store.save(PartyCredential("HTTPS://Parties.Example:443/", "abc123", "saved-token")))

        assertEquals(
            "saved-token",
            store.tokenFor("https://parties.example", "ABC123"),
        )
        assertNull(store.tokenFor("https://other.example", "ABC123"))
        assertNull(store.tokenFor("https://parties.example", "XYZ789"))
    }

    @Test
    fun saveWritesOnlyLocationToOrdinarySettings() {
        val storage = FakeStorage()
        assertTrue(storage.store().save(PartyCredential("HTTPS://Parties.Example:443/", "abc123", "secret-token")))

        assertEquals("https://parties.example", storage.settings["party_server"])
        assertEquals("ABC123", storage.settings["party_code"])
        assertNull(storage.settings["party_token"])
        assertEquals("secret-token", storage.secrets["party_token"])
    }

    @Test
    fun legacyTokenMigratesAfterVerifiedSecureWrite() {
        val storage = FakeStorage().apply {
            settings["party_server"] = "https://parties.example"
            settings["party_code"] = "ABC123"
            settings["party_token"] = "legacy-token"
        }
        assertEquals("legacy-token", storage.store().tokenFor("https://parties.example", "ABC123"))
        assertEquals("legacy-token", storage.secrets["party_token"])
        assertNull(storage.settings["party_token"])
    }

    @Test
    fun failedSecureMigrationKeepsLegacyAndReturnsNoCredential() {
        val storage = FakeStorage().apply {
            settings["party_server"] = "https://parties.example"
            settings["party_code"] = "ABC123"
            settings["party_token"] = "legacy-token"
            refuseSecureWrites = true
        }
        assertNull(storage.store().tokenFor("https://parties.example", "ABC123"))
        assertEquals("legacy-token", storage.settings["party_token"])
        assertNull(storage.secrets["party_token"])
    }

    @Test
    fun unavailableSecureStorageFailsClosedWithoutDeletingLegacy() {
        val storage = FakeStorage().apply {
            settings["party_server"] = "https://parties.example"
            settings["party_code"] = "ABC123"
            settings["party_token"] = "legacy-token"
            secureAvailable = false
        }
        assertNull(storage.store().tokenFor("https://parties.example", "ABC123"))
        assertEquals("legacy-token", storage.settings["party_token"])
    }

    @Test
    fun acknowledgedWriteWithBadReadbackFailsClosed() {
        val storage = FakeStorage().apply {
            settings["party_server"] = "https://parties.example"
            settings["party_code"] = "ABC123"
            settings["party_token"] = "legacy-token"
            acknowledgeWithoutWriting = true
        }
        assertNull(storage.store().tokenFor("https://parties.example", "ABC123"))
        assertEquals("legacy-token", storage.settings["party_token"])
        assertNull(storage.secrets["party_token"])
    }

    @Test
    fun failedSaveClearsLocationAndNeverWritesPlaintextToken() {
        val storage = FakeStorage().apply {
            settings["party_server"] = "https://old.example"
            settings["party_code"] = "OLD123"
            settings["party_token"] = "legacy-token"
            refuseSecureWrites = true
        }
        assertFalse(storage.store().save(PartyCredential("https://parties.example", "ABC123", "new-token")))
        assertNull(storage.settings["party_server"])
        assertNull(storage.settings["party_code"])
        assertEquals("legacy-token", storage.settings["party_token"])
        assertFalse(storage.settings.values.contains("new-token"))
    }

    @Test
    fun clearMakesCredentialUnusableEvenWhenSecureDeleteFails() {
        val storage = FakeStorage()
        val store = storage.store()
        assertTrue(store.save(PartyCredential("https://parties.example", "ABC123", "saved-token")))
        storage.refuseSecureWrites = true

        assertFalse(store.clear())
        assertNull(store.tokenFor("https://parties.example", "ABC123"))
        assertNull(storage.settings["party_server"])
        assertNull(storage.settings["party_code"])
    }

    @Test
    fun failureToRemoveLegacyMirrorFailsClosed() {
        val storage = FakeStorage().apply {
            settings["party_server"] = "https://parties.example"
            settings["party_code"] = "ABC123"
            settings["party_token"] = "legacy-token"
            secrets["party_token"] = "secure-token"
            refusedSettingKeys += "party_token"
        }
        assertNull(storage.store().tokenFor("https://parties.example", "ABC123"))
        assertEquals("legacy-token", storage.settings["party_token"])
    }

    private class FakeStorage {
        val settings = mutableMapOf<String, String>()
        val secrets = mutableMapOf<String, String>()
        val refusedSettingKeys = mutableSetOf<String>()
        var secureAvailable = true
        var refuseSecureWrites = false
        var acknowledgeWithoutWriting = false

        fun store() = PartyMembershipStore(
            readSetting = { key -> settings[key] },
            writeSetting = { key, value ->
                if (key in refusedSettingKeys) {
                    false
                } else {
                    if (value == null) settings.remove(key) else settings[key] = value
                    true
                }
            },
            readSecret = { key ->
                SecretRead(if (secureAvailable) secrets[key] else null, secureAvailable)
            },
            writeSecret = { key, value ->
                if (!secureAvailable || refuseSecureWrites) {
                    false
                } else if (acknowledgeWithoutWriting) {
                    true
                } else {
                    if (value == null) secrets.remove(key) else secrets[key] = value
                    true
                }
            },
        )
    }
}
