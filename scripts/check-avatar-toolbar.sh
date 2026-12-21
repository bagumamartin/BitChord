#!/bin/bash
# The Mac titlebar account avatar (#21).
#
# A loaded account photo rendered oversized and square next to Downloads, with
# glass escaping the toolbar: the resizable image inside AsyncImage took
# whatever the toolbar item's measurement pass proposed, and the avatar stacked
# a glassEffect lens of its own inside the toolbar's pane. These checks pin the
# pure chrome policy and the wiring that bounds the image and keeps the toolbar
# avatar off a second lens, while every other avatar keeps its own chrome.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
require() {
  local file="$1" pattern="$2"
  if ! grep -Fq "$pattern" "$repo/$file"; then
    echo "missing avatar-toolbar contract: $file: $pattern" >&2
    exit 1
  fi
}

require AppleApp/Sources/UI/AvatarHost.swift 'func drawsOwnPane(liquidGlassOS: Bool) -> Bool'
require AppleApp/Sources/UI/AccountProfileSheet.swift 'var host: AvatarHost = .floating'
require AppleApp/Sources/UI/AccountProfileSheet.swift 'host.drawsOwnPane(liquidGlassOS:'
require AppleApp/Sources/UI/AccountProfileSheet.swift '.scaledToFill()'
require AppleApp/Sources/UI/MacShell.swift 'side: 24, host: .macToolbar'
require AppleApp/Sources/UI/MacShell.swift "Self.toolbarIcon(image)"
require AppleApp/Sources/UI/MacShell.swift "NSImage(cgImage: pixels, size: NSSize(width: 24, height: 24))"
require AppleApp/tests/AvatarHostTests.swift 'testMacToolbarAvatarDrawsNoSecondPaneOnLiquidGlass'

binary="$(mktemp "${TMPDIR:-/tmp}/bitchord-avatar-host-tests.XXXXXX")"
trap 'rm -f "$binary"' EXIT
swiftc -parse-as-library \
  "$repo/AppleApp/Sources/UI/AvatarHost.swift" \
  "$repo/AppleApp/tests/AvatarHostTests.swift" \
  -o "$binary"
"$binary"

echo "avatar toolbar contracts passed"
