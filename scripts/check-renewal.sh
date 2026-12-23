#!/bin/bash
# When a sideloaded copy expires, when it reminds, and what it asks a signer.
# Run: scripts/check-renewal.sh [an embedded.mobileprovision to read]
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
app="$here/../AppleApp"
bin="$(mktemp -d)/renewal-verify"
xcrun swiftc -module-cache-path /tmp/bitchord-swift-module-cache -o "$bin" \
  "$app/Sources/App/SigningProfile.swift" "$app/Sources/App/SignerApp.swift" \
  "$here/renewal-verify/main.swift" || exit 2
"$bin" "$app/project.yml" "$@"
