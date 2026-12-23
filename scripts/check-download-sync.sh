#!/bin/bash
#
# The automatic-download settings — Download Liked Songs and Keep Playlists
# Updated — and the rules that decide when they run and what they queue.
#
# A build proves the coordinator compiles against the real store; it does not
# prove the rules are the ones upstream's PlaylistSync.kt lives by. So this
# compiles the production DownloadSync.swift, DownloadSyncPolicy.swift and
# DownloadStore.swift against stubbed collaborators (the same trick
# check-downloads.sh uses) and runs the decision logic itself: the due check,
# the run gate (Wi-Fi-only, offline, disk), which collections are syncable,
# what to queue, and the batching.
#
# Also cross-checks the background-task identifier against project.yml: the
# system only delivers a task whose permitted identifier matches the one the
# code registers and submits, and it is easy to change one and not the other.
#
# Needs no window server and no devices.

set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Compile the production queue model without pulling the entire UI into this harness.
python3 - "$ROOT" "$WORK" <<'PY'
import sys
from pathlib import Path
root, work = map(Path, sys.argv[1:])
(work/'QueueEntry.swift').write_text((root/'AppleApp/Sources/PlaybackSession/QueueEntry.swift').read_text())
PY

NATIVE="$ROOT/AppleApp/Frameworks/NativeCoreFFI.xcframework/macos-arm64"
SHARED="$ROOT/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
xcrun swiftc -module-cache-path "$WORK/modules" -parse-as-library -o "$WORK/verify" \
 -F "$NATIVE" -framework NativeCoreFFI -F "$SHARED" -framework BitChordShared \
 -framework CoreAudio -framework AudioToolbox \
 -Xlinker -rpath -Xlinker "$SHARED/BitChordShared.framework/Versions/A" \
 "$ROOT/AppleApp/Generated/NativeCore.swift" "$WORK/QueueEntry.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/OfflineCacheRules.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/OfflinePlaybackPolicy.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/DownloadStore.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/DownloadActivity.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/AudioDownloadContainer.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/ProxyTransport.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/StreamFileCache.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/CanvasMediaRequest.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/FileDownloadTransport.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/LocalArtwork.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/OfflineArtworkStore.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/ArtworkRequests.swift" \
 "$ROOT/AppleApp/Sources/App/GuardedHTTP.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/PlaybackDebugLog.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/PlaybackRegionStore.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/DownloadSyncPolicy.swift" \
 "$ROOT/AppleApp/Sources/PlaybackSession/DownloadSync.swift" \
 "$ROOT/scripts/download-sync-verify/main.swift"
"$WORK/verify"

status=0

# The iOS half of DownloadSync.swift (BGTaskScheduler) is invisible to the
# macOS compile above; at least parse it against the iOS SDK.
if xcrun swiftc -parse -sdk "$(xcrun --show-sdk-path --sdk iphoneos)" -target arm64-apple-ios18.0 \
  "$ROOT/AppleApp/Sources/PlaybackSession/DownloadSync.swift" 2>"$WORK/ios-parse.log"; then
  echo "  ok   the iOS background-task half parses against the iOS SDK"
else
  echo "  FAIL the iOS half of DownloadSync.swift does not parse:"
  cat "$WORK/ios-parse.log"
  status=1
fi

if grep -q -- "- app.bitchord.download-sync" "$ROOT/AppleApp/project.yml"; then
  echo "  ok   the background-task identifier is declared in project.yml"
else
  echo "  FAIL the background-task identifier is not declared in AppleApp/project.yml"
  status=1
fi

if grep -q -- "- processing" "$ROOT/AppleApp/project.yml"; then
  echo "  ok   the processing background mode is declared in project.yml"
else
  echo "  FAIL the processing background mode is not declared in AppleApp/project.yml"
  status=1
fi

exit "$status"
