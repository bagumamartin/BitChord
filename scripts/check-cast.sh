#!/usr/bin/env bash
# The Cast client, compiled from the app's own source, against a stand-in
# Chromecast on this machine: real TLS, real HTTP, no devices needed.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
receiver=""
trap '[ -n "$receiver" ] && { kill "$receiver"; wait "$receiver"; } 2>/dev/null || true; rm -rf "$work"' EXIT

openssl req -x509 -newkey rsa:2048 -keyout "$work/key.pem" -out "$work/cert.pem" -days 1 -nodes \
  -subj "/CN=receiver" 2>/dev/null
xcrun swiftc -swift-version 5 -target arm64-apple-macos15.0 -module-cache-path /tmp/bitchord-swift-module-cache \
  -o "$work/check" AppleApp/Sources/PlaybackSession/Cast/Cast{Protocol,Session,Connection,HTTPServer,GrowingFile,MediaFormat}.swift \
  scripts/cast-verify/main.swift

python3 scripts/cast-verify/receiver.py "$work/cert.pem" "$work/key.pem" > "$work/log" &
receiver=$!
for _ in $(seq 50); do [ -s "$work/log" ] && break; sleep 0.1; done
"$work/check" "$(head -1 "$work/log")" "$work/log"

for declared in "- _googlecast._tcp" "NSLocalNetworkUsageDescription"; do
  grep -q -- "$declared" AppleApp/project.yml || { echo "  FAIL project.yml lacks $declared"; exit 1; }
done
