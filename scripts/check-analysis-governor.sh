#!/bin/bash
# Adaptive analysis resource governor: the pure budget policy.
#
# The policy turns a snapshot of system signals (thermal, Low Power Mode,
# battery, video, buffer health, transition urgency) into an analysis budget
# (concurrency, inference threads, task priority, accelerator access,
# speculative lookahead). These checks pin the rules that are easy to get
# wrong: urgent work overrides mild pressure but not critical, the user's
# tier is always an upper bound, and speculative work pauses under
# serious/critical thermal or Low Power Mode.
#
# Run: scripts/check-analysis-governor.sh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"

binary="$(mktemp "${TMPDIR:-/tmp}/bitchord-analysis-governor-tests.XXXXXX")"
trap 'rm -f "$binary"' EXIT

swiftc -parse-as-library \
  -module-cache-path /tmp/bitchord-swift-module-cache \
  "$repo/AppleApp/Sources/PlaybackSession/AnalysisResourceGovernor.swift" \
  "$repo/AppleApp/Sources/PlaybackSession/AnalysisHeadReader.swift" \
  "$repo/AppleApp/tests/AnalysisGovernor/AnalysisGovernorTests.swift" \
  -o "$binary"

"$binary"

echo "analysis governor contracts passed"
