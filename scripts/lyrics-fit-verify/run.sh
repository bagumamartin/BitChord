#!/bin/bash
# run.sh <output folder> <song.wav> <lines.json> [more pairs]
# Songs are 16 kHz mono WAV; lines are [{"t": ms, "words": [...]}] or [{"t": ms, "text": "..."}].
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd)"
binary="${TMPDIR:-/tmp}/bitchord-lyrics-fit-verify"
swiftc -O -swift-version 5 -parse-as-library -o "$binary" "$repo/scripts/lyrics-fit-verify/main.swift" \
  "$repo/AppleApp/Sources/PlaybackSession/LyricLetters.swift" "$repo/AppleApp/Sources/PlaybackSession/LyricListener.swift"
"$binary" "$@"
