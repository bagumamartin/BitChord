#!/bin/bash
# DASH→HLS adapter: MPD parser + HLS generator self-checks.
#
# Compiles the pure-Swift parser and generator standalone (no app
# dependencies, no AVFoundation) together with the test runner, then runs
# the binary. Covers: SegmentTemplate+Timeline, $Number$ with startNumber,
# SegmentBase single file, multi-level BaseURL, JOC detection vs plain ec-3,
# rendition selection, HLS playlist generation, template substitution,
# ISO 8601 duration parsing, and DASH manifest detection.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

swiftc -parse-as-library \
  "$repo/AppleApp/Sources/PlaybackSession/DashManifest.swift" \
  "$repo/AppleApp/Sources/PlaybackSession/DashToHLS.swift" \
  "$repo/AppleApp/tests/DashToHLS/main.swift" \
  -o "$work/dash-hls-test"

"$work/dash-hls-test"

echo "DASH→HLS checks passed"
