#!/bin/bash
# The DAC hardware volume, asked directly against every case in upstream's
# DacVolumeTest.kt plus the controller behaviours the app depends on. The
# mapping and the controller are pure logic — snapshot in, level out — so
# they are compiled from the app's own source and asked here through a fake
# hardware device. The Mac's real output volume is read once (never written)
# to prove the CoreAudio layer returns something sane.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
bin="$(mktemp -d)/dac-volume-verify"
xcrun swiftc -module-cache-path /tmp/bitchord-swift-module-cache -o "$bin" \
  "$repo/AppleApp/Sources/PlaybackSession/DacVolume.swift" \
  "$repo/scripts/dac-volume-verify/main.swift"
"$bin"
