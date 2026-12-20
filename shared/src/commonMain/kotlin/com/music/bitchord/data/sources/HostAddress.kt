package com.music.bitchord.data.sources

import io.ktor.http.Url

/**
 * What an address written into a URL actually is, classified without touching
 * DNS — port of the address half of upstream
 * `data/sources/module/ModuleSandboxPolicy.kt` and
 * `data/sources/CleartextPolicy.kt`.
 *
 * A host *name* says nothing about where it points, so every rule here judges
 * the address as written: IP literals are parsed directly (never resolved),
 * and a name is only ever classified by what it literally is — `localhost`, a
 * `.local` suffix. Anything that needs DNS to answer is deliberately not
 * answered here; the policies built on this file say so in their own docs.
 *
 * No `java.net.InetAddress` exists in common Kotlin, so the parsing is done
 * here by hand: dotted-quad IPv4 and colon-bearing IPv6, including `::`
 * compression, embedded IPv4 and IPv4-mapped IPv6 (`::ffff:192.168.1.1`).
 */
internal object HostAddress {

    enum class Class { PUBLIC, LOOPBACK, PRIVATE, LINK_LOCAL, UNSPECIFIED }

    /** The host part of [url], lowercased and without brackets, or null. */
    fun hostOf(url: String): String? = runCatching {
        Url(url.trim()).host.takeIf { it.isNotBlank() }
    }.getOrNull()?.let { normalizeHost(it) }

    /** Lowercase, no brackets, no trailing dot: the form every comparison uses. */
    fun normalizeHost(host: String): String =
        host.trim().lowercase().removePrefix("[").removeSuffix("]").trimEnd('.')

    /**
     * [host] as raw address bytes when it is an IP literal, else null. Never
     * touches DNS: only dotted-quad IPv4 and colon-bearing IPv6 forms are
     * parsed, so a domain like `fdroid.org` is a name, not an fc00::/7 address.
     */
    fun ipLiteral(host: String): ByteArray? {
        val h = normalizeHost(host)
        return when {
            h.contains(':') -> parseIpv6(h)
            IPV4_LITERAL.matches(h) -> parseIpv4(h)
            else -> null
        }
    }

    /** The class of [host] when it is an IP literal, else null. */
    fun classOf(host: String): Class? = ipLiteral(host)?.let(::classOfBytes)

    fun classOfBytes(bytes: ByteArray): Class =
        if (bytes.size == 4) classOfIpv4(bytes) else classOfIpv6(bytes)

    /** Loopback, private (RFC 1918 / ULA), CGNAT or unspecified. */
    fun isPrivateBytes(bytes: ByteArray): Boolean = when (classOfBytes(bytes)) {
        Class.LOOPBACK, Class.PRIVATE, Class.UNSPECIFIED -> true
        else -> false
    }

    /** 169.254.0.0/16 and fe80::/10 — cloud metadata lives here, and it is never reachable. */
    fun isLinkLocalBytes(bytes: ByteArray): Boolean = classOfBytes(bytes) == Class.LINK_LOCAL

    /** `localhost`, `*.localhost`, or an IP literal that is loopback/private/unspecified. */
    fun isLocalOrPrivateHost(host: String): Boolean {
        val h = normalizeHost(host)
        if (h == "localhost" || h.endsWith(".localhost")) return true
        return ipLiteral(h)?.let(::isPrivateBytes) ?: false
    }

    fun isLinkLocalHost(host: String): Boolean =
        ipLiteral(host)?.let(::isLinkLocalBytes) ?: false

    /**
     * This machine, an address on the local network, or a `.local` (mDNS) name
     * such as `nas.local`, which only ever resolves on the local network. Never
     * a public host, and never link-local.
     */
    fun isLocalNetworkHost(host: String): Boolean {
        val h = normalizeHost(host)
        if (h.endsWith(".local") && ipLiteral(h) == null) return true
        return isLocalOrPrivateHost(h) && !isLinkLocalHost(h)
    }

    // ── Parsing ───────────────────────────────────────────────────────────

    private fun parseIpv4(host: String): ByteArray? {
        val parts = host.split('.')
        if (parts.size != 4) return null
        val bytes = ByteArray(4)
        for (i in 0..3) {
            val part = parts[i]
            if (part.isEmpty() || part.length > 3 || part.any { !it.isDigit() }) return null
            val value = part.toIntOrNull() ?: return null
            if (value !in 0..255) return null
            bytes[i] = value.toByte()
        }
        return bytes
    }

    /**
     * Colon-bearing IPv6, with `::` compression and an optional embedded IPv4
     * tail. Returns the 16 bytes, or null when the text is not a literal.
     */
    private fun parseIpv6(host: String): ByteArray? {
        var h = host
        var ipv4Tail: ByteArray? = null
        val lastColon = h.lastIndexOf(':')
        val tail = h.substring(lastColon + 1)
        if (tail.contains('.')) {
            ipv4Tail = parseIpv4(tail) ?: return null
            // The IPv4 tail occupies the last 32 bits; two zero groups stand in
            // for it while the group count is worked out.
            h = h.substring(0, lastColon + 1) + "0:0"
        }
        val halves = h.split("::")
        if (halves.size > 2) return null
        val head = halves[0].split(':').filter { it.isNotEmpty() }
        val tailGroups = if (halves.size == 2) halves[1].split(':').filter { it.isNotEmpty() } else emptyList()
        if ((head + tailGroups).any { !HEX_GROUP.matches(it) }) return null
        val missing = 8 - head.size - tailGroups.size
        if (halves.size == 1 && missing != 0) return null
        if (halves.size == 2 && missing < 1) return null
        val groups = head + List(missing) { "0" } + tailGroups
        val bytes = ByteArray(16)
        for (i in groups.indices) {
            val value = groups[i].toInt(16)
            bytes[i * 2] = (value shr 8).toByte()
            bytes[i * 2 + 1] = value.toByte()
        }
        if (ipv4Tail != null) ipv4Tail.copyInto(bytes, destinationOffset = 12)
        return bytes
    }

    private fun classOfIpv4(b: ByteArray): Class {
        val first = b[0].toInt() and 0xff
        val second = b[1].toInt() and 0xff
        return when {
            first == 127 -> Class.LOOPBACK
            first == 0 -> Class.UNSPECIFIED // 0.0.0.0/8
            first == 10 -> Class.PRIVATE
            first == 172 && second in 16..31 -> Class.PRIVATE
            first == 192 && second == 168 -> Class.PRIVATE
            first == 100 && second in 64..127 -> Class.PRIVATE // 100.64.0.0/10 CGNAT, Tailscale among them
            first == 169 && second == 254 -> Class.LINK_LOCAL
            else -> Class.PUBLIC
        }
    }

    private fun classOfIpv6(b: ByteArray): Class {
        // IPv4-mapped (::ffff:0:0/96) is classified by the IPv4 address it carries.
        if (b.copyOfRange(0, 10).all { it == 0.toByte() } &&
            b[10] == 0xff.toByte() && b[11] == 0xff.toByte()
        ) {
            return classOfIpv4(b.copyOfRange(12, 16))
        }
        val first = b[0].toInt() and 0xff
        val second = b[1].toInt() and 0xff
        return when {
            b.all { it == 0.toByte() } -> Class.UNSPECIFIED // ::
            b.copyOfRange(0, 15).all { it == 0.toByte() } && b[15] == 1.toByte() -> Class.LOOPBACK // ::1
            first == 0xfe && (second and 0xc0) == 0x80 -> Class.LINK_LOCAL // fe80::/10
            (first and 0xfe) == 0xfc -> Class.PRIVATE // fc00::/7 unique-local
            else -> Class.PUBLIC
        }
    }

    private val IPV4_LITERAL = Regex("""\d{1,3}(\.\d{1,3}){3}""")
    private val HEX_GROUP = Regex("""[0-9a-fA-F]{1,4}""")
}
