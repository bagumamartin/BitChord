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

/// Queue column. The current song stays in the compact player header when
/// there is no neighbouring player column (portrait); wide layouts already have
/// that information beside the queue, so they omit the duplicate header.
struct UpNextPane: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(AuthController.self) private var auth
    @Environment(AppModel.self) private var appModel

    var showsCurrentTrackHeader = true
    var onOpenLyrics: () -> Void = {}
    @State private var hasScrolledOnce = false
    @State private var queueSearch = ""
    @State private var showingQueueSearch = false
    @FocusState private var queueSearchFocused: Bool
    /// Cancels a pending focus hop when the pill folds again mid-animation.
    @State private var queueSearchGeneration = 0
    /// Measured header geometry, so the expanded field fits in the room
    /// between the title and Clear instead of overlapping either.
    @State private var queueHeaderWidth: CGFloat = 0
    @State private var queueTitleWidth: CGFloat = 0
    @State private var clearButtonWidth: CGFloat = 0
    @State private var historyExpanded = false
    @State private var manualExpanded = true
    @State private var autoplayExpanded = true
    @AppStorage("show_queue_history") private var showQueueHistory = false
    /// Local mirror of the controller's selection state, so the view rebuilds
    /// when selection changes. The controller owns the source of truth.
    @State private var selectionActive = false
    @State private var selectedCount = 0
    @State private var playlistPickerEntries: [QueueEntry] = []
    @State private var showingPlaylistPicker = false

    /// The queue list, one layout on every platform: "Queue" with its search
    /// pill and Clear, a "Now playing" section for the current track, "Up next"
    /// with drag handles left and remove buttons right, and the AutoPlay
    /// section. iPad and mac used to render a separate "Continue Playing"
    /// list (no sections, swipe-only delete); the two layouts disagreed about
    /// what a queue is, so there is one now.
    @ViewBuilder
    var body: some View {
        queueList
    }

    private var queueList: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The big current-track header (artwork, like, menu) only where
            // the artwork column is absent. iPad landscape and mac show all
            // of that on the left already; repeating it here doubles the
            // song, the like and the menu.
            if showsCurrentTrackHeader {
                queueHeader
            }
            playbackControlPills
            // "Queue" with its search pill and Clear on one row, every
            // platform. The pill morphs into the field in place rather than
            // opening a second row, so the list below never moves.
            HStack(alignment: .center, spacing: Self.headerSpacing) {
                if selectionActive {
                    Text("Selected \(selectedCount)")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { queueTitleWidth = $0 }
                } else {
                    Text("Queue")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { queueTitleWidth = $0 }
                }
                Spacer()
                if selectionActive {
                    Button("Select All") {
                        controller.queueSelection.selectAll(keys: allQueueRows.map { $0.selectionKey })
                    }
                    .buttonStyle(.plain)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    Button("Done") {
                        controller.queueSelection.clear()
                    }
                    .buttonStyle(.plain)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                } else {
                    if !allQueueRows.isEmpty {
                        queueSearchPill
                        Button("Select") {
                            controller.queueSelection.start()
                        }
                        .buttonStyle(.plain)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    }
                    if showsClearButton {
                        Button("Clear") { controller.clearUpcomingWithUndo() }
                            .buttonStyle(.plain)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { clearButtonWidth = $0 }
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { queueHeaderWidth = $0 }
            .padding(.horizontal, 24)
            .id("queueTop")

            if controller.current == nil && manualUpcoming.isEmpty && autoplayUpcoming.isEmpty {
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
                           filteredHistoryRows.isEmpty, filteredManualUpcoming.isEmpty, filteredAutoplayUpcoming.isEmpty {
                            Text("No queue matches")
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.55))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                        if !filteredHistoryRows.isEmpty {
                            sectionHeader("Previously Played", accessibilityTitle: "Previously Played", count: filteredHistoryRows.count, expanded: $historyExpanded, section: .history)
                            if historyExpanded {
                                ForEach(filteredHistoryRows) { item in
                                    historyQueueRow(item)
                                }
                            }
                        }
                        if controller.current != nil {
                            Text("Now playing")
                                .font(.headline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(.top, 12)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 12, leading: 24, bottom: 6, trailing: 24))
                            currentQueueRow
                        }
                        if !filteredManualUpcoming.isEmpty {
                            sectionHeader("Up next", accessibilityTitle: "Up next", count: filteredManualUpcoming.count, expanded: $manualExpanded, topPadding: 16, section: .manual)
                            if manualExpanded {
                                ForEach(Array(filteredManualUpcoming.enumerated()), id: \.element.id) { localIndex, item in
                                    queueListRow(item, section: 0, index: manualUpcoming.firstIndex(where: { $0.index == item.index }) ?? localIndex, rows: manualUpcoming)
                                }
                                .onMove { source, dest in move(source, dest, rows: filteredManualUpcoming) }
                                .onDelete { offsets in remove(offsets, rows: filteredManualUpcoming) }
                                .disabled(selectionActive)
                            }
                        }
                        if controller.autoplayEnabled || !autoplayUpcoming.isEmpty {
                            sectionHeader(
                                "AutoPlay",
                                accessibilityTitle: "AutoPlay",
                                count: filteredAutoplayUpcoming.count,
                                expanded: $autoplayExpanded,
                                section: .autoplay,
                                explanation: autoplayExplanation
                            )
                            if autoplayExpanded && autoplayUpcoming.isEmpty {
                                Text("Similar music will keep playing")
                                    .font(.callout)
                                    .foregroundStyle(.white.opacity(0.55))
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 0, leading: 24, bottom: 6, trailing: 24))
                            }
                            if autoplayExpanded && !filteredAutoplayUpcoming.isEmpty {
                                ForEach(Array(filteredAutoplayUpcoming.enumerated()), id: \.element.id) { localIndex, item in
                                    queueListRow(item, section: 1, index: autoplayUpcoming.firstIndex(where: { $0.index == item.index }) ?? localIndex, rows: autoplayUpcoming)
                                }
                                .onMove { source, dest in move(source, dest, rows: filteredAutoplayUpcoming) }
                                .onDelete { offsets in remove(offsets, rows: filteredAutoplayUpcoming) }
                                .disabled(selectionActive)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.04),
                                .init(color: .black, location: 0.96),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .animation(.easeOut(duration: 0.2), value: queueSignature)
                    .onChange(of: controller.playingIndex) { _, _ in
                        if hasScrolledOnce {
                            withAnimation {
                                proxy.scrollTo(showQueueHistory ? "nowPlaying" : "queueTop", anchor: .top)
                            }
                        } else {
                            proxy.scrollTo(showQueueHistory ? "nowPlaying" : "queueTop", anchor: .top)
                            hasScrolledOnce = true
                        }
                    }
                    .onAppear {
                        guard showQueueHistory else { return }
                        Task { @MainActor in
                            await Task.yield()
                            proxy.scrollTo("nowPlaying", anchor: .top)
                            hasScrolledOnce = true
                        }
                    }
                    .onChange(of: showQueueHistory) { _, enabled in
                        guard enabled else { return }
                        withAnimation { proxy.scrollTo("nowPlaying", anchor: .top) }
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
        .sheet(isPresented: $showingPlaylistPicker) {
            QueuePlaylistPickerSheet(entries: playlistPickerEntries)
        }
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

    /// Opens the playlist picker for a set of queue entries. Used by both the
    /// selection bar's "Playlist" action and the section headers' "Add all".
    private func addEntriesToPlaylist(_ entries: [QueueEntry]) {
        guard !entries.isEmpty else { return }
        playlistPickerEntries = entries
        showingPlaylistPicker = true
    }

    private var currentQueueRow: some View {
        Button {
            let at = controller.playingIndex
            if controller.queue.indices.contains(at) {
                controller.playQueueItem(at: at)
            }
        } label: {
            HStack(spacing: 12) {
                ArtworkView(entry: controller.current, side: 40)
                    .clipShape(.rect(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(controller.current?.title ?? "")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if controller.current?.isExplicit == true {
                            ExplicitMark(color: .white.opacity(0.65), size: 12)
                        }
                    }
                    ArtistCreditText(
                        credit: controller.current?.artist ?? "",
                        artistId: controller.current?.artistId,
                        font: .caption,
                        color: .white.opacity(0.65)
                    )
                }
                Spacer(minLength: 0)
                Image(systemName: "waveform")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white)
                    .accessibilityLabel("Now playing")
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .id("nowPlaying")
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
        .accessibilityLabel(selectionActive
            ? (isSelected ? "Deselect \(item.entry.title)" : "Select \(item.entry.title)")
            : "Play \(item.entry.title), previously played")
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 6, leading: 24, bottom: 6, trailing: 20))
        .disabled(selectionActive && controller.queueSelection.busy)
    }

    private func queueListRow(_ item: QueueRow, section: Int, index: Int, rows: [QueueRow]) -> some View {
        let isSelected = controller.queueSelection.isSelected(key: item.selectionKey)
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
            } else {
                Image(systemName: "line.3.horizontal")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(width: 20, height: 44)
                    .contentShape(.rect)
                    .onDrag { NSItemProvider(object: "\(section):\(index)" as NSString) }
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
                Button {
                    controller.removeQueueItemWithUndo(at: item.index)
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 32, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(item.entry.title) from queue")
            }
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 6, leading: 24, bottom: 6, trailing: 20))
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
                    Button("Move Earlier") { controller.moveQueueItem(from: item.index, to: item.index - 1) }
                }
                if index + 1 < rows.count {
                    Button("Move Later") { controller.moveQueueItem(from: item.index, to: item.index + 1) }
                }
                Button("Remove") { controller.removeQueueItemWithUndo(at: item.index) }
            }
        }
        .accessibilityAction(named: Text("Move Earlier")) {
            guard !selectionActive, index > 0 else { return }
            controller.moveQueueItem(from: item.index, to: item.index - 1)
        }
        .accessibilityAction(named: Text("Move Later")) {
            guard !selectionActive, index + 1 < rows.count else { return }
            controller.moveQueueItem(from: item.index, to: item.index + 1)
        }
        .onDrop(of: [.text], delegate: QueueReorderDelegate(section: section, rows: rows, destIndex: index) { from, dest in
            move(IndexSet(integer: from), dest, rows: rows)
        })
        .disabled(selectionActive && controller.queueSelection.busy)
    }

    private var autoplayStart: Int { controller.autoplaySectionStart }

    private var allQueueRows: [QueueRow] { historyRows + manualUpcoming + autoplayUpcoming }

    private var filteredHistoryRows: [QueueRow] { filtered(historyRows) }
    private var filteredManualUpcoming: [QueueRow] { filtered(manualUpcoming) }
    private var filteredAutoplayUpcoming: [QueueRow] { filtered(autoplayUpcoming) }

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
                    .foregroundStyle(controller.shuffleEnabled ? .white : .white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Capsule().fill(controller.shuffleEnabled ? Color.accentColor : .white.opacity(0.14)))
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
                    .foregroundStyle(controller.repeatMode == .off ? .white.opacity(0.75) : .white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Capsule().fill(controller.repeatMode == .off ? .white.opacity(0.14) : Color.accentColor))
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
                    .foregroundStyle(controller.autoplayEnabled ? .white : .white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Capsule().fill(controller.autoplayEnabled ? Color.accentColor : .white.opacity(0.14)))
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
                    .foregroundStyle(controller.automixEnabled ? .white : .white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Capsule().fill(controller.automixEnabled ? Color.accentColor : .white.opacity(0.14)))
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
        case .all: "Repeat all"
        case .one: "Repeat one"
        }
    }

    /// macOS tooltip for the Repeat pill, naming the current cycle step.
    private var repeatHelpText: String {
        switch controller.repeatMode {
        case .off: "Repeat off"
        case .all: "Repeat all"
        case .one: "Repeat one"
        }
    }

    /// Explanation shown under the AutoPlay section header, mirroring upstream's
    /// `queue_from_autoplay*` strings. Names what AutoPlay is doing right now:
    /// paused under repeat-all, skipped under repeat-one, or filling the tail.
    private var autoplayExplanation: String {
        if !controller.autoplayEnabled {
            return "AutoPlay is off"
        }
        switch controller.repeatMode {
        case .all:
            return "Queue is repeating — AutoPlay paused"
        case .one:
            return "Track is repeating — skip for similar music"
        case .off:
            return autoplayUpcoming.isEmpty
                ? "Similar music will keep playing"
                : "Similar music, selected to play next"
        }
    }

    /// The queue search control, between "Queue" and Clear on every platform.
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
                Button(action: closeQueueSearch) {
                    Image(systemName: "xmark")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 20, height: 20)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close queue search")
            }
        }
        // Horizontal inset inside the fixed outer frame: padding before
        // .frame() means the frame constrains the padded content, so the
        // glass and close button sit 12 pt off the capsule edges without
        // widening the pill. Collapsed, the inset is zero and the 32 pt
        // magnifier is unchanged.
        .padding(.horizontal, open ? 12 : 0)
        .frame(width: open ? queueSearchFieldWidth : Self.searchPillSide, height: Self.searchPillSide)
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

    /// Whether the header carries the Clear button, which the expanded
    /// field's measured width has to leave room for.
    private var showsClearButton: Bool { !manualUpcoming.isEmpty || !autoplayUpcoming.isEmpty }

    /// The expanded field's width: the room measured between the "Queue"
    /// title and Clear, capped so a wide column does not stretch it and
    /// floored so it stays usable. On a narrow column it fits whatever is
    /// left rather than overlapping the title or pushing Clear out.
    private var queueSearchFieldWidth: CGFloat {
        guard queueHeaderWidth > 0 else { return 220 }
        let gaps = Self.headerSpacing * (showsClearButton ? 3 : 2) + 8
        let reserved = queueTitleWidth + (showsClearButton ? clearButtonWidth : 0) + gaps
        let available = max(0, queueHeaderWidth - reserved)
        let fitted = min(available, Self.searchFieldMaxWidth)
        return max(fitted, min(Self.searchFieldMinWidth, available))
    }

    private static let headerSpacing: CGFloat = 12
    private static let searchPillSide: CGFloat = 32
    private static let searchFieldMaxWidth: CGFloat = 280
    private static let searchFieldMinWidth: CGFloat = 140

    private func sectionHeader(
        _ title: LocalizedStringKey,
        accessibilityTitle: String,
        count: Int,
        expanded: Binding<Bool>,
        topPadding: CGFloat = 12,
        section: PlaybackController.QueueSection? = nil,
        explanation: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Button { expanded.wrappedValue.toggle() } label: {
                    HStack(spacing: 8) {
                        Text(title)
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
                            .frame(width: 28, height: 28)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Add all to playlist")
                    .accessibilityLabel("Add all \(count) to playlist")
                }
            }
            if let explanation {
                Text(explanation)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(2)
            }
        }
        .padding(.top, topPadding)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: topPadding, leading: 24, bottom: 6, trailing: 24))
        .accessibilityLabel("\(accessibilityTitle), \(count) tracks, \(expanded.wrappedValue ? "expanded" : "collapsed")")
    }

    /// Upcoming manual rows — never includes AutoPlay, never the playing track.
    private var manualUpcoming: [QueueRow] {
        rows(in: controller.firstMovableQueueIndex..<autoplayStart)
    }

    private var autoplayUpcoming: [QueueRow] {
        rows(in: autoplayStart..<controller.queue.count)
    }

    private func rows(in range: Range<Int>) -> [QueueRow] {
        guard range.lowerBound < range.upperBound else { return [] }
        return range.compactMap { index in
            guard controller.queue.indices.contains(index) else { return nil }
            return QueueRow(index: index, entry: controller.queue[index])
        }
    }

    private var queueHeader: some View {
        HStack(spacing: 12) {
            ArtworkView(entry: controller.current, side: 56)
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(controller.current?.title ?? "Nothing playing")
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
                    label: controller.isLiked ? "Remove Like" : "Like"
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
        (manualUpcoming.map(\.id) + autoplayUpcoming.map(\.id)).joined(separator: "|")
    }

    private func move(_ source: IndexSet, _ dest: Int, rows: [QueueRow]) {
        guard !selectionActive else { return }
        guard let fromLocal = source.first, rows.indices.contains(fromLocal) else { return }
        let fromQueue = rows[fromLocal].index
        let clampedDest = min(max(dest, 0), rows.count)
        // SwiftUI sends the pre-remove insertion index. For a filtered list the
        // next visible row can be several queue slots away, so the usual
        // adjacent destination must be rejected before mapping it to a queue index.
        if clampedDest == fromLocal + 1 { return }
        let toQueue: Int
        if clampedDest >= rows.count {
            toQueue = (rows.last?.index ?? fromQueue) + 1
        } else {
            toQueue = rows[clampedDest].index
        }
        controller.moveQueue(from: IndexSet(integer: fromQueue), to: toQueue)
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

/// A self-contained playlist picker for adding multiple queue entries to a
/// playlist at once. The app's existing `PlaylistPickerView` handles a single
/// videoId; the queue's bulk "add to playlist" needs to fan a set of entries
/// out to one or more playlists, so this sheet lists the user's playlists with
/// checkboxes and adds every entry to every ticked playlist.
private struct QueuePlaylistPickerSheet: View {
    let entries: [QueueEntry]
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [UserPlaylistDTO] = []
    @State private var selected: Set<String> = []
    @State private var adding = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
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
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Add \(entries.count) to Playlist")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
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
        adding = true
        let ids = selected
        let videoIds = entries.compactMap { $0.videoId }
        Task {
            let failures = await withTaskGroup(of: (String, String?).self) { group in
                for playlistId in ids {
                    for videoId in videoIds {
                        group.addTask {
                            (playlistId, await LibraryActions.addToPlaylist(playlistId: playlistId, videoId: videoId))
                        }
                    }
                }
                var failed: [String] = []
                for await (id, err) in group where err != nil { failed.append(id) }
                return Array(Set(failed))
            }
            adding = false
            if failures.isEmpty {
                dismiss()
            } else {
                let names = playlists.filter { failures.contains($0.playlistId) }.map(\.title)
                error = "Couldn't add to " + names.joined(separator: ", ")
                selected = Set(failures)
            }
        }
    }
}
