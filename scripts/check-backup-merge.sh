#!/usr/bin/env bash
#
# Check automatic-backup pruning safety, Replay merge idempotency, corrupt-file
# handling and secret exclusion.
#
# # Why this exists
#
# The backup merge and pruning logic is wrong in ways a build cannot see:
# reading a peer's stats twice must not double-count, pruning must never touch
# another device's files, a corrupt file must not crash the merge, and no
# sign-in token may enter an automatic backup. All four are silent — the app
# builds, launches, and reports plausible numbers throughout.
#
# This compiles the shipped store, codec and merge code with a checker that
# runs them against temporary folders. It never touches the real listening
# library or a real backup folder.

set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
APP="$ROOT/AppleApp"
FW="$APP/Frameworks/BitChordShared.xcframework/macos-arm64"
CHECK_DIR="${TMPDIR:-/tmp}/bitchord-backup-merge-check"

if [ ! -d "$FW" ]; then
  echo "BitChordShared.xcframework is missing — run ./scripts/build-shared-framework.sh first." >&2
  exit 1
fi

rm -rf "$CHECK_DIR"
mkdir -p "$CHECK_DIR"

xcrun swiftc \
  -D DEBUG \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target arm64-apple-macos15.0 \
  -swift-version 5 \
  -module-cache-path /tmp/bitchord-swift-module-cache \
  -F "$FW" \
  -framework BitChordShared \
  -Xlinker -rpath -Xlinker "$FW/BitChordShared.framework/Versions/A" \
  -o "$CHECK_DIR/check" \
  "$APP/Sources/PlaybackSession/ListeningStore.swift" \
  "$APP/Sources/Backup/BackupSnapshot.swift" \
  "$APP/Sources/Backup/ReplayMergeCore.swift" \
  "$APP/Sources/Backup/ReplayMerge.swift" \
  "$APP/Sources/Backup/AutoBackupNaming.swift" \
  "$ROOT/scripts/backup-merge-verify/main.swift"

# A home of its own, so the check never writes beside the real library.
mkdir -p "$CHECK_DIR/home"
CFFIXED_USER_HOME="$CHECK_DIR/home" "$CHECK_DIR/check"
