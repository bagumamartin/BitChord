package com.music.bitchord.data.listentogether

import com.music.bitchord.data.crypto.HmacSha256

/**
 * Derives the identifiers sent to one party server from a local secret and that
 * server's canonical base URL. A device/account keeps a stable identity on one
 * server for rejoin, while two servers cannot compare identifiers to link it.
 *
 * This is the upstream 1.11.1 construction: HMAC-SHA-256 over length-framed
 * version, canonical server and subject fields, truncated to the existing
 * 32-character wire field. These are pseudonyms, not authentication.
 */
internal object PartyPseudonyms {
    private const val VERSION = "bit-chord/party-pseudonym/v1"

    fun derive(secret: String, serverBase: String, subject: String): String {
        val message = field(VERSION) + field(canonicalServer(serverBase)) + field(subject)
        return HmacSha256.bytes(
            key = secret.encodeToByteArray(),
            message = message.encodeToByteArray(),
        ).toHex().take(32)
    }

    internal fun canonicalServer(raw: String): String {
        val fallback = raw.trim().trimEnd('/').lowercase()
        return ServerUrl.parseAndNormalize(raw).normalizedOrNull
            ?.takeIf { it.isNotEmpty() }
            ?: fallback
    }

    private fun field(value: String): String = "${value.length}:$value"

    private fun ByteArray.toHex(): String = joinToString("") { byte ->
        val value = byte.toInt() and 0xFF
        HEX[value ushr 4].toString() + HEX[value and 0x0F]
    }

    private const val HEX = "0123456789abcdef"
}
