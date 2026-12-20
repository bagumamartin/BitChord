package com.music.bitchord.data.innertube

import com.music.bitchord.data.auth.YouTubeProfile
import com.music.bitchord.data.model.Account
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json

/**
 * Swift-facing bridge for the signed-in account info.
 */
object AccountBridge {

    private val bridgeScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val json = Json { ignoreUnknownKeys = true }

    fun interface AccountCallback {
        fun onResult(json: String?, message: String?)
    }

    fun account(callback: AccountCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                check(Innertube.cookie != null) { "Sign in to view your account" }
                Innertube.ensureSessionScope()
                val response = Innertube.accountMenu()
                Innertube.checkSession(generation)
                val account = InnertubeParser.parseAccount(response)
                if (account != null) {
                    callback.onResult(
                        json.encodeToString(Account.serializer(), account),
                        null,
                    )
                } else {
                    callback.onResult(null, "Not signed in")
                }
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }

    /**
     * Every YouTube identity under the signed-in Google account — the personal
     * channel and any brand channels — as a JSON array of [YouTubeProfile].
     *
     * This is the discovery call the sign-in flow makes after the session is
     * validated: the shell and the account menu can only ever report the
     * default channel, so without this a Google account with brand channels
     * would only ever offer one identity. The caller merges the result into
     * the stored account's profile list.
     *
     * Answers an empty array rather than an error when the account has a
     * single channel and the endpoint returns nothing useful — the caller
     * already has that channel from the sign-in capture.
     */
    fun channelList(callback: AccountCallback) {
        val generation = Innertube.sessionGeneration
        bridgeScope.launch {
            try {
                Innertube.checkSession(generation)
                check(Innertube.cookie != null) { "Sign in to view your channels" }
                Innertube.ensureSessionScope()
                val response = Innertube.accountsList()
                Innertube.checkSession(generation)
                val profiles = InnertubeParser.parseAccountsList(response)
                callback.onResult(
                    json.encodeToString(ListSerializer(YouTubeProfile.serializer()), profiles),
                    null,
                )
            } catch (e: Throwable) {
                callback.onResult(null, e.message ?: e.toString())
            }
        }
    }
}
