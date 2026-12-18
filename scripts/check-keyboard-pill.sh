#!/bin/bash
# The keyboard-up iPhone pill vs. the native search field (#20).
#
# The pill floats at the bottom while the keyboard is up; where the system
# anchors the `.searchable` field differs between devices, so the mount
# measures the focused field's frame and stacks the pill above a bottom field
# (or stands it down only on a collision with no room). These checks pin the
# pure placement math and the wiring that feeds it real frames.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
require() {
  local file="$1" pattern="$2"
  if ! grep -Fq "$pattern" "$repo/$file"; then
    echo "missing keyboard-pill contract: $file: $pattern" >&2
    exit 1
  fi
}

require AppleApp/Sources/UI/KeyboardPillPlacement.swift 'case suppressed'
require AppleApp/Sources/UI/KeyboardPillPlacement.swift 'static func resolve('
require AppleApp/Sources/UI/RootView.swift 'KeyboardPillPlacement.resolve('
require AppleApp/Sources/UI/RootView.swift 'NativeSearchFieldProbe'
require AppleApp/Sources/UI/RootView.swift 'UISearchTextField'
require AppleApp/Sources/UI/RootView.swift 'focusedSearchFieldFrame'
require AppleApp/tests/KeyboardPillPlacementTests.swift 'testBottomFieldStacksPillAboveIt'
require AppleApp/tests/KeyboardPillPlacementTests.swift 'testCollisionWithoutRoomSuppressesPill'

binary="$(mktemp "${TMPDIR:-/tmp}/bitchord-keyboard-pill-tests.XXXXXX")"
trap 'rm -f "$binary"' EXIT
swiftc -parse-as-library \
  "$repo/AppleApp/Sources/UI/KeyboardPillPlacement.swift" \
  "$repo/AppleApp/tests/KeyboardPillPlacementTests.swift" \
  -o "$binary"
"$binary"

echo "keyboard pill placement contracts passed"
