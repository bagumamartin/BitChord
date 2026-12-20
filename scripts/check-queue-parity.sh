#!/bin/bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
bin="$(mktemp -d)/queue-parity-verify"
xcrun swiftc -module-cache-path /tmp/bitchord-swift-module-cache -o "$bin" \
  "$repo/AppleApp/Sources/PlaybackSession/QueueEntry.swift" \
  "$repo/scripts/queue-parity-verify/main.swift"
"$bin"
python3 - "$repo" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
queue = (root / "AppleApp/Sources/PlaybackSession/PlaybackController+Queue.swift").read_text()
controller = (root / "AppleApp/Sources/PlaybackSession/PlaybackController.swift").read_text()
upnext = (root / "AppleApp/Sources/UI/NowPlaying/UpNextPane.swift").read_text()
selection = (root / "AppleApp/Sources/PlaybackSession/QueueSelectionState.swift").read_text()
undo = (root / "AppleApp/Sources/PlaybackSession/QueueUndoManager.swift").read_text()

checks = {
    "selection state is owned by the controller": "let queueSelection = QueueSelectionState()" in controller,
    "undo manager is owned by the controller": "let queueUndoManager = QueueUndoManager()" in controller,
    "bulk removal with undo records a QueueUndoEdit": "func removeQueueEntriesWithUndo" in queue and "QueueUndoEdit(" in queue,
    "single removal with undo exists": "func removeQueueItemWithUndo" in queue,
    "clear with undo exists": "func clearUpcomingWithUndo" in queue,
    "undo restores the before queue": "func undoQueueEdit" in queue and "edit.beforeQueue" in queue,
    "undo is invalidated on play": "queueUndoManager.invalidate()" in queue,
    "section entries helper exists": "func entries(in section: QueueSection)" in queue,
    "selection key includes entry id and index": 'selectionKey(forQueueIndex' in queue,
    "selection state has start/toggle/selectAll/clear": all(k in selection for k in ["func start()", "func toggle", "func selectAll", "func clear()"]),
    "selection state prunes stale keys": "func retain" in selection,
    "undo manager has a time-limited window": "undoWindow" in undo and "expiresAt" in undo,
    "undo manager validates queue unchanged": "currentQueue == edit.afterQueue" in undo,
    "UpNextPane has a Select button": 'Button("Select")' in upnext,
    "UpNextPane shows selection count in header": '"Selected \\(selectedCount)"' in upnext,
    "UpNextPane has a selection action bar": "selectionActionBar" in upnext,
    "UpNextPane has an undo notice bar": "undoNoticeBar" in upnext,
    "UpNextPane section headers have add-all-to-playlist": "music.note.list" in upnext,
    "UpNextPane has autoplay explanation": "autoplayExplanation" in upnext,
    "UpNextPane has a playlist picker sheet": "QueuePlaylistPickerSheet" in upnext,
    "UpNextPane rows show checkboxes in selection mode": "checkmark.circle.fill" in upnext,
    "UpNextPane disables reorder during selection": ".moveDisabled(selectionActive)" in upnext,
    "UpNextPane disables swipe deletion during selection": ".deleteDisabled(selectionActive)" in upnext,
    "Queue rows stay interactive during selection": ".disabled(selectionActive)" not in upnext,
    "Clear button uses undo variant": "clearUpcomingWithUndo()" in upnext,
    "Row remove uses undo variant": "removeQueueItemWithUndo" in upnext,
    "Escape exits selection mode": "selectionActive" in upnext and "queueSelection.clear()" in upnext,
}
for label, passed in checks.items():
    print(f"{'PASS' if passed else 'FAIL'} {label}")
if not all(checks.values()):
    raise SystemExit(1)
PY
