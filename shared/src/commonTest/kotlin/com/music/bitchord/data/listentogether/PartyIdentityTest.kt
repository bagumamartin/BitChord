package com.music.bitchord.data.listentogether

import com.music.bitchord.data.settings.InstallId
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Identity derivation and the local install-id contract, without real settings. */
class PartyIdentityTest {

    private fun identity(
        installId: String = "install-1",
        serverBase: String = SERVER,
        secret: String? = "secret",
        nickname: String = "Sam",
        accountName: String? = null,
        accountEmail: String? = null,
        accountAvatarUrl: String? = null,
        accountId: String? = null,
        profileId: String? = null,
    ): PartyIdentity = assertNotNull(
        PartyIdentityFactory.resolve(
            installId = installId,
            serverBase = serverBase,
            pseudonymSecret = secret,
            nickname = nickname,
            accountName = accountName,
            accountEmail = accountEmail,
            accountAvatarUrl = accountAvatarUrl,
            accountId = accountId,
            profileId = profileId,
        )
    )

    // ---- The install -------------------------------------------------------

    @Test
    fun `two installs are two devices`() {
        val one = identity(installId = InstallId.mint())
        val two = identity(installId = InstallId.mint())
        assertNotEquals(one.deviceId, two.deviceId)
    }

    @Test
    fun `a stored device id is reused rather than a new one being minted`() {
        val stored = mutableListOf<String>()
        val id = InstallId.reuseOrMint(
            stored = "already-here",
            mint = { "freshly-made" },
            persist = { stored += it },
        )
        assertEquals("already-here", id)
        assertTrue(stored.isEmpty(), "a stored id must not be written back")
    }

    @Test
    fun `a blank stored id is replaced and the replacement is written out`() {
        val stored = mutableListOf<String>()
        val id = InstallId.reuseOrMint(stored = "   ", mint = { "freshly-made" }, persist = { stored += it })
        assertEquals("freshly-made", id)
        assertEquals(listOf("freshly-made"), stored)
    }

    @Test
    fun `a missing stored id is minted once and written out`() {
        val stored = mutableListOf<String>()
        val id = InstallId.reuseOrMint(stored = null, mint = { "freshly-made" }, persist = { stored += it })
        assertEquals("freshly-made", id)
        assertEquals(listOf("freshly-made"), stored)
    }

    @Test
    fun `a minted device id is a version 4 uuid`() {
        val uuid = Regex("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
        repeat(40) { assertTrue(uuid.matches(InstallId.mint()), "not a version 4 UUID") }
    }

    @Test
    fun `two mints do not collide`() {
        val ids = List(200) { InstallId.mint() }
        assertEquals(ids.size, ids.toSet().size, "a mint that repeats would collide two installs")
    }

    // ---- Server-scoped pseudonyms -----------------------------------------

    @Test
    fun `the same install account and server are stable across calls`() {
        val first = identity(accountEmail = "sam@example.com")
        val again = identity(accountEmail = "sam@example.com")
        assertEquals(first.userId, again.userId)
        assertEquals(first.deviceId, again.deviceId)
    }

    @Test
    fun `the derivation matches the upstream subject construction`() {
        val value = identity(accountEmail = "Sam@Example.com")
        assertEquals(
            PartyPseudonyms.derive("secret", SERVER, "user:sam@example.com:"),
            value.userId,
        )
        assertEquals(
            PartyPseudonyms.derive("secret", SERVER, "device:install-1"),
            value.deviceId,
        )
    }

    @Test
    fun `account and profile ids use the exact upstream subject`() {
        val value = identity(
            accountId = "a",
            profileId = "profile",
            accountEmail = "not-the-subject@example.com",
        )
        assertEquals(
            PartyPseudonyms.derive("secret", SERVER, "user:a:profile"),
            value.userId,
        )
    }

    @Test
    fun `the account email is not what reaches the server`() {
        val value = identity(nickname = "", accountEmail = "sam@example.com")
        assertFalse(value.userId.contains("sam"), "the raw account leaked: ${value.userId}")
        assertFalse(value.userId.contains("example"), "the raw account leaked: ${value.userId}")
        assertFalse(value.deviceId.contains("install"), "the raw install id leaked: ${value.deviceId}")
    }

    @Test
    fun `the case of an account does not change who it is`() {
        val lower = identity(accountEmail = "sam@example.com")
        val upper = identity(accountEmail = "Sam@Example.com")
        assertEquals(lower.userId, upper.userId)
    }

    @Test
    fun `two servers cannot correlate the same install or account`() {
        val one = identity(serverBase = "https://a.example", accountEmail = "sam@example.com")
        val two = identity(serverBase = "https://b.example", accountEmail = "sam@example.com")
        assertNotEquals(one.userId, two.userId)
        assertNotEquals(one.deviceId, two.deviceId)
    }

    @Test
    fun `different install secrets produce different pseudonyms`() {
        val one = identity(secret = "secret-one", accountEmail = "sam@example.com")
        val two = identity(secret = "secret-two", accountEmail = "sam@example.com")
        assertNotEquals(one.userId, two.userId)
        assertNotEquals(one.deviceId, two.deviceId)
    }

    @Test
    fun `an absent account still gets stable nonblank ids`() {
        val first = identity(nickname = "Sam")
        val again = identity(nickname = "Sam")
        assertTrue(first.userId.isNotBlank())
        assertTrue(first.deviceId.isNotBlank())
        assertEquals(first.userId, again.userId)
        assertEquals(first.deviceId, again.deviceId)
    }

    @Test
    fun `two accounts stay distinct on one server`() {
        val one = identity(accountEmail = "one@example.com")
        val two = identity(accountEmail = "two@example.com")
        assertNotEquals(one.userId, two.userId)
    }

    @Test
    fun `both ids fit the existing wire fields`() {
        val value = identity()
        assertEquals(32, value.userId.length)
        assertEquals(32, value.deviceId.length)
    }

    @Test
    fun `missing secure identity inputs fail closed`() {
        assertNull(PartyIdentityFactory.resolve("install-1", SERVER, null, "Sam"))
        assertNull(PartyIdentityFactory.resolve("install-1", SERVER, "  ", "Sam"))
        assertNull(PartyIdentityFactory.resolve(" ", SERVER, "secret", "Sam"))
        assertNull(PartyIdentityFactory.resolve("install-1", " ", "secret", "Sam"))
    }

    // ---- The name ----------------------------------------------------------

    @Test
    fun `a chosen nickname is the name used`() {
        val value = identity(nickname = "  Sam  ", accountName = "Sam Smith")
        assertEquals("Sam", value.displayName)
    }

    @Test
    fun `without a nickname the account name is used`() {
        val value = identity(
            nickname = "   ", accountName = "Sam Smith", accountEmail = "sam@example.com",
        )
        assertEquals("Sam Smith", value.displayName)
    }

    @Test
    fun `without either the part of the email before the at sign is used`() {
        val value = identity(nickname = "", accountEmail = "sam@example.com")
        assertEquals("sam", value.displayName)
    }

    @Test
    fun `with nothing at all there is still a name to show`() {
        assertEquals(PartyIdentityFactory.FALLBACK_NAME, identity(nickname = "").displayName)
    }

    @Test
    fun `a name is bounded because every other device renders it`() {
        val value = identity(nickname = "x".repeat(500))
        assertEquals(PartyIdentityFactory.MAX_NAME_LENGTH, value.displayName.length)
    }

    // ---- The face ----------------------------------------------------------

    @Test
    fun `an https avatar is carried`() {
        val value = identity(accountAvatarUrl = "https://example.com/a.jpg")
        assertEquals("https://example.com/a.jpg", value.avatarUrl)
    }

    @Test
    fun `an avatar that is not a web address is refused`() {
        listOf("file:///etc/passwd", "data:image/png;base64;AAAA", "javascript:alert(1)", "httpx://evil.test/a.png")
            .forEach { candidate ->
                val value = identity(accountAvatarUrl = candidate)
                assertNull(value.avatarUrl, "accepted $candidate")
            }
    }

    private companion object {
        const val SERVER = "https://parties.example"
    }
}
