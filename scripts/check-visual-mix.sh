#!/bin/bash
# The visual mix: every style rendered offline with two test picture pairs
# (square/square and square/16:9) at nine progress values, one contact sheet
# PNG per style, and assertions on the ends, alpha holes, flashing and the
# director's rules.
#
# Usage: heavy.sh check-visual-mix.sh [output-directory]
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
tools="$repo/AppleApp/build/tools"
out="${1:-$tools/sheets}"
mkdir -p "$out"
scratch="$tools/tmp/visual-mix-$$"
mkdir -p "$scratch"
trap 'rm -rf "$scratch"' EXIT

# Compile the Metal shader to a metallib.
echo "Compiling VisualMix.metal..."
xcrun metal -c "$repo/AppleApp/Sources/UI/NowPlaying/VisualMix/VisualMix.metal" \
  -o "$scratch/VisualMix.air" 2>&1
xcrun metallib "$scratch/VisualMix.air" -o "$scratch/VisualMix.metallib" 2>&1

# Compile the verify tool.
echo "Compiling visual-mix-verify..."
xcrun swiftc -j 2 -module-cache-path "$tools/mc" \
  -o "$scratch/visual-mix-verify" \
  "$repo/scripts/visual-mix-verify/main.swift" \
  "$repo/AppleApp/Sources/UI/NowPlaying/VisualMix/VisualMixTypes.swift" \
  "$repo/AppleApp/Sources/UI/NowPlaying/VisualMix/VisualMixDirector.swift" \
  -framework Metal -framework Foundation -framework CoreGraphics \
  -framework CoreVideo -framework AppKit 2>&1

# Run it.
echo "Rendering contact sheets to $out..."
"$scratch/visual-mix-verify" "$out" "$scratch/VisualMix.metallib"
