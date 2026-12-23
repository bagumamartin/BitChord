#!/bin/bash
# The Recap feature's pure logic: year choice from artwork name and title,
# artist counting, the badge year filter, the story page list for yearly /
# season / tiny Recaps, the music of each page and how a piece of a song is
# cut, what last year's is, and when Home's badge shows. Compiles the logic standalone and drives it through the shapes the
# UI takes — no SwiftUI, no app dependencies.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
tools="$repo/AppleApp/build/tools"
scratch="$tools/tmp/recap-verify"
rm -rf "$scratch"
mkdir -p "$scratch"
trap 'rm -rf "$scratch"' EXIT

status=0

if xcrun swiftc -module-cache-path "$tools/mc" \
  -o "$scratch/recap-verify" \
  "$repo/AppleApp/Sources/UI/Recap/RecapLogic.swift" \
  "$repo/AppleApp/Sources/UI/Recap/RecapExcerpt.swift" \
  "$repo/AppleApp/Sources/PlaybackSession/VideoSegmentIndex.swift" \
  "$here/recap-verify/main.swift" 2>"$scratch/build.log"; then
  "$scratch/recap-verify" || status=1
else
  cat "$scratch/build.log"
  echo "FAIL the Recap logic does not compile standalone"
  status=1
fi

exit "$status"
