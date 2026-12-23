#!/bin/bash
# The Discord audio-quality line, asked directly against every case in
# upstream's DiscordAudioQualityTest.kt. The line is pure logic — codec in,
# string out — so it is compiled from the app's own source and asked here.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
bin="$(mktemp -d)/discord-quality-verify"
xcrun swiftc -module-cache-path /tmp/bitchord-swift-module-cache -o "$bin" \
  "$repo/AppleApp/Sources/PlaybackSession/DiscordAudioQuality.swift" \
  "$repo/scripts/discord-quality-verify/main.swift"
"$bin"
