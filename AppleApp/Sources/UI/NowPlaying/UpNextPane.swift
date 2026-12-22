import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
import AVKit
import CoreImage
import CoreImage.CIFilterBuiltins
#if os(iOS)
import UIKit
import AVFAudio
#else
import AppKit
#endif

/// Queue column. The current song stays in the compact header at the top on
/// every platform; the scrolling list contains only history and upcoming tracks.
struct UpNextPane: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel

    var onOpenLyrics: () -> Void = {}
    var collapsesPlaybackDeckOnScroll = false
    var onRevealPlaybackControls: () -> Void = {}
    var onHidePlaybackControls: () -> Void = {}
    @State private var hasScrolledOnce = false
    @State private var playbackDeckScrollTracker = QueuePlaybackDeckScrollTracker()
    @State private var queueSearch = ""
    @State private var showingQueueSearch = false
    @FocusState private var queueSearchFocused: Bool
    /// Cancels a pending focus hop when the pill folds again mid-animation.
    @State private var queueSearchGeneration = 0
    @State private var historyExpanded = false
    @State private var manualExpanded = true
    @State private var contextExpanded = true
    @State private var autoplayExpanded = true
    @AppStorage("show_queue_history") private var showQueueHistory = false
    /// Local mirror of the controller's selection state, so the view rebuilds
    /// when selection changes. The controller owns the source of truth.
    @State private var selectionActive = false
    @State private var selectedCount = 0
    @State private var playlistPickerRequest: QueuePlaylistPickerRequest?

    /// The queue list, one layout on every platform: the current-track header,
    /// playback pills, "Queue" with its search pill and Add, then source-labelled
    /// user, context and AutoPlay sections with trailing drag handles. Removal
    /// stays available through swipe and the row menu, as upstream does.
    @ViewBuilder
    var body: some View {
        queueList
    }

    private var queueList: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The current-track header (artwork, like, menu) stays at the top
            // on every platform. The list below never repeats the current song.
            queueHeader
                .padding(.bottom, Self.queueStackSpacing)
            playbackControlPills
                .padding(.bottom, Self.queueStackSpacing)
            // "Queue" with its search pill and Add on one row, every
            // platform. The pill morphs into the field in place rather than
            // opening a second row, so the list below never moves.
            HStack(alignment: .center, spacing: Self.headerSpacing) {
                if selectionActive {
                    Text("Selected \(selectedCount)")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(2)
                } else {
                    Text("Queue")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(2)
                }
                Spacer(minLength: 0)
                    .layoutPriority(-1)
                if selectionActive {
                    Button("Select All") {
                        controller.queueSelection.selectAll(keys: allQueueRows.map { $0.selectionKey })
                    }
                    .buttonStyle(.plain)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
                    Button("Done") {
                        controller.queueSelection.clear()
                    }
                    .buttonStyle(.plain)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
                } else {
                    if !allQueueRows.isEmpty {
                        queueSearchPill
                            .layoutPriority(1)
                        Button("Select") {
                            controller.queueSelection.start()
                        }
                        .buttonStyle(.plain)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(2)
                        Button("Add") {
                            addEntriesToPlaylist(allQueueRows.map(\.entry))
                        }
                        .buttonStyle(.plain)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(2)
                        .help("Add all to playlist")
                        .accessibilityLabel("Add all \(allQueueRows.count) to playlist")
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, Self.queueHeaderBottomSpacing)
            .id("queueTop")

            if controller.current == nil && manualUpcoming.isEmpty && contextUpcoming.isEmpty && autoplayUpcoming.isEmpty {
                Text("Nothing playing.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.top, 8)
                    .padding(.horizontal, 24)
                Button("Find Music") {
                    appModel.nowPlayingPresented = false
                    appModel.requestedTab = .search
                    appModel.focusSearch = true
                    appModel.searchFocusTrigger &+= 1
                }
                .padding(.horizontal, 24)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    List {
                        if !queueSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           filteredHistoryRows.isEmpty, filteredManualUpcoming.isEmpty,
                           filteredContextUpcoming.isEmpty, filteredAutoplayUpcoming.isEmpty {
                            Text("No queue matches")
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.55))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                        if !filteredHistoryRows.isEmpty {
                            sectionHeader(Text("Previously Played"), accessibilityTitle: String(localized: "Previously Played"), count: filteredHistoryRows.count, expanded: $historyExpanded, section: .history)
                            if historyExpanded {
                                ForEach(filteredHistoryRows) { item in
                                    historyQueueRow(item)
                                }
                            }
                        }
                        if showQueueHistory {
                            // History used to end at the current-track row.
                            // Keep that scroll boundary without drawing the song twice.
                            queueUpcomingAnchor
                        }
                        if !filteredManualUpcoming.isEmpty {
                            sectionHeader(Text(manualSectionTitle), accessibilityTitle: manualSectionTitle, count: filteredManualUpcoming.count, expanded: $manualExpanded, topPadding: Self.primarySectionTopPadding, section: .manual)
                            if manualExpanded {
                                ForEach(Array(filteredManualUpcoming.enumerated()), id: \.element.id) { localIndex, item in
                                    queueListRow(item, section: 0, index: manualUpcoming.firstIndex(where: { $0.index == item.index }) ?? localIndex, rows: manualUpcoming)
                                }
                                .onMove { source, dest in move(source, dest, rows: filteredManualUpcoming) }
                                .onDelete { offsets in remove(offsets, rows: filteredManualUpcoming) }
                            }
                        }
                        if !filteredContextUpcoming.isEmpty {
                            sectionHeader(
                                Text(contextSectionTitle),
                                accessibilityTitle: contextSectionTitle,
                                count: filteredContextUpcoming.count,
                                expanded: $contextExpanded,
                                topPadding: filteredManualUpcoming.isEmpty ? Self.primarySectionTopPadding : 12,
                                section: .context
                            )
                            if contextExpanded {
                                ForEach(Array(filteredContextUpcoming.enumerated()), id: \.element.id) { localIndex, item in
                                    queueListRow(item, section: 1, index: contextUpcoming.firstIndex(where: { $0.index == item.index }) ?? localIndex, rows: contextUpcoming)
                                }
                                .onMove { source, dest in move(source, dest, rows: filteredContextUpcoming) }
                                .onDelete { offsets in remove(offsets, rows: filteredContextUpcoming) }
                            }
                        }
                        if !filteredAutoplayUpcoming.isEmpty {
                            sectionHeader(
                                Text(autoplaySectionTitle),
                                accessibilityTitle: autoplaySectionTitle,
                                count: filteredAutoplayUpcoming.count,
                                expanded: $autoplayExpanded,
                                topPadding: filteredManualUpcoming.isEmpty && filteredContextUpcoming.isEmpty ? Self.primarySectionTopPadding : 12,
                                section: .autoplay
                            )
                            if autoplayExpanded {
                                ForEach(Array(filteredAutoplayUpcoming.enumerated()), id: \.element.id) { localIndex, item in
                                    queueListRow(item, section: 2, index: autoplayUpcoming.firstIndex(where: { $0.index == item.index }) ?? localIndex, rows: autoplayUpcoming)
                                }
                                .onMove { source, dest in move(source, dest, rows: filteredAutoplayUpcoming) }
                                .onDelete { offsets in remove(offsets, rows: filteredAutoplayUpcoming) }
                            }
                        }
                        if queueSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           manualUpcoming.isEmpty, contextUpcoming.isEmpty, autoplayUpcoming.isEmpty {
                            Text("Queue Is Empty")
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.leading, Self.queueContentLeadingGutter)
                                .padding(.trailing, Self.queueContentTrailingGutter)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: Self.primarySectionTopPadding, leading: 0, bottom: 6, trailing: 0))
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    // Keep the primary heading fully opaque. Only the bottom
                    // edge fades; a top mask clips the title and can composite
                    // the List against a black band on iOS.
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black, location: 0.96),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .simultaneousGesture(
                        playbackDeckScrollGesture,
                        including: collapsesPlaybackDeckOnScroll ? .all : .none
                    )
                    .animation(.easeOut(duration: 0.2), value: queueSignature)
                    .onChange(of: controller.playingIndex) { _, _ in
                        if hasScrolledOnce {
                            withAnimation {
                                proxy.scrollTo(showQueueHistory ? "queueUpcomingAnchor" : "queueTop", anchor: .top)
                            }
                        } else {
                            proxy.scrollTo(showQueueHistory ? "queueUpcomingAnchor" : "queueTop", anchor: .top)
                            hasScrolledOnce = true
                        }
                    }
                    .onAppear {
                        guard showQueueHistory else { return }
                        Task { @MainActor in
                            await Task.yield()
                            proxy.scrollTo("queueUpcomingAnchor", anchor: .top)
                            hasScrolledOnce = true
                        }
                    }
                    .onChange(of: showQueueHistory) { _, enabled in
                        guard enabled else { return }
                        withAnimation { proxy.scrollTo("queueUpcomingAnchor", anchor: .top) }
                    }
                }
            }
        }
        .padding(.top, 8)
        .onChange(of: showingQueueSearch) { _, visible in
            guard !visible else { return }
            queueSearchFocused = false
            queueSearch = ""
        }
        .onChange(of: allQueueRows.isEmpty) { _, empty in
            guard empty else { return }
            queueSearchGeneration &+= 1
            queueSearchFocused = false
            showingQueueSearch = false
            queueSearch = ""
        }
        .onDisappear {
            playbackDeckScrollTracker.reset()
            queueSearchGeneration &+= 1
            queueSearchFocused = false
            showingQueueSearch = false
            queueSearch = ""
            if selectionActive { controller.queueSelection.clear() }
        }
        // Escape folds an open queue search back into its magnifier before
        // the window's own cancel shortcut sees the key (on the Mac that
        // shortcut is Back to Library); with the search closed the key falls
        // through untouched. In selection mode, Escape exits selection.
        .onKeyPress(.escape, phases: .down) { _ in
            if selectionActive {
                controller.queueSelection.clear()
                return .handled
            }
            guard showingQueueSearch else { return .ignored }
            closeQueueSearch()
            return .handled
        }
        // Sync local @State mirrors from the controller's observable selection.
        .onChange(of: controller.queueSelection.active) { _, active in
            selectionActive = active
            if !active { selectedCount = 0 }
        }
        .onChange(of: controller.queueSelection.selectedCount) { _, count in
            selectedCount = count
        }
        .onAppear {
            selectionActive = controller.queueSelection.active
            selectedCount = controller.queueSelection.selectedCount
        }
        // Prune selections whose rows have left the queue.
        .onChange(of: controller.queueEditRevision) { _, _ in
            controller.queueSelection.retain(validKeys: controller.allSelectionKeys)
            selectedCount = controller.queueSelection.selectedCount
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let notice = controller.queueUndoManager.notice {
                    undoNoticeBar(notice)
                }
                if selectionActive {
                    selectionActionBar
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 8)
        }
        .sheet(item: $playlistPickerRequest) { request in
            QueuePlaylistPickerSheet(entries: request.entries)
        }
    }

    /// A simultaneous gesture observes direct finger travel without taking the
    /// List's scroll gesture. Only the compact-width iOS queue enables it; Mac
    /// and the two-column layouts keep their playback deck unchanged.
    private var playbackDeckScrollGesture: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                switch playbackDeckScrollTracker.update(translation: Double(value.translation.height)) {
                case .some(.hide):
                    onHidePlaybackControls()
                case .some(.reveal):
                    onRevealPlaybackControls()
                case .none:
                    break
                }
            }
            .onEnded { _ in playbackDeckScrollTracker.reset() }
    }

    // MARK: - Selection action bar

    /// The bottom bar shown in selection mode: Add to Playlist, Remove, Cancel.
    /// Mirrors upstream's `QueueSelectionBar`.
    private var selectionActionBar: some View {
        let selectedRows = allQueueRows.filter { controller.queueSelection.isSelected(key: $0.selectionKey) }
        let hasSelection = !selectedRows.isEmpty
        return HStack(spacing: 12) {
            Button {
                let entries = selectedRows.map { $0.entry }
                addEntriesToPlaylist(entries)
                controller.queueSelection.clear()
            } label: {
                Label("Playlist", systemImage: "plus")
                    .font(.callout.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!hasSelection || controller.queueSelection.busy)

            Button {
                let indices = IndexSet(selectedRows.map { $0.index })
                controller.queueSelection.busy = true
                controller.removeQueueEntriesWithUndo(at: indices)
                controller.queueSelection.busy = false
                controller.queueSelection.clear()
            } label: {
                Label("Remove", systemImage: "trash")
                    .font(.callout.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(!hasSelection || controller.queueSelection.busy)

            Button("Cancel") {
                controller.queueSelection.clear()
            }
            .buttonStyle(.bordered)
            .disabled(controller.queueSelection.busy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Undo notice

    /// The snackbar-style undo notice shown after a removal. Mirrors upstream's
    /// `QueueActionNoticeHost` + `QueueScreenUndo`.
    private func undoNoticeBar(_ notice: QueueUndoManager.QueueUndoNotice) -> some View {
        HStack(spacing: 12) {
            Text(notice.message)
                .font(.callout)
                .foregroundStyle(.white)
                .lineLimit(1)
            Spacer()
            Button("Undo") {
                controller.undoQueueEdit(token: notice.token)
            }
            .buttonStyle(.plain)
            .font(.callout.weight(.semibold))
            .foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    // MARK: - Section actions

    /// Opens the playlist picker for a set of queue entries. Used by the
    /// header's Add action, selection bar, and section headers' Add all.
    private func addEntriesToPlaylist(_ entries: [QueueEntry]) {
        guard !entries.isEmpty else { return }
        playlistPickerRequest = QueuePlaylistPickerRequest(entries: entries)
    }

    /// Keeps the history-to-upcoming scroll boundary without rendering a
    /// second current-track row.
    private var queueUpcomingAnchor: some View {
        Color.clear
            .frame(height: 0)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .id("queueUpcomingAnchor")
    }

    private var historyRows: [QueueRow] {
        guard showQueueHistory, controller.playingIndex > 0 else { return [] }
        return (0..<min(controller.playingIndex, controller.queue.count)).map { index in
            QueueRow(index: index, entry: controller.queue[index])
        }
    }

    private func historyQueueRow(_ item: QueueRow) -> some View {
        let isSelected = controller.queueSelection.isSelected(key: item.selectionKey)
        return HStack(spacing: 10) {
            if selectionActive {
                Button {
                    controller.queueSelection.toggle(key: item.selectionKey)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.body.weight(.medium))
                        .foregroundStyle(isSelected ? Color.accentColor : .white.opacity(0.4))
                        .frame(width: 24, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSelected ? "Deselect \(item.entry.title)" : "Select \(item.entry.title)")
            }
            Button {
                if selectionActive {
                    controller.queueSelection.toggle(key: item.selectionKey)
                } else {
                    controller.playQueueItem(at: item.index)
                }
            } label: {
                HStack(spacing: 12) {
                    ArtworkView(entry: item.entry, side: 44)
                        .clipShape(.rect(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(item.entry.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if item.entry.isExplicit == true {
                                ExplicitMark(color: .white.opacity(0.65), size: 12)
                            }
                        }
                        Text(item.entry.artist)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if !selectionActive {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.55))
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, Self.queueContentLeadingGutter)
        .padding(.trailing, Self.queueContentTrailingGutter)
        .accessibilityLabel(selectionActive
            ? (isSelected ? "Deselect \(item.entry.title)" : "Select \(item.entry.title)")
            : "Play \(item.entry.title), previously played")
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(Self.queueRowInsets)
        .disabled(selectionActive && controller.queueSelection.busy)
    }

    private func queueListRow(_ item: QueueRow, section: Int, index: Int, rows: [QueueRow]) -> some View {
        let isSelected = controller.queueSelection.isSelected(key: item.selectionKey)
        func moveRow(to destination: Int) {
            controller.moveQueueItem(from: item.index, to: destination, within: rows.map(\.index))
        }
        return HStack(spacing: 10) {
            if selectionActive {
                // Selection mode: checkbox leads, tap toggles selection.
                Button {
                    controller.queueSelection.toggle(key: item.selectionKey)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.body.weight(.medium))
                        .foregroundStyle(isSelected ? Color.accentColor : .white.opacity(0.4))
                        .frame(width: 24, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSelected ? "Deselect \(item.entry.title)" : "Select \(item.entry.title)")
            }
            Button {
                if selectionActive {
                    controller.queueSelection.toggle(key: item.selectionKey)
                } else {
                    controller.playQueueItem(at: item.index)
                }
            } label: {
                HStack(spacing: 12) {
                    ArtworkView(entry: item.entry, side: 44)
                        .clipShape(.rect(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(item.entry.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if item.entry.isExplicit == true {
                                ExplicitMark(color: .white.opacity(0.65), size: 12)
                            }
                        }
                        Text(item.entry.artist)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if !selectionActive {
                Image(systemName: "line.3.horizontal")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(width: 28, height: 44, alignment: Self.queueTrailingGlyphAlignment)
                    .contentShape(.rect)
                    .onDrag { NSItemProvider(object: "\(section):\(index)" as NSString) }
                    .accessibilityLabel("Drag to reorder")
            } else {
                Color.clear
                    .frame(width: 24, height: 44)
            }
        }
        .padding(.leading, Self.queueContentLeadingGutter)
        .padding(.trailing, Self.queueContentTrailingGutter)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(Self.queueRowInsets)
        .contextMenu {
            if selectionActive {
                if isSelected {
                    Button("Deselect") {
                        controller.queueSelection.toggle(key: item.selectionKey)
                    }
                } else {
                    Button("Select") {
                        controller.queueSelection.toggle(key: item.selectionKey)
                    }
                }
            } else {
                if index > 0 {
                    Button("Move Earlier") { moveRow(to: index - 1) }
                }
                if index + 1 < rows.count {
                    Button("Move Later") { moveRow(to: index + 1) }
                }
                Button("Remove") { controller.removeQueueItemWithUndo(at: item.index) }
            }
        }
        .accessibilityAction(named: Text("Move Earlier")) {
            guard !selectionActive, index > 0 else { return }
            moveRow(to: index - 1)
        }
        .accessibilityAction(named: Text("Move Later")) {
            guard !selectionActive, index + 1 < rows.count else { return }
            moveRow(to: index + 1)
        }
        .onDrop(of: [.text], delegate: QueueReorderDelegate(section: section, rows: rows, destIndex: index) { from, dest in
            move(IndexSet(integer: from), dest, rows: rows)
        })
        .deleteDisabled(selectionActive)
        .moveDisabled(selectionActive)
        .disabled(selectionActive && controller.queueSelection.busy)
    }

    private var allQueueRows: [QueueRow] { historyRows + manualUpcoming + contextUpcoming + autoplayUpcoming }

    private var filteredHistoryRows: [QueueRow] { filtered(historyRows) }
    private var filteredManualUpcoming: [QueueRow] { filtered(manualUpcoming) }
    private var filteredContextUpcoming: [QueueRow] { filtered(contextUpcoming) }
    private var filteredAutoplayUpcoming: [QueueRow] { filtered(autoplayUpcoming) }

    private var manualSectionTitle: String {
        PlaybackQueuePolicy.sourceTitle(for: .user)
    }

    private var contextSectionTitle: String {
        let context = controller.playbackContext
            ?? contextUpcoming.first?.entry.albumName
            ?? controller.current?.albumName
        return PlaybackQueuePolicy.sourceTitle(for: .context, context: context)
    }

    private var autoplaySectionTitle: String {
        PlaybackQueuePolicy.sourceTitle(for: .autoplay)
    }

    private func filtered(_ rows: [QueueRow]) -> [QueueRow] {
        let query = queueSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        return rows.filter { QueueSearchPolicy.matches(title: $0.entry.title, artist: $0.entry.artist, query: query) }
    }

    /// The four playback-mode pills — Shuffle, Repeat, AutoPlay, AutoMix — in
    /// a horizontal row above the queue header. Each is an equal-width capsule
    /// that fills with the accent color when its mode is active, matching the
    /// dark Now Playing glass aesthetic. Tapping fires a haptic and toggles
    /// the corresponding PlaybackController state. Uses the same four symbols
    /// as the Now Playing queue-modes pill: `shuffle`, `repeat`/`repeat.1`,
    /// `infinity`, and the shared `AutomixGlyph`.
    private var playbackControlPills: some View {
        HStack(spacing: 8) {
            // Shuffle
            Button {
                Haptics.play(controller.shuffleEnabled ? .toggleOff : .toggleOn)
                controller.toggleShuffle()
            } label: {
                Image(systemName: "shuffle")
                    .scaledFont(size: 16, weight: .regular)
                    .foregroundStyle(controller.shuffleEnabled ? Color.accentColor : .white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Capsule().fill(controller.shuffleEnabled ? Color.white.opacity(0.24) : .white.opacity(0.14)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Shuffle")
            .accessibilityValue(controller.shuffleEnabled ? "On" : "Off")
            .accessibilityAddTraits(controller.shuffleEnabled ? [.isButton, .isSelected] : .isButton)
            .help(controller.shuffleEnabled ? "Shuffle on" : "Shuffle off")

            // Repeat — cycles off → all → one
            Button {
                Haptics.play(.select)
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                    controller.cycleRepeat()
                }
            } label: {
                Image(systemName: controller.repeatMode == .one ? "repeat.1" : "repeat")
                    .scaledFont(size: 16, weight: .regular)
                    .foregroundStyle(controller.repeatMode == .off ? .white.opacity(0.75) : Color.accentColor)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Capsule().fill(controller.repeatMode == .off ? Color.white.opacity(0.14) : .white.opacity(0.24)))
                    .contentShape(Capsule())
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Repeat")
            .accessibilityValue(repeatAccessibilityValue)
            .accessibilityAddTraits(controller.repeatMode != .off ? [.isButton, .isSelected] : .isButton)
            .help(repeatHelpText)

            // AutoPlay
            Button {
                Haptics.play(controller.autoplayEnabled ? .toggleOff : .toggleOn)
                controller.toggleAutoplay()
            } label: {
                Image(systemName: "infinity")
                    .scaledFont(size: 16, weight: .regular)
                    .foregroundStyle(controller.autoplayEnabled ? Color.accentColor : .white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Capsule().fill(controller.autoplayEnabled ? Color.white.opacity(0.24) : .white.opacity(0.14)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("AutoPlay")
            .accessibilityValue(controller.autoplayEnabled ? "On" : "Off")
            .accessibilityAddTraits(controller.autoplayEnabled ? [.isButton, .isSelected] : .isButton)
            .help(controller.autoplayEnabled ? "AutoPlay on" : "AutoPlay off")

            // AutoMix
            Button {
                Haptics.play(controller.automixEnabled ? .toggleOff : .toggleOn)
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                    controller.toggleAutomix()
                }
            } label: {
                AutomixGlyph(size: 18)
                    .foregroundStyle(controller.automixEnabled ? Color.accentColor : .white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Capsule().fill(controller.automixEnabled ? Color.white.opacity(0.24) : .white.opacity(0.14)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("AutoMix")
            .accessibilityValue(controller.automixEnabled ? "On" : "Off")
            .accessibilityAddTraits(controller.automixEnabled ? [.isButton, .isSelected] : .isButton)
            .help(controller.automixEnabled ? "AutoMix on, blends tracks together" : "AutoMix off")
        }
        .padding(.horizontal, 24)
    }

    /// VoiceOver value for the Repeat pill: the current cycle step.
    private var repeatAccessibilityValue: String {
        switch controller.repeatMode {
        case .off: "Off"
        case .all: String(localized: "Repeat all")
        case .one: String(localized: "Repeat one")
        }
    }

    /// macOS tooltip for the Repeat pill, naming the current cycle step.
    private var repeatHelpText: String {
        switch controller.repeatMode {
        case .off: String(localized: "Repeat off")
        case .all: String(localized: "Repeat all")
        case .one: String(localized: "Repeat one")
        }
    }

    /// The queue search control, between "Queue" and Add on every platform.
    ///
    /// Collapsed it is the magnifier button; tapped, the same pill morphs into
    /// the field in place, growing leftwards into the header's spare room — the
    /// iPad top bar's search pill pattern rather than a second row, so the
    /// queue list never moves. The trailing close is always there while the
    /// field is open, whether or not there is text: it resets the filter,
    /// drops the keyboard and folds the pill back into the magnifier.
    private var queueSearchPill: some View {
        let open = showingQueueSearch
        return HStack(spacing: open ? 8 : 0) {
            Image(systemName: "magnifyingglass")
                .font(.callout.weight(.semibold))
                .foregroundStyle(open ? .white.opacity(0.55) : Color.accentColor)
                .fixedSize()
                // Collapsed, the glass is the button; open, the field speaks
                // for itself.
                .accessibilityLabel("Search queue")
                .accessibilityAddTraits(.isButton)
                .accessibilityHidden(open)
            if open {
                TextField("Find in queue", text: $queueSearch)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .autocorrectionDisabled()
                    .focused($queueSearchFocused)
                    .submitLabel(.search)
                    .onSubmit { queueSearchFocused = false }
                    .lineLimit(1)
                    .frame(minWidth: 0)
                    .layoutPriority(-1)
                Button(action: closeQueueSearch) {
                    Image(systemName: "xmark")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 20, height: 20)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Close queue search")
            }
        }
        // The inset stays inside the flexible frame. The field takes the
        // header's spare room up to its cap, then yields before the fixed
        // title and trailing buttons when the column becomes narrow.
        .padding(.horizontal, open ? 12 : 0)
        .frame(
            minWidth: 0,
            idealWidth: open ? Self.searchFieldMaxWidth : Self.searchPillSide,
            maxWidth: open ? Self.searchFieldMaxWidth : Self.searchPillSide
        )
        .frame(height: Self.searchPillSide)
        // Clipped so the field and the close button are revealed by the
        // growing capsule instead of overflowing it mid-morph.
        .clipped()
        .background(Capsule().fill(.white.opacity(open ? 0.12 : 0)))
        .contentShape(Capsule())
        .onTapGesture {
            if open {
                queueSearchFocused = true
            } else {
                openQueueSearch()
            }
        }
    }

    /// Opens the queue search. The pill grows first and the field takes focus
    /// only once the glass has settled: raising the keyboard mid-animation
    /// relays the whole page and stalls the pill — the same ordering the iPad
    /// top bar's search pill uses.
    private func openQueueSearch() {
        guard !showingQueueSearch else { return }
        queueSearchGeneration &+= 1
        let generation = queueSearchGeneration
        withAnimation(.smooth(duration: 0.3)) { showingQueueSearch = true }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(330))
            guard generation == queueSearchGeneration, showingQueueSearch else { return }
            queueSearchFocused = true
        }
    }

    /// The pill's trailing close and Escape's target: resets the filter,
    /// dismisses the keyboard and animates the field back into the magnifier.
    private func closeQueueSearch() {
        guard showingQueueSearch else { return }
        queueSearchGeneration &+= 1
        queueSearchFocused = false
        queueSearch = ""
        withAnimation(.smooth(duration: 0.3)) { showingQueueSearch = false }
    }

    private static let headerSpacing: CGFloat = 12
    private static let queueStackSpacing: CGFloat = 12
    private static let queueHeaderBottomSpacing: CGFloat = 10.5
    /// Upstream's 2 pt primary inset, plus 0.25 pt to keep the title's top clear.
    private static let primarySectionTopPadding: CGFloat = 2.25
    private static let searchPillSide: CGFloat = 32
    private static let searchFieldMaxWidth: CGFloat = 280

    /// Headers and rows share explicit gutters and zero List side insets. On
    /// iOS the trailing glyph is aligned to the frame's trailing edge inside
    /// the same 24 pt gutter as Add, aligning visible ink rather than touch
    /// frames. Mac keeps its established centered-frame metrics.
    private static let queueContentLeadingGutter: CGFloat = 24
    #if os(iOS)
    private static let queueContentTrailingGutter: CGFloat = 24
    private static let queueTrailingGlyphAlignment: Alignment = .trailing
    #else
    private static let queueContentTrailingGutter: CGFloat = 8
    private static let queueTrailingGlyphAlignment: Alignment = .center
    #endif
    private static var queueRowInsets: EdgeInsets {
        EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
    }

    private func sectionHeader(
        _ title: Text,
        accessibilityTitle: String,
        count: Int,
        expanded: Binding<Bool>,
        topPadding: CGFloat = 12,
        section: PlaybackController.QueueSection? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Button { expanded.wrappedValue.toggle() } label: {
                    HStack(spacing: 8) {
                        title
                            .font(.headline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.78))
                        Text("\(count)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.55))
                        Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                Spacer()
                // "Add all to playlist" — upstream's QueueAddAllButton on each
                // section heading. Hidden during selection mode and when the
                // section is empty.
                if !selectionActive, let section, count > 0 {
                    Button {
                        addEntriesToPlaylist(controller.entries(in: section))
                    } label: {
                        Image(systemName: "music.note.list")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white.opacity(0.55))
                            .frame(width: 28, height: 28, alignment: Self.queueTrailingGlyphAlignment)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Add all to playlist")
                    .accessibilityLabel("Add all \(count) to playlist")
                }
            }
        }
        .padding(.leading, Self.queueContentLeadingGutter)
        .padding(.trailing, Self.queueContentTrailingGutter)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        // Top spacing belongs only to the row insets; adding content padding too doubles the gap.
        .listRowInsets(EdgeInsets(top: topPadding, leading: 0, bottom: 6, trailing: 0))
        .accessibilityLabel("\(accessibilityTitle), \(count) tracks, \(expanded.wrappedValue ? String(localized: "expanded") : String(localized: "collapsed"))")
    }

    /// Upcoming rows grouped by their actual tier, never by a suffix boundary.
    private var manualUpcoming: [QueueRow] { rows(for: .user) }
    private var contextUpcoming: [QueueRow] { rows(for: .context) }
    private var autoplayUpcoming: [QueueRow] { rows(for: .autoplay) }

    private func rows(for tier: PlaybackQueuePolicy.QueueTier) -> [QueueRow] {
        PlaybackQueuePolicy.upcomingIndices(
            controller.queue, after: controller.playingIndex, tier: tier
        ).map { QueueRow(index: $0, entry: controller.queue[$0]) }
    }

    private var queueHeader: some View {
        HStack(spacing: 12) {
            ArtworkView(entry: controller.current, side: 56)
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
                .artworkDockRest(entry: controller.current, side: 56, radius: 8)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(controller.current?.title ?? String(localized: "Nothing playing"))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if controller.current?.isExplicit == true {
                        ExplicitMark(color: .white.opacity(0.65), size: 14)
                    }
                }
                Text(controller.current?.artist ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if auth.signedIn, controller.current?.videoId != nil {
                GlassCircleButton(
                    system: controller.isLiked ? "star.fill" : "star",
                    selected: controller.isLiked,
                    label: controller.isLiked ? String(localized: "Remove Like") : String(localized: "Like")
                ) { controller.toggleLike() }
            }
            Menu {
                if let current = controller.current {
                    SongActionButtons(entry: current, showSleepTimer: true, showDebugLog: true)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .scaledFont(size: 13, weight: .semibold)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .help("More")
            .accessibilityLabel("More")
        }
        .padding(.horizontal, 24)
    }

    /// What the row-motion animation tracks: every move changes it, nothing
    /// else does.
    private var queueSignature: String {
        (manualUpcoming.map(\.id) + contextUpcoming.map(\.id) + autoplayUpcoming.map(\.id)).joined(separator: "|")
    }

    private func move(_ source: IndexSet, _ dest: Int, rows: [QueueRow]) {
        guard !selectionActive else { return }
        guard let fromLocal = source.first, rows.indices.contains(fromLocal) else { return }
        let clampedDest = min(max(dest, 0), rows.count)
        // SwiftUI sends a pre-remove insertion index; the policy wants the
        // row's final position within this tier's visible positions.
        let destination = clampedDest > fromLocal ? clampedDest - 1 : clampedDest
        guard rows.indices.contains(destination), destination != fromLocal else { return }
        controller.moveQueueItem(
            from: rows[fromLocal].index,
            to: destination,
            within: rows.map(\.index)
        )
    }

    private func remove(_ offsets: IndexSet, rows: [QueueRow]) {
        guard !selectionActive else { return }
        let indices = IndexSet(offsets.compactMap { rows.indices.contains($0) ? rows[$0].index : nil })
        controller.removeQueueEntriesWithUndo(at: indices)
    }
}

/// Reorders within one queue section from the row's drag handle, like
/// upstream: a drag never leaves its section, and neighbours trade slots
/// live as the held row crosses them. The payload carries its section tag so
/// a drop onto the other section's rows is ignored, not misfiled.
private struct QueueReorderDelegate: DropDelegate {
    let section: Int
    let rows: [QueueRow]
    let destIndex: Int
    let onMove: (Int, Int) -> Void

    func validateDrop(info: DropInfo) -> Bool { true }

    func dropEntered(info: DropInfo) {
        guard let provider = info.itemProviders(for: [.text]).first else { return }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String else { return }
            let parts = text.split(separator: ":").map(String.init).compactMap(Int.init)
            guard parts.count == 2, parts[0] == section else { return }
            let from = parts[1]
            guard rows.indices.contains(from), rows.indices.contains(destIndex), from != destIndex else { return }
            Task { @MainActor in onMove(from, destIndex) }
        }
    }

    func performDrop(info: DropInfo) -> Bool { true }
}

private struct QueueRow: Identifiable {
    let index: Int
    let entry: QueueEntry
    var id: String { "\(index)-\(entry.id)" }
    /// Stable selection key: entry id + queue index tiebreaker for duplicates.
    var selectionKey: String { "\(entry.id)#\(index)" }
}

// MARK: - Queue playlist picker

private struct QueuePlaylistPickerRequest: Identifiable {
    let id = UUID()
    let entries: [QueueEntry]
}

/// A self-contained playlist picker for adding multiple queue entries to a
/// playlist at once. The app's existing `PlaylistPickerView` handles a single
/// videoId; the queue's bulk "add to playlist" needs to fan a set of entries
/// out to one or more playlists, so this sheet lists the user's playlists with
/// checkboxes, creates a new playlist when requested, and adds every entry.
private struct QueuePlaylistPickerSheet: View {
    let entries: [QueueEntry]
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast
    @State private var playlists: [UserPlaylistDTO] = []
    @State private var selected: Set<String> = []
    @State private var title = ""
    @State private var privacy = "PRIVATE"
    @State private var adding = false
    @State private var error: String?

    private var videoIDs: [String] { entries.compactMap { $0.videoId } }

    var body: some View {
        NavigationStack {
            List {
                Section("New playlist") {
                    TextField("Title", text: $title)
                    Picker("Privacy", selection: $privacy) {
                        Text("Private").tag("PRIVATE")
                        Text("Unlisted").tag("UNLISTED")
                        Text("Public").tag("PUBLIC")
                    }
                    Button("Create") { createPlaylist() }
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || adding)
                }
                Section("Your playlists") {
                    if playlists.isEmpty && !adding {
                        Text("No playlists yet")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(playlists, id: \.playlistId) { playlist in
                        Button {
                            if selected.contains(playlist.playlistId) {
                                selected.remove(playlist.playlistId)
                            } else {
                                selected.insert(playlist.playlistId)
                            }
                        } label: {
                            HStack {
                                Image(systemName: selected.contains(playlist.playlistId) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(playlist.playlistId) ? Color.accentColor : .secondary)
                                Text(playlist.title)
                                Spacer()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .disabled(adding)
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Add \(entries.count) to Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(adding)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { addToSelected() }
                        .disabled(selected.isEmpty || adding)
                }
            }
            .task { playlists = await LibraryActions.userPlaylists() }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 480)
        #endif
    }

    /// Adds every entry to every ticked playlist; stays open naming any that
    /// refused, so a partial success is not reported as a whole one.
    private func addToSelected() {
        guard !videoIDs.isEmpty else {
            error = String(localized: "There are no playable songs to add.")
            return
        }
        adding = true
        error = nil
        let ids = selected
        let message = ids.count == 1
            ? String(localized: "Added to playlist")
            : String(localized: "Added to \(ids.count) playlists")
        Task {
            let failures = await add(videoIDs, to: ids)
            await finish(failures, successMessage: message)
        }
    }

    /// Creates the playlist with the first song, then fills it with the rest.
    /// This uses the existing single-song bridge without dropping queue rows.
    private func createPlaylist() {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !videoIDs.isEmpty else {
            error = String(localized: "There are no playable songs to add.")
            return
        }
        adding = true
        error = nil
        let selectedPrivacy = privacy
        let ids = videoIDs
        let message = String(localized: "Added to \(name)")
        Task {
            guard let json = await LibraryActions.createPlaylist(
                title: name, privacy: selectedPrivacy, videoId: ids[0]
            ), let playlistID = Self.playlistID(from: json) else {
                adding = false
                error = String(localized: "Couldn't create \(name).")
                toast.show(error ?? String(localized: "Couldn't create playlist."), kind: .failure)
                return
            }
            title = ""
            let failures = await add(Array(ids.dropFirst()), to: [playlistID])
            await finish(failures, successMessage: message)
        }
    }

    private func add(_ ids: [String], to playlistIDs: Set<String>) async -> [String] {
        await withTaskGroup(of: (String, String?).self) { group in
            for playlistID in playlistIDs {
                for videoID in ids {
                    group.addTask {
                        (playlistID, await LibraryActions.addToPlaylist(playlistId: playlistID, videoId: videoID))
                    }
                }
            }
            var failed: [String] = []
            for await (id, err) in group where err != nil { failed.append(id) }
            return Array(Set(failed))
        }
    }

    private func finish(_ failures: [String], successMessage: String) async {
        if failures.isEmpty {
            adding = false
            toast.show(successMessage)
            dismiss()
            return
        }
        playlists = await LibraryActions.userPlaylists()
        adding = false
        let names = playlists.filter { failures.contains($0.playlistId) }.map(\.title)
        error = names.isEmpty
            ? String(localized: "Couldn't add to the selected playlist.")
            : String(localized: "Couldn't add to \(names.joined(separator: String(", ")))")
        selected = Set(failures)
        toast.show(error ?? String(localized: "Couldn't add to playlist."), kind: .failure)
    }

    private static func playlistID(from json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else { return nil }
        return dictionary["playlistId"] as? String
    }
}
