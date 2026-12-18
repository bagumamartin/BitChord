#!/bin/bash
# Now Playing explicit-metadata publish policy (#26/#27 follow-up).
#
# Every track publish/activation must pass the queue entry's explicit flag
# directly, and a track change must clear the stored flag when the new entry
# makes no claim (nil), so the lock screen never shows the previous track's
# badge or artwork. These checks pin the pure policy (extracted from the
# production controller, which cannot be compiled standalone because of its
# MediaPlayer/NowPlaying imports) and grep the wiring contracts that link the
# policy to every publish site.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
require() {
  local file="$1" pattern="$2"
  if ! grep -Fq "$pattern" "$repo/$file"; then
    echo "missing now-playing metadata contract: $file: $pattern" >&2
    exit 1
  fi
}

controller="AppleApp/Sources/PlaybackSession/NowPlayingController.swift"
require "$controller" 'enum NowPlayingExplicitPolicy'
require "$controller" 'static func resolved(stored: Bool?, incoming: Bool?, trackChanged: Bool) -> Bool?'
require "$controller" 'NowPlayingExplicitPolicy.resolved('
require "$controller" 'enum NowPlayingCanvasPolicy'
require "$controller" 'NowPlayingCanvasPolicy.videoURL('
require "$controller" 'supportedAspectRatios: ratios'
require "$controller" 'cachedLockScreenVideo('
require "$controller" 'NSNumber(value: explicit)'
require "$controller" 'if let animatedArtwork, let artwork {'
require AppleApp/Sources/PlaybackSession/PlaybackController+Canvas.swift 'canvasSquareURL: self.canvasSquareURL'
require AppleApp/Sources/PlaybackSession/PlaybackController+Canvas.swift 'canvasBackdropURL: self.canvasBackdropURL'

# Every track publish/activation passes the entry's flag directly.
require AppleApp/Sources/PlaybackSession/PlaybackController+LoadResults.swift 'isExplicit: entry.isExplicit'
require AppleApp/Sources/PlaybackSession/PlaybackController+Loading.swift 'isExplicit: entry.isExplicit'
require AppleApp/Sources/PlaybackSession/PlaybackController+Queue.swift 'isExplicit: entry.isExplicit'
require AppleApp/Sources/PlaybackSession/PlaybackController+EngineEvents.swift 'isExplicit: entry.isExplicit'
require AppleApp/Sources/PlaybackSession/PlaybackController+AutomixState.swift 'isExplicit: entry.isExplicit'

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# Extract the production policy enum without the unrelated controller, whose
# MediaPlayer/BitChordShared/NowPlaying imports a standalone check cannot
# satisfy. Brace-matched so the extraction survives edits inside the enum.
python3 - "$repo" "$work" <<'PY'
import sys
from pathlib import Path
repo, work = map(Path, sys.argv[1:])
source = (repo / 'AppleApp/Sources/PlaybackSession/NowPlayingController.swift').read_text()
# Preparation and direct updates must both invalidate the old artwork
# before changing the ID, including when neither track has a thumbnail URL.
for entry in ('func prepareForPlayback(', 'func update(id:'):
    body = source.split(entry, 1)[1].split('\n    }', 1)[0]
    assert 'rememberMetadata(' in body, entry
remember = source.split('private func rememberMetadata(', 1)[1]
before_id = remember.split('metadataKey = id', 1)[0].split('if metadataKey != id {', 1)[1].split('}', 1)[0]
for field in ('artwork', 'artworkURL', 'lastRequestedURL', 'canvasURL', 'canvasFallbackURL', 'canvasSquareURL', 'canvasBackdropURL'):
    assert field + ' = nil' in before_id, field
for enum_name in ('NowPlayingExplicitPolicy', 'NowPlayingCanvasPolicy'):
    start = source.index('enum ' + enum_name)
    open_brace = source.index('{', start)
    depth = 0
    end = None
    for i in range(open_brace, len(source)):
        ch = source[i]
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                end = i + 1
                break
    if end is None:
        raise SystemExit(enum_name + ': unbalanced braces')
    (work / (enum_name + '.swift')).write_text(
        'import Foundation\n' + source[start:end] + '\n'
    )
PY

binary="$work/verify"
xcrun swiftc -parse-as-library \
  "$work/NowPlayingExplicitPolicy.swift" \
  "$work/NowPlayingCanvasPolicy.swift" \
  "$repo/AppleApp/tests/NowPlayingMetadataTests.swift" \
  -o "$binary"
"$binary"

echo "now playing metadata contracts passed"
