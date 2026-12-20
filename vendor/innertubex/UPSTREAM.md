# InnerTubeX Apple integration

Source: https://github.com/MetrolistGroup/innertubex
Pinned revision: 8d6cfd71e7342a3b6741a382d9fc6edf92a1fdde (v0.14.0)

`src/` contains upstream's `commonMain`, `nativeMain`, `commonTest` and
`nativeTest` trees at that revision, with BitChord's Apple playback adaptations
retained:

- `ContentHints` carries `maxAudioKbps` and `audioCodecPreference`; direct,
  cipher and SABR selection enforce the exact bitrate ceiling and codec policy.
- Authenticated HIGH-quality extraction routes through login-capable clients
  even when the caller has not independently confirmed Premium entitlement.
- The shared Apple video resolver sets `allowWebmVideo = false` and retains its
  own ready-URL, non-muxed AVC/MP4 and 1080p checks for AVPlayer.

Upstream's Android, JVM and Windows source sets are not copied. `LICENSE`,
`README.md`, `SECURITY.md` and `CHANGELOG.md` are upstream's.

The local `build.gradle.kts` is the platform adapter. It adds macOS arm64
alongside upstream's iOS targets, leaves out the Android/JVM targets and
publishing plugins, and takes QuackJS from `vendor/quackjs` because upstream
publishes no macOS arm64 artifact of it. The v0.14.0 upstream dependency baseline
is Kotlin 2.5.0, Ktor 3.6.2 and kotlinx.serialization 1.13.0; dependency-file
changes are managed separately from this source import. QuackJS remains 0.1.4.

Player-script work (signature and `n` transforms) runs in QuackJS, a
pure-Kotlin interpreter, on upstream's own large-stack native threads
(`CipherDispatcher.native.kt`). The JavaScriptCore adapter this directory
carried for the earlier EJS solver is gone with that solver.

BitChord supplies upstream's visitor-bound player-request token and video-bound
streaming-data token through an isolated WKWebView. Challenge HTTP uses a public,
cookie-free client; web rendering blocks network loads, matching upstream.

To update: replace `src/` and the four upstream documents from the new tag,
reapply the adaptations above, move the pin, match Ktor and kotlinx versions to
upstream's `gradle/libs.versions.toml` in the separately owned build files, check
whether the QuackJS pin moved, then run `:innertubex:macosArm64Test` and
`:shared:macosArm64Test`.
