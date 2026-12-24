#!/bin/bash
# Is the frame on screen the one the song is at? Every frame of a local H.264
# fixture carries its own number, and the real controller follows a clock that
# behaves as the engine's does: it says "playing" and then stands still until
# the first sound is out. Requires ffmpeg; no network, no sound.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
fixture_pid=""
cleanup() {
  if [[ -n "$fixture_pid" ]]; then kill "$fixture_pid" 2>/dev/null || true; wait "$fixture_pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
command -v ffmpeg >/dev/null || { echo 'This check requires ffmpeg.' >&2; exit 2; }
boxes=""
for bit in 0 1 2 3 4 5 6 7 8 9; do
  boxes+=",drawbox=x=$((bit * 64)):y=0:w=64:h=360:color=white:t=fill:enable='mod(floor(n/$((1 << bit))),2)'"
done
ffmpeg -hide_banner -loglevel error -f lavfi -i "color=black:size=640x360:rate=30$boxes" -t 32 \
  -c:v libx264 -threads 2 -preset veryfast -bf 3 -crf 20 -pix_fmt yuv420p -g 150 -keyint_min 150 -sc_threshold 0 \
  -movflags +frag_keyframe+empty_moov+default_base_moof+global_sidx ${VIDEO_TIMING_FFMPEG:-} -an "$work/video.mp4"
python3 "$repo/scripts/video-startup-verify/fixture.py" "$work/video.mp4" "$work/port" > "$work/server.log" 2>&1 &
fixture_pid=$!
for _ in $(seq 1 100); do [[ -s "$work/port" ]] && break; sleep 0.05; done
[[ -s "$work/port" ]] || { cat "$work/server.log" >&2; exit 2; }
port="$(cat "$work/port")"
python3 - "$repo" "$work" <<'PY'
from pathlib import Path
import sys
repo, work = map(Path, sys.argv[1:])
source = (repo / 'AppleApp/Sources/PlaybackSession/VideoVersionAlignment.swift').read_text()
start = source.index('    struct Map:')
end = source.index('    private var maps:', start)
(work / 'Map.swift').write_text('import Foundation\nactor VideoVersionAlignment {\n' + source[start:end] + '\n}\n')
PY
controller="$repo/AppleApp/Sources/PlaybackSession/VideoSideController.swift"
if [[ -n "${VIDEO_TIMING_BASELINE_REF:-}" ]]; then
  git -C "$repo" show "$VIDEO_TIMING_BASELINE_REF:AppleApp/Sources/PlaybackSession/VideoSideController.swift" > "$work/VideoSideController.swift"
  controller="$work/VideoSideController.swift"
fi
shared="$repo/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
sources="$repo/AppleApp/Sources"
xcrun swiftc -O -disable-sandbox -parse-as-library -module-cache-path "$work/modules" -o "$work/timing" \
  -F "$shared" -framework BitChordShared -Xlinker -rpath -Xlinker "$shared/BitChordShared.framework/Versions/A" \
  "$sources/PlaybackSession/ProxyTransport.swift" "$sources/App/GuardedHTTP.swift" "$work/Map.swift" \
  "$sources/PlaybackSession/VideoSegmentIndex.swift" "$sources/PlaybackSession/VideoIndexCache.swift" \
  "$sources/PlaybackSession/VideoRangeDelivery.swift" "$sources/PlaybackSession/VideoSyncPolicy.swift" \
  "$sources/App/ResolvedVideoSide.swift" "$sources/PlaybackSession/ChunkedVideoLoader.swift" \
  "$controller" "$repo/scripts/video-timing-verify/main.swift"
"$work/timing" "http://127.0.0.1:$port/video.mp4"
