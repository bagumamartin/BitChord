#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
native="$repo/AppleApp/Frameworks/NativeCoreFFI.xcframework/macos-arm64"
shared="$repo/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
xcrun swiftc -O -parse-as-library -module-cache-path "$work/modules" -o "$work/verify" \
 -F "$native" -framework NativeCoreFFI -framework CoreAudio -framework AudioToolbox \
 -F "$shared" -framework BitChordShared -Xlinker -rpath -Xlinker "$shared/BitChordShared.framework/Versions/A" \
 "$repo/AppleApp/Sources/PlaybackSession/ProxyTransport.swift" \
 "$repo/AppleApp/Sources/App/GuardedHTTP.swift" \
 "$repo/AppleApp/Generated/NativeCore.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/AnalysisResourceGovernor.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/PerformanceSignposts.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/MemoryRelief.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/MusicAnalysisQueue.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/AutomixOverlayCache.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/VideoSegmentIndex.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/VideoIndexCache.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/PlaybackDebugLog.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/VideoRangeDelivery.swift" \
 "$repo/AppleApp/Sources/PlaybackSession/VideoAudioDownloader.swift" \
 "$repo/scripts/compute-video-verify/main.swift"
"$work/verify"
