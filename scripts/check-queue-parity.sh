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
pill = (root / "AppleApp/Sources/UI/NowPlaying/QueueActionsPill.swift").read_text()
policy = (root / "AppleApp/Sources/PlaybackSession/PlaybackQueuePolicy.swift").read_text()
selection = (root / "AppleApp/Sources/PlaybackSession/QueueSelectionState.swift").read_text()
undo = (root / "AppleApp/Sources/PlaybackSession/QueueUndoManager.swift").read_text()
mac_shell = (root / "AppleApp/Sources/UI/MacShell.swift").read_text()
now_playing = (root / "AppleApp/Sources/UI/NowPlaying/NowPlayingView.swift").read_text()
layouts = (root / "AppleApp/Sources/UI/NowPlaying/NowPlayingView+Layouts.swift").read_text()
stage = (root / "AppleApp/Sources/UI/NowPlaying/NowPlayingView+Stage.swift").read_text()
row = upnext.split("private func queueListRow", 1)[1].split("private var filteredHistoryRows", 1)[0]
menus = (root / "AppleApp/Sources/UI/ActionMenus.swift").read_text()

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
    "Picked songs get their actions from the queue pill": "QueueActionsPill(floating: true)" in upnext and "private var selectionActions" in pill,
    "UpNextPane has an undo notice bar": "undoNoticeBar" in upnext,
    "UpNextPane section headers have add-all-to-playlist": "music.note.list" in upnext,
    "UpNextPane has no section subtitle": "autoplayExplanation" not in upnext and "explanation:" not in upnext,
    "UpNextPane keeps the Queue title": 'Text("Queue")' in upnext and 'Text("Continue Playing")' not in upnext,
    "Queue policy uses upstream source titles": all(k in policy for k in [
        '"From Queue"', '"From AutoPlay"', '"From \\(name)"',
    ]),
    "UpNextPane separates user context and AutoPlay sections": all(k in upnext for k in [
        "manualSectionTitle", "contextSectionTitle", "autoplaySectionTitle", "section: .context",
    ]),
    "AutoPlay header requires actual AutoPlay rows": (
        'if !filteredAutoplayUpcoming.isEmpty' in upnext
        and 'controller.autoplayEnabled || !autoplayUpcoming.isEmpty' not in upnext
    ),
    "UpNextPane shows the upstream empty label": 'Text("Queue Is Empty")' in upnext,
    "UpNextPane applies section top padding only once": '.padding(.top, topPadding)' not in upnext,
    "UpNextPane keeps the primary title opaque with no top mask": (
        'primarySectionTopPadding: CGFloat = 2.25' in upnext
        and '.init(color: .black, location: 0)' in upnext
        and '.init(color: .clear, location: 0)' not in upnext
        and 'GeometryReader' not in upnext
        and 'primaryHeadingMinY' not in upnext
        and 'topPadding: filteredManualUpcoming.isEmpty && filteredContextUpcoming.isEmpty ? Self.primarySectionTopPadding : 12' in upnext
    ),
    "Queue headers and rows share explicit leading and Add-aligned trailing gutters": (
        'queueContentLeadingGutter: CGFloat = 24' in upnext
        and 'queueContentTrailingGutter: CGFloat = 24' in upnext
        and 'queueContentTrailingGutter: CGFloat = 8' in upnext
        and 'queueTrailingGlyphAlignment: Alignment = .trailing' in upnext
        and 'queueTrailingGlyphAlignment: Alignment = .center' in upnext
        and 'EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)' in upnext
        and 'EdgeInsets(top: topPadding, leading: 0, bottom: 6, trailing: 0)' in upnext
        and upnext.count('.padding(.leading, Self.queueContentLeadingGutter)') >= 4
        and upnext.count('.padding(.trailing, Self.queueContentTrailingGutter)') >= 4
        and upnext.count('.listRowInsets(Self.queueRowInsets)') == 2
        and upnext.count('alignment: Self.queueTrailingGlyphAlignment') >= 2
        and 'frame(width: 28, height: 44, alignment: Self.queueTrailingGlyphAlignment)' in row
    ),
    "Phone queue scrolling observes direct finger travel with upstream slop": (
        'static let slop = 20.0' in policy
        and 'DragGesture(minimumDistance: 4)' in upnext
        and '.simultaneousGesture(\n                        playbackDeckScrollGesture,' in upnext
        and 'including: collapsesPlaybackDeckOnScroll ? .all : .none' in upnext
        and 'collapsesPlaybackDeckOnScroll: collapsesQueueDeck' in stage
    ),
    "Selection hides the phone deck and reverse scrolling alone restores it": (
        'QueuePlaybackDeckPolicy.isVisible(' in now_playing
        and 'selectionActive: controller.queueSelection.active' in now_playing
        and 'if active, collapsesQueuePlaybackDeck' in now_playing
        and 'queueControlsOpen = false' in now_playing
        and 'guard !controller.queueSelection.active else { return }' in stage
        and 'value: queuePlaybackDeckVisible' in layouts
    ),
    "Fresh queue visits restore the lower deck": (
        'else if value == .queue' in now_playing
        and 'queueControlsOpen = true' in now_playing
    ),
    "Mac inspector backdrop fills and occludes its whole column": (
        '.frame(maxWidth: .infinity, maxHeight: .infinity)' in mac_shell
        and 'ZStack {\n                Color.black\n                MeshBackdrop(' in mac_shell
    ),
    "UpNextPane tightens only the Queue-to-section gap": (
        'queueStackSpacing: CGFloat = 12' in upnext
        and 'queueHeaderBottomSpacing: CGFloat = 10.5' in upnext
    ),
    "Queue rows use the upstream trailing handle without a visible X": (
        row.count('Image(systemName: "line.3.horizontal")') == 1
        and 'Image(systemName: "xmark")' not in row
        and row.index('ArtworkView') < row.index('line.3.horizontal')
        and 'Button("Remove")' in row
    ),
    "UpNextPane uses the shared playlist picker": (
        "appModel.playlistPicker = PlaylistPickerRequest(" in pill
        and "QueuePlaylistPickerSheet" not in upnext
        and "QueuePlaylistPickerRequest" not in upnext
    ),
    "Queue addToPlaylist extracts videoIds for the shared picker": (
        "entries.compactMap { $0.videoId }" in pill
        and "PlaylistPickerRequest(videoIds: videoIds" in pill
    ),
    "Shared picker creates a playlist with all songs in ActionMenus": all(k in menus for k in [
        'Section("New playlist")', 'private func createPlaylist()', 'LibraryActions.createPlaylist',
        'videoIds: ids',
    ]),
    "UpNextPane rows show checkboxes in selection mode": "checkmark.circle.fill" in upnext,
    "UpNextPane disables reorder during selection": ".moveDisabled(selectionActive)" in upnext,
    "UpNextPane disables swipe deletion during selection": ".deleteDisabled(selectionActive)" in upnext,
    "Queue rows stay interactive during selection": ".disabled(selectionActive)" not in upnext,
    "The queue pill saves, clears with undo and hosts the sleep timer": (
        'QueueActions.listed(controller, history: showHistory)' in pill
        and 'clearUpcomingWithUndo()' in pill
        and 'SleepTimerOptions()' in pill
        and 'Button("Add")' not in upnext
    ),
    "Clear stops the list behind the queue, and undo starts it again": (
        "contextCleared = true" in queue
        and "if edit.stoppedContext { contextCleared = false }" in queue
        and "!contextCleared" in queue
    ),
    "Row remove uses undo variant": "removeQueueItemWithUndo" in upnext,
    "Escape exits selection mode": "selectionActive" in upnext and "queueSelection.clear()" in upnext,
}
for label, passed in checks.items():
    print(f"{'PASS' if passed else 'FAIL'} {label}")
if not all(checks.values()):
    raise SystemExit(1)
PY
