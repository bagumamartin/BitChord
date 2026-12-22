#!/bin/bash
# Local credential consolidation, through the app's real Keychain store.
#
# Compiles the production KeychainCredentialStore with an in-memory Security
# backend so it never touches a login keychain, and checks single-item
# persistence, one-read caching, legacy migration/cleanup, locked/unavailable
# behavior and failure rollback. Then runs a live phase against the real
# Security framework on a throwaway service, proving the query shapes are ones
# the framework accepts.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"

bin="$(mktemp -d)/keychain-verify"
xcrun swiftc -O -o "$bin" \
  "$repo/AppleApp/Sources/App/Keychain.swift" \
  "$here/keychain-verify/main.swift" || exit 2

live="$(mktemp -d)/keychain-live"
xcrun swiftc -O -o "$live" \
  "$repo/AppleApp/Sources/App/Keychain.swift" \
  "$here/keychain-live/main.swift" || exit 2

"$bin" || exit 1
exec "$live"
