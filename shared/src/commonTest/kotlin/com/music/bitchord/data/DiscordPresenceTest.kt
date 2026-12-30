package com.music.bitchord.data

import com.music.bitchord.data.discord.DiscordBridge
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class DiscordPresenceTest {
    private fun activity(artwork: String?, quality: String?): JsonObject =
        Json.parseToJsonElement(
            DiscordBridge.presencePayload("A \"quoted\" title", "Artist", null, 1_000, 200_000, 1f, "id", artwork, quality),
        ).jsonObject["d"]!!.jsonObject["activities"]!!.jsonArray.single().jsonObject

    @Test
    fun `the card carries the cover and the quality as its caption`() {
        val activity = activity("mp:external/abc", "Lossless · FLAC")
        val assets = assertNotNull(activity["assets"]).jsonObject
        assertEquals("mp:external/abc", assets["large_image"]!!.jsonPrimitive.content)
        assertEquals("Lossless · FLAC", assets["large_text"]!!.jsonPrimitive.content)
        assertNotNull(activity["application_id"])
    }

    @Test
    fun `a card with neither is still a whole payload`() {
        val activity = activity(null, null)
        assertNull(activity["assets"])
        assertNotNull(activity["application_id"])
    }

    @Test
    fun `covers are asked for at a size every upload has`() {
        assertEquals("https://i.ytimg.com/vi/x/hqdefault.jpg", DiscordBridge.artworkFor("https://i.ytimg.com/vi/x/maxresdefault.jpg?sqp=1"))
        assertEquals("https://i.ytimg.com/vi/x/hqdefault.jpg?sqp=1", DiscordBridge.artworkFor("https://i.ytimg.com/vi/x/hqdefault.jpg?sqp=1"))
        assertEquals("https://lh3.googleusercontent.com/a=w480-h480-l90", DiscordBridge.artworkFor("https://lh3.googleusercontent.com/a=w60-h60-l90"))
        assertNull(DiscordBridge.artworkFor("file:///cover.jpg"))
        assertNull(DiscordBridge.artworkFor(null))
    }

    @Test
    fun `an answer without a path is no cover`() {
        assertEquals("mp:external/a/b.jpg", DiscordBridge.externalAsset("""[{"url":"u","external_asset_path":"external/a/b.jpg"}]"""))
        assertNull(DiscordBridge.externalAsset("""{"message":"401: Unauthorized","code":0}"""))
        assertNull(DiscordBridge.externalAsset("[]"))
    }

    @Test
    fun `it presents itself as the browser that signed in`() {
        val payload = DiscordBridge.identifyPayload("token")
        assertTrue("\"browser\":\"Safari\"" in payload)
        assertTrue("Discord Client" !in payload)
        Json.parseToJsonElement(payload)
    }
}
