package com.music.bitchord.data.listentogether

import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.TextContent
import io.ktor.http.headersOf
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull

class PartyClientTest {

    @Test
    fun joinPresentsTheReclaimTokenOnlyAsBearerAuthorization() = runTest {
        lateinit var sent: HttpRequestData
        val engine = MockEngine { request ->
            sent = request
            respond(membershipJson, headers = jsonHeaders)
        }
        val http = HttpClient(engine)
        val client = PartyClient(scope = backgroundScope, client = http, localNowMs = { 0L })

        client.join(
            base = "HTTPS://Parties.Example:443/",
            code = "ABC123",
            userId = "user-pseudonym",
            deviceId = "device-pseudonym",
            displayName = "Sam",
            rejoinToken = "held-token",
        )

        assertEquals("Bearer held-token", sent.headers[HttpHeaders.Authorization])
        assertEquals("https://parties.example/api/parties/ABC123/join", sent.url.toString())
        val body = assertIs<TextContent>(sent.body).text
        assertFalse(body.contains("held-token"), "the bearer token leaked into the JSON body")
        assertFalse(sent.url.toString().contains("held-token"), "the bearer token leaked into the URL")
        http.close()
    }

    @Test
    fun firstJoinDoesNotInventAnAuthorizationHeader() = runTest {
        lateinit var sent: HttpRequestData
        val engine = MockEngine { request ->
            sent = request
            respond(membershipJson, headers = jsonHeaders)
        }
        val http = HttpClient(engine)
        val client = PartyClient(scope = backgroundScope, client = http, localNowMs = { 0L })

        client.join(
            base = "https://parties.example",
            code = "ABC123",
            userId = "user-pseudonym",
            deviceId = "device-pseudonym",
            displayName = "Sam",
        )

        assertNull(sent.headers[HttpHeaders.Authorization])
        http.close()
    }

    @Test
    fun rejoinRefusalKeepsItsStatusAndMachineReadableCode() = runTest {
        val engine = MockEngine {
            respond(
                content = """{"error":"rejoin_denied","message":"Rejoin from the app it was joined from."}""",
                status = HttpStatusCode.Unauthorized,
                headers = jsonHeaders,
            )
        }
        val http = HttpClient(engine)
        val client = PartyClient(scope = backgroundScope, client = http, localNowMs = { 0L })

        val failure = assertFailsWith<PartyException> {
            client.join(
                base = "https://parties.example",
                code = "ABC123",
                userId = "user-pseudonym",
                deviceId = "device-pseudonym",
                displayName = "Sam",
                rejoinToken = "wrong-token",
            )
        }
        assertEquals(401, failure.statusCode)
        assertEquals("rejoin_denied", failure.errorCode)
        http.close()
    }

    private companion object {
        val jsonHeaders = headersOf(HttpHeaders.ContentType, "application/json")
        const val membershipJson =
            """{"code":"ABC123","token":"new-token","you":{"memberId":"m1"},"party":{"code":"ABC123"}}"""
    }
}
