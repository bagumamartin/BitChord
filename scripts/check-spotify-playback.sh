#!/usr/bin/env bash
# Spotify playlist playback: feeder ordering, matcher dedup, session behavior.
#
# Four tiers:
#   1. Pure policy tests — feeder releases strictly in list order, skips
#      missing, stops at first pending; lifecycle and generation decisions.
#   2. Matcher tests — fake bridge drives error-vs-missing, in-flight dedup,
#      cache hits, error-then-success, AMBIGUOUS-as-matched.
#   3. Session behavioral tests — the REAL SpotifyPlaybackSession.swift
#      compiled with fakes for the controller, matcher and track loader:
#      play mid-load, late start, row tap, page close, restart, recovery,
#      toggle, all-missing, dedup, lookahead concurrency.
#   4. Source checks — PlaybackController integration (sentinel, autoplay
#      hold, appendToContext resume), view fixes (toolbar, ForEach ids).
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "=== Tier 1: pure policy behavior ==="
xcrun swiftc -swift-version 5 -module-cache-path "$work/modules" -parse-as-library -o "$work/policy-check" \
  "$repo/AppleApp/Sources/PlaybackSession/SpotifyPlaybackPolicy.swift" \
  "$repo/scripts/spotify-playback-verify/main.swift"
"$work/policy-check"

echo "=== Tier 2: matcher behavior (fake bridge) ==="
sed 's/^import BitChordShared$//' \
  "$repo/AppleApp/Sources/PlaybackSession/SpotifyPlaybackMatcher.swift" \
  > "$work/SpotifyPlaybackMatcher.swift"
# The matcher file also contains SpotifyLibraryTrackLoader which needs
# SpotifyLibraryBridge — strip everything from '// MARK: - Track loader' on.
sed -i '' '/\/\/ MARK: - Track loader/,$d' "$work/SpotifyPlaybackMatcher.swift"
xcrun swiftc -swift-version 5 -module-cache-path "$work/modules" -parse-as-library -o "$work/matcher-check" \
  "$repo/AppleApp/Sources/PlaybackSession/SpotifyPlaybackPolicy.swift" \
  "$work/SpotifyPlaybackMatcher.swift" \
  "$repo/scripts/spotify-playback-verify/Stubs.swift" \
  "$repo/scripts/spotify-playback-verify/MatcherTests.swift"
"$work/matcher-check"

echo "=== Tier 3: session behavioral tests (REAL session + fakes) ==="
# Strip BitChordShared/Observation imports and @Observable from the real
# session so it compiles without those frameworks. @MainActor is kept — the
# test driver is @MainActor too. PlatformSettings is stubbed in SessionTests.
sed -e 's/^import BitChordShared$//' \
    -e 's/^import Observation$//' \
    -e 's/^@Observable$//' \
    "$repo/AppleApp/Sources/PlaybackSession/SpotifyPlaybackSession.swift" \
    > "$work/SpotifyPlaybackSession.swift"
xcrun swiftc -swift-version 5 -module-cache-path "$work/modules" -parse-as-library -o "$work/session-check" \
  "$repo/AppleApp/Sources/PlaybackSession/SpotifyPlaybackPolicy.swift" \
  "$work/SpotifyPlaybackSession.swift" \
  "$repo/scripts/spotify-playback-verify/Fakes.swift" \
  "$repo/scripts/spotify-playback-verify/SessionTests.swift"
"$work/session-check"

echo "=== Tier 4: typecheck pure files ==="
xcrun swiftc -swift-version 5 -module-cache-path "$work/modules" -typecheck \
  "$repo/AppleApp/Sources/PlaybackSession/SpotifyPlaybackPolicy.swift"

echo "=== Tier 5: source checks ==="
python3 - "$repo" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
page = (root / "AppleApp/Sources/UI/SpotifyPlaylistPageView.swift").read_text()
session = (root / "AppleApp/Sources/PlaybackSession/SpotifyPlaybackSession.swift").read_text()
matcher = (root / "AppleApp/Sources/PlaybackSession/SpotifyPlaybackMatcher.swift").read_text()
policy = (root / "AppleApp/Sources/PlaybackSession/SpotifyPlaybackPolicy.swift").read_text()
queue = (root / "AppleApp/Sources/PlaybackSession/PlaybackController+Queue.swift").read_text()
library_swift = (root / "AppleApp/Sources/PlaybackSession/PlaybackController+Library.swift").read_text()
bridge = (root / "AppleApp/Sources/PlaybackSession/SpotifyPlaybackControllerBridge.swift").read_text()
store = (root / "AppleApp/Sources/PlaybackSession/SpotifyPlaybackStore.swift").read_text()
libview = (root / "AppleApp/Sources/UI/SpotifyLibraryView.swift").read_text()

checks = {
    # Fix 1: loadGeneration separate from playbackGeneration.
    "loadGeneration is separate from playbackGeneration": "loadGeneration" in session and "playbackGeneration" in session,
    "load callbacks guard on loadGeneration": "gen == self.loadGeneration" in session,
    "orderedTracks grows mid-load": "growOrderedTracksIfPlaying" in session,
    "moreComing stays true while loading": "nextPending != nil || loading" in session,

    # Fix 2: sentinel named constant, early return, restore as nil.
    "sentinel is a named constant": "pendingContinuationSentinel" in policy,
    "fetchContextContinuation early-returns for sentinel": "token != SpotifyPlaybackPolicy.pendingContinuationSentinel" in queue,
    "restoreSession treats sentinel as nil": "snap.contextContinuation == SpotifyPlaybackPolicy.pendingContinuationSentinel" in queue,

    # Fix 3: capture play generation on tap.
    "tap captures controller generation": "tapControllerGeneration" in session,
    "initial play abandoned if controller moved on": "stillOwnsInitialPlay" in session,

    # Fix 4: play button toggles.
    "play toggles when context active": "isPlaybackContextActive" in session and "togglePlayPause" in session,

    # Fix 5: append resumes after dry; autoplay held.
    "appendToContext resumes when stopped at natural end": "stoppedAtNaturalEnd" in queue and "advanceToNext" in queue,
    "stoppedAtNaturalEnd distinguishes from user pause": "pauseCause == .none" in bridge,
    "autoplay held while sentinel set": "playbackContextContinuation != SpotifyPlaybackPolicy.pendingContinuationSentinel" in library_swift,

    # Fix 6: background matching restarts; defer guard.
    "matchTask cleanup checks identity": "matchTaskToken == token" in session,
    "matching restarts after feed loop": "startMatchingIfNeeded()" in session,

    # Fix 7: toolbar placement.
    "toolbar uses #if os(iOS) for topBarTrailing": "#if os(iOS)" in page and ".topBarTrailing" in page,
    "macOS uses primaryAction": ".primaryAction" in page,

    # Fix 8: position-based ForEach ids; dedup on initial play.
    "ForEach uses position-based ids": "id: \\.offset" in page,
    "initial play dedupes": "deduplicating" in session and "deduplicating" in policy,

    # Fix 9: refresh on reopen, clear on token change, drop idle.
    "pageDidOpen refreshes": "if !loading { load() }" in session,
    "store clears on token change": "token != lastToken" in store,
    "store drops idle sessions": "dropIdleSessions" in store,

    # Fix 10: play progress, all-missing toast, retryable state.
    "startingPlayback drives button progress": "startingPlayback" in session and "startingPlayback" in page,
    "retryable state is distinct from missing": ".retryable" in policy and ".retryable" in page,

    # Fix 11: lookahead concurrency.
    "matchLookahead constant": "matchLookahead" in policy,
    "feed returns matchBatch": "matchBatch" in policy,
    "session uses withTaskGroup for batch": "withTaskGroup" in session,

    "Play/Pause labels localised": 'String(localized: "Pause")' in page and 'String(localized: "Play")' in page,

    # AMBIGUOUS: treated as matched (upstream plays best candidate).
    "AMBIGUOUS maps to matched": '"MATCHED", "AMBIGUOUS"' in matcher,

    # Protocol-based testability.
    "session depends on protocols": "any SpotifyPlaybackPolicy.Matching" in session and "any SpotifyPlaybackPolicy.Controlling" in session,
    "controller conforms via bridge": "SpotifyPlaybackPolicy.Controlling" in bridge,

    # Import stays available.
    "import stays available from the page menu": "Import to YouTube Music" in page,
    "import stays available from the library list": "Import from a link" in libview,
}

failed = []
for label, passed in checks.items():
    print(f"{'PASS' if passed else 'FAIL'} {label}")
    if not passed:
        failed.append(label)
if failed:
    print(f"\n{len(failed)} check(s) failed: {failed}")
    raise SystemExit(1)
PY

echo "=== All Spotify playback checks passed ==="
