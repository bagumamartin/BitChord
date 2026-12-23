#!/bin/bash
# Sends real requests, downloads and web sockets through a real HTTP proxy and a
# real SOCKS5 proxy (scripts/proxy-verify/proxy.py), with and without a login,
# using the app's own ProxyTransport and FileDownloadTransport.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
src="$repo/AppleApp/Sources/PlaybackSession"
cache=(-module-cache-path /tmp/bitchord-swift-module-cache -swift-version 5 -target arm64-apple-macos15.0)
xcrun swiftc "${cache[@]}" -parse-as-library -emit-library -static -emit-module -module-name BitChordShared \
  -emit-module-path "$work/BitChordShared.swiftmodule" -o "$work/libBitChordShared.a" "$repo/scripts/proxy-verify/BitChordShared.swift"
xcrun swiftc -suppress-warnings "${cache[@]}" -I "$work" -L "$work" -lBitChordShared -o "$work/verify" \
  "$src/ProxyTransport.swift" "$src/FileDownloadTransport.swift" "$src/OfflineCacheRules.swift" "$repo/scripts/proxy-verify/main.swift"
"$work/verify" "$repo/scripts/proxy-verify/proxy.py"
