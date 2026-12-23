package com.music.bitchord.data

/**
 * Single place that knows zh-Hant / zh-Hans.
 *
 * Internally the app stores and compares full script tags ("zh-Hant",
 * "zh-Hans"). On the wire each service gets the dialect it understands:
 * YouTube / Google Translate want region tags ("zh-TW" / "zh-CN").
 *
 * Port of upstream `LocaleTags.kt` (jvmSharedMain) for commonMain: the
 * upstream reads `java.util.Locale`, which commonMain does not have, so the
 * language base is taken by string surgery on the tag rather than through
 * the JDK's locale data. The tags this app handles are well-known enough
 * that the base language is always the first subtag.
 */
object LocaleTags {
    const val ZH_HANT = "zh-Hant"
    const val ZH_HANS = "zh-Hans"
    const val ZH_TW_WIRE = "zh-TW"
    const val ZH_CN_WIRE = "zh-CN"

    /**
     * Normalize any incoming tag ("zh_TW", "zh-HK", "zh", "zh-Hant-TW", ...)
     * to "zh-Hant" / "zh-Hans" / base language. Bare "zh" stays "zh-Hans"
     * because every existing zh catalogue is Simplified.
     */
    fun normalizeAppTag(raw: String?): String {
        val tag = raw?.trim()?.replace('_', '-')?.takeIf { it.isNotBlank() } ?: return "en"
        val lower = tag.lowercase()
        if (lower.startsWith("zh")) {
            // Explicit script wins.
            if ("hant" in lower) return ZH_HANT
            if ("hans" in lower) return ZH_HANS
            // Region implies script.
            if ("tw" in lower || "hk" in lower || "mo" in lower) return ZH_HANT
            if ("cn" in lower || "sg" in lower || "my" in lower) return ZH_HANS
            // Bare "zh" (or "zh-Latn" etc.): existing catalogues are Simplified.
            return ZH_HANS
        }
        // Other languages: base language only ("en-US" -> "en"), with legacy fixes.
        val base = lower.substringBefore('-').ifBlank { "en" }
        return when (base) {
            "iw" -> "he"
            "in" -> "id"
            "ji" -> "yi"
            else -> base
        }
    }

    /** What YouTube Music wants as `hl` / Innertube context hl. */
    fun ytHl(appTag: String): String {
        val norm = normalizeAppTag(appTag)
        return when (norm) {
            ZH_HANT -> ZH_TW_WIRE
            ZH_HANS -> ZH_CN_WIRE
            else -> norm.substringBefore('-')
        }
    }

    /** Geo for Innertube context gl, guessed from the language alone. */
    fun ytGl(appTag: String): String {
        return when (normalizeAppTag(appTag)) {
            ZH_HANT -> "TW"
            ZH_HANS -> "SG"
            else -> "US"
        }
    }

    /** Geo for Innertube context gl, taken from the device region when the
     *  app language does not imply one. [regionCode] is the ISO country code
     *  from the device locale (e.g. "DE", "JP"), or null when unknown. */
    fun ytGl(appTag: String, regionCode: String?): String {
        val fromLang = ytGl(appTag)
        // Chinese script picks the catalogue, so the language's own region wins.
        if (normalizeAppTag(appTag).let { it == ZH_HANT || it == ZH_HANS }) return fromLang
        // Otherwise the device's real region is the better signal: a German
        // listener in Germany gets DE, not the US guess the language alone makes.
        val region = regionCode?.trim()?.uppercase()?.takeIf { it.length == 2 }
        return region ?: fromLang
    }

    /**
     * The `gl` a search is ranked for, or null to send none.
     *
     * Not [ytGl]: that is a guess from the language alone, so every listener
     * not reading Chinese was ranked as if in the US. With no `gl` YouTube
     * takes the region from the connection, which is where the browser's own
     * `GL` comes from. The Chinese tags keep theirs: there the script is what
     * picks the catalogue.
     */
    fun ytSearchGl(appTag: String): String? = when (normalizeAppTag(appTag)) {
        ZH_HANT, ZH_HANS -> ytGl(appTag)
        else -> null
    }

    fun acceptLanguage(appTag: String): String {
        return when (normalizeAppTag(appTag)) {
            ZH_HANT -> "zh-TW,zh-Hant;q=0.9,zh;q=0.8,en-US;q=0.7,en;q=0.6"
            ZH_HANS -> "zh-CN,zh-Hans;q=0.9,zh;q=0.8,en-US;q=0.7,en;q=0.6"
            "en" -> "en-US,en;q=0.9"
            else -> {
                val base = normalizeAppTag(appTag).substringBefore('-')
                "$base,en-US;q=0.8,en;q=0.7"
            }
        }
    }

    /** Script-aware equality: zh-Hant != zh-Hans != zh, unlike base-language compare. */
    fun sameLanguageScriptAware(first: String, second: String): Boolean {
        fun canon(tag: String): String {
            val t = tag.trim().replace('_', '-')
            val lower = t.lowercase()
            if (lower.startsWith("zh")) {
                if ("tw" in lower || "hant" in lower || "hk" in lower || "mo" in lower) return "zh-hant"
                if ("cn" in lower || "hans" in lower || "sg" in lower) return "zh-hans"
                return "zh"
            }
            return lower.substringBefore('-').ifBlank { "en" }
        }
        return canon(first) == canon(second)
    }

    fun isChineseTag(tag: String): Boolean =
        tag.trim().replace('_', '-').lowercase().startsWith("zh")
}
