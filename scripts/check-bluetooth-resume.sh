#!/bin/bash
# Bluetooth auto-resume policy, with fake inputs.
#
# The decision of whether a newly-connected Bluetooth output should resume
# playback is pure arithmetic on a snapshot of the player state — the setting,
# the pause cause, whether a track is loaded, and the platform guards. This
# compiles the real policy and pins the rules that are easy to get wrong:
# a user pause blocks the resume, a route-disconnect pause does not, and the
# party/Connect/interruption guards each independently block it.
#
# Run: scripts/check-bluetooth-resume.sh
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"

bin="$(mktemp -d)/bluetooth-resume-verify"
xcrun swiftc -O -module-cache-path /tmp/bitchord-swift-module-cache -o "$bin" \
  "$repo/AppleApp/Sources/PlaybackSession/BluetoothResumePolicy.swift" \
  "$here/bluetooth-resume-verify/main.swift" || exit 2

exec "$bin"
