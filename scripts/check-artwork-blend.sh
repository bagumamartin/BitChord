#!/bin/bash
# The Now Playing artwork blend: the pure progress machine, driven through the
# shapes a real Automix fade takes — the handoff's playhead reset, ordinary
# ticks, a pause, and the seeks that bail the engine's blend.
#
# The machine is Foundation-only, so the check compiles it directly with the
# verify driver rather than needing the app target.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -module-cache-path /tmp/bitchord-swift-module-cache \
  -o "$scratch/artwork-blend-verify" \
  "$repo/AppleApp/Sources/UI/NowPlaying/ArtworkBlendMachine.swift" \
  "$repo/scripts/artwork-blend-verify/main.swift"
"$scratch/artwork-blend-verify"
