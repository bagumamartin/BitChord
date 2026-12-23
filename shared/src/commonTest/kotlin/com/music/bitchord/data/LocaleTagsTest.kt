package com.music.bitchord.data

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * [LocaleTags], the single place that knows zh-Hant / zh-Hans and maps the
 * app's language tag to the wire forms YouTube wants.
 *
 * The behaviours worth pinning are the ones a listener would notice: a
 * Chinese listener's script reaching the wire as the region tag YouTube
 * understands, a German listener's region coming from the device rather than
 * being guessed as US from the language alone, and search sending no `gl`
 * for non-Chinese so YouTube places the listener by connection.
 */
class LocaleTagsTest {

    // ---- normalizeAppTag ----------------------------------------------------

    @Test
    fun `bare language normalizes to itself`() {
        assertEquals("en", LocaleTags.normalizeAppTag("en"))
        assertEquals("de", LocaleTags.normalizeAppTag("de"))
        assertEquals("ja", LocaleTags.normalizeAppTag("ja"))
    }

    @Test
    fun `region subtag drops to base language`() {
        assertEquals("en", LocaleTags.normalizeAppTag("en-US"))
        assertEquals("de", LocaleTags.normalizeAppTag("de-DE"))
        assertEquals("fr", LocaleTags.normalizeAppTag("fr_CA"))
    }

    @Test
    fun `chinese script tags are preserved`() {
        assertEquals(LocaleTags.ZH_HANT, LocaleTags.normalizeAppTag("zh-Hant"))
        assertEquals(LocaleTags.ZH_HANS, LocaleTags.normalizeAppTag("zh-Hans"))
        assertEquals(LocaleTags.ZH_HANT, LocaleTags.normalizeAppTag("zh-TW"))
        assertEquals(LocaleTags.ZH_HANT, LocaleTags.normalizeAppTag("zh-HK"))
        assertEquals(LocaleTags.ZH_HANS, LocaleTags.normalizeAppTag("zh-CN"))
        assertEquals(LocaleTags.ZH_HANS, LocaleTags.normalizeAppTag("zh-SG"))
    }

    @Test
    fun `bare zh defaults to simplified`() {
        assertEquals(LocaleTags.ZH_HANS, LocaleTags.normalizeAppTag("zh"))
    }

    @Test
    fun `legacy language codes are fixed`() {
        assertEquals("he", LocaleTags.normalizeAppTag("iw"))
        assertEquals("id", LocaleTags.normalizeAppTag("in"))
        assertEquals("yi", LocaleTags.normalizeAppTag("ji"))
    }

    @Test
    fun `null and blank fall back to en`() {
        assertEquals("en", LocaleTags.normalizeAppTag(null))
        assertEquals("en", LocaleTags.normalizeAppTag(""))
        assertEquals("en", LocaleTags.normalizeAppTag("   "))
    }

    // ---- ytHl ---------------------------------------------------------------

    @Test
    fun `ytHl maps script tags to region wire forms`() {
        assertEquals("zh-TW", LocaleTags.ytHl("zh-Hant"))
        assertEquals("zh-CN", LocaleTags.ytHl("zh-Hans"))
    }

    @Test
    fun `ytHl passes base language through`() {
        assertEquals("en", LocaleTags.ytHl("en"))
        assertEquals("de", LocaleTags.ytHl("de"))
        assertEquals("ja", LocaleTags.ytHl("ja"))
    }

    // ---- ytGl ---------------------------------------------------------------

    @Test
    fun `ytGl guesses from language when no region is known`() {
        assertEquals("US", LocaleTags.ytGl("en", null))
        assertEquals("US", LocaleTags.ytGl("de", null))
        assertEquals("TW", LocaleTags.ytGl("zh-Hant", null))
        assertEquals("SG", LocaleTags.ytGl("zh-Hans", null))
    }

    @Test
    fun `ytGl prefers the device region for non-Chinese`() {
        assertEquals("DE", LocaleTags.ytGl("de", "DE"))
        assertEquals("JP", LocaleTags.ytGl("ja", "JP"))
        assertEquals("BR", LocaleTags.ytGl("pt", "BR"))
        assertEquals("US", LocaleTags.ytGl("en", "US"))
    }

    @Test
    fun `ytGl keeps the script region for Chinese regardless of device`() {
        // The script picks the catalogue, so a zh-Hant listener in the US
        // still gets TW, not US.
        assertEquals("TW", LocaleTags.ytGl("zh-Hant", "US"))
        assertEquals("SG", LocaleTags.ytGl("zh-Hans", "US"))
    }

    @Test
    fun `ytGl ignores malformed region codes`() {
        assertEquals("US", LocaleTags.ytGl("de", ""))
        assertEquals("US", LocaleTags.ytGl("de", "D"))
        assertEquals("US", LocaleTags.ytGl("de", "DEU"))
        assertEquals("US", LocaleTags.ytGl("de", "  "))
    }

    // ---- ytSearchGl ---------------------------------------------------------

    @Test
    fun `search sends no gl for non-Chinese`() {
        assertNull(LocaleTags.ytSearchGl("en"))
        assertNull(LocaleTags.ytSearchGl("de"))
        assertNull(LocaleTags.ytSearchGl("ja"))
    }

    @Test
    fun `search keeps gl for Chinese`() {
        assertEquals("TW", LocaleTags.ytSearchGl("zh-Hant"))
        assertEquals("SG", LocaleTags.ytSearchGl("zh-Hans"))
    }

    // ---- acceptLanguage -----------------------------------------------------

    @Test
    fun `acceptLanguage for English`() {
        assertEquals("en-US,en;q=0.9", LocaleTags.acceptLanguage("en"))
    }

    @Test
    fun `acceptLanguage for Chinese scripts`() {
        assertTrue(LocaleTags.acceptLanguage("zh-Hant").startsWith("zh-TW"))
        assertTrue(LocaleTags.acceptLanguage("zh-Hans").startsWith("zh-CN"))
    }

    @Test
    fun `acceptLanguage for other languages leads with the base`() {
        assertTrue(LocaleTags.acceptLanguage("de").startsWith("de,"))
        assertTrue(LocaleTags.acceptLanguage("ja").startsWith("ja,"))
    }

    // ---- sameLanguageScriptAware --------------------------------------------

    @Test
    fun `script-aware equality distinguishes Chinese scripts`() {
        assertTrue(LocaleTags.sameLanguageScriptAware("zh-Hant", "zh-TW"))
        assertTrue(LocaleTags.sameLanguageScriptAware("zh-Hans", "zh-CN"))
        assertTrue(!LocaleTags.sameLanguageScriptAware("zh-Hant", "zh-Hans"))
        assertTrue(LocaleTags.sameLanguageScriptAware("en-US", "en"))
        assertTrue(LocaleTags.sameLanguageScriptAware("de-DE", "de"))
    }
}
