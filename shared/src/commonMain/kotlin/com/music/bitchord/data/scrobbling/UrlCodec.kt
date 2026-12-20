package com.music.bitchord.data.scrobbling

/**
 * `URLEncoder`-style percent-encoding in pure Kotlin.
 *
 * Both the Resonance path segments and Last.fm's form body need the same
 * encoding upstream gets from `java.net.URLEncoder`: alphanumerics and
 * `. - * _` pass through, a space becomes `+`, and every other byte goes out
 * as `%XX` (uppercase hex) of its UTF-8 form. Keeping one implementation here
 * means the signature base Last.fm signs and the bytes actually posted can
 * never drift apart, and the path segment a Resonance username occupies is
 * encoded the same way on every platform.
 */
internal object UrlCodec {
    private const val HEX = "0123456789ABCDEF"
    private const val ALLOWED =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-*_"

    fun encode(value: String): String =
        buildString {
            for (byte in value.encodeToByteArray()) {
                val c = byte.toInt() and 0xFF
                when {
                    c < 128 && ALLOWED.indexOf(c.toChar()) >= 0 -> append(c.toChar())
                    c == 0x20 -> append('+')
                    else -> {
                        append('%')
                        append(HEX[c ushr 4])
                        append(HEX[c and 0x0F])
                    }
                }
            }
        }
}
