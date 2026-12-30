import SwiftUI
import BitChordShared

/// Things done to the queue as a whole, or to the songs picked from it. The
/// pill and the Mac panel's menu both call these, so neither can drift.
@MainActor
enum QueueActions {
    /// What the pane lists, in the order it lists it, with the current song.
    static func listed(_ controller: PlaybackController, history: Bool) -> [QueueEntry] {
        let playing = controller.queue.indices.contains(controller.playingIndex)
            ? [controller.queue[controller.playingIndex]] : []
        return (history ? controller.entries(in: .history) : []) + playing
            + controller.entries(in: .manual)
            + controller.entries(in: .context)
            + controller.entries(in: .autoplay)
    }

    static func addToPlaylist(_ entries: [QueueEntry], _ appModel: AppModel) {
        let videoIds = entries.compactMap { $0.videoId }
        guard !videoIds.isEmpty else {
            ToastCenter.shared.show(String(localized: "There are no playable songs to add."), kind: .info)
            return
        }
        let title = entries.count == 1 ? entries[0].title : ""
        appModel.playlistPicker = PlaylistPickerRequest(
            videoIds: videoIds, title: title, covers: entries.map(\.thumbnailUrl)
        )
    }

    static func setHistory(_ shown: Bool, _ controller: PlaybackController) {
        Haptics.play(shown ? .toggleOn : .toggleOff)
        withAnimation(.easeInOut(duration: 0.25)) { AppSettings.shared.setShowQueueHistory(value: shown) }
        // Otherwise the button lights up and the list looks the same.
        if shown, controller.playingIndex == 0 {
            ToastCenter.shared.queueNotice(String(localized: "Nothing played yet"))
        }
    }

    static func clear(_ controller: PlaybackController) {
        Haptics.play(.select)
        withAnimation(.easeInOut(duration: 0.25)) { _ = controller.clearUpcomingWithUndo() }
    }

    static func download(_ entries: [QueueEntry]) {
        let toast = ToastCenter.shared
        if entries.count == 1 { return SongRatingActions.startDownload(entries[0], toast: toast) }
        var started = 0
        var blocked = false
        for entry in entries {
            switch DownloadStore.shared.download(entry) {
            case .started: started += 1
            case .blockedByWifiOnly: blocked = true
            case .alreadyExists, .ignoredLocalTrack: break
            }
        }
        if started > 0 {
            toast.show(String(localized: "Downloading \(started) songs"))
        } else if blocked {
            toast.show(String(localized: "Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data."), kind: .failure)
        } else {
            toast.show(String(localized: "These songs are already on this device"), kind: .info)
        }
    }
}

/// The queue pane's pill. Shuffle, repeat, AutoPlay and AutoMix sit above the
/// list, so this holds what is done *to* the queue; while songs are being
/// picked, the same four places act on the picked songs instead.
struct QueueActionsPill: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(AppModel.self) private var appModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Over the list rather than in the deck, so it needs glass of its own.
    var floating = false
    @AppStorage("show_queue_history") private var showHistory = false

    var body: some View {
        let selecting = controller.queueSelection.active
        ZStack {
            if selecting {
                selectionActions.transition(.opacity)
            } else {
                queueActions.transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: selecting)
        .modifier(PillBackground(floating: floating))
        .accessibilityElement(children: .contain)
    }

    private var queueActions: some View {
        HStack(spacing: 0) {
            slot("clock.arrow.circlepath", String(localized: "History"), on: showHistory) {
                QueueActions.setHistory(!showHistory, controller)
            }
            .accessibilityValue(showHistory ? "On" : "Off")
            .accessibilityAddTraits(showHistory ? .isSelected : [])
            divider
            slot("music.note.list", String(localized: "Save as Playlist")) {
                Haptics.play(.tap)
                QueueActions.addToPlaylist(QueueActions.listed(controller, history: showHistory), appModel)
            }
            .disabled(controller.queue.isEmpty)
            divider
            SleepTimerSlot(width: slotWidth)
            divider
            slot("text.badge.xmark", String(localized: "Clear Up Next")) {
                QueueActions.clear(controller)
            }
            .disabled(controller.playingIndex + 1 >= controller.queue.count)
        }
    }

    private var selectionActions: some View {
        let picked = controller.selectedQueueIndices
        let entries = picked.map { controller.queue[$0] }
        return HStack(spacing: 0) {
            slot("text.line.first.and.arrowtriangle.forward", String(localized: "Play Next")) {
                act { controller.playNextWithUndo(at: picked) }
            }
            divider
            slot("music.note.list", String(localized: "Add to Playlist")) {
                act { QueueActions.addToPlaylist(entries, appModel) }
            }
            divider
            slot("arrow.down.to.line", String(localized: "Download")) {
                act { QueueActions.download(entries) }
            }
            divider
            slot("text.badge.minus", String(localized: "Remove from Queue")) {
                act { controller.removeQueueEntriesWithUndo(at: picked) }
            }
        }
        .disabled(picked.isEmpty || controller.queueSelection.busy)
    }

    private func act(_ work: () -> Void) {
        Haptics.play(.select)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            work()
            controller.queueSelection.clear()
        }
    }

    private var slotWidth: CGFloat { floating ? 64 : 52 }

    private func slot(
        _ symbol: String, _ label: String, on: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol).queuePillSlot(on: on, width: slotWidth)
        }
        .buttonStyle(PillSlotStyle())
        .accessibilityLabel(label)
        .help(label)
    }

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.20)).frame(width: 1, height: 44)
    }
}

/// Its own view: the countdown changes every second, and only this redraws.
private struct SleepTimerSlot: View {
    @Environment(PlaybackController.self) private var controller
    let width: CGFloat

    var body: some View {
        let status = controller.sleepTimerStatus
        LazyMenu {
            SleepTimerOptions()
        } label: {
            VStack(spacing: 1) {
                Image(systemName: status == nil ? "moon.zzz" : "moon.zzz.fill")
                    .scaledFont(size: controller.sleepDeadline == nil ? 20 : 16, weight: .regular)
                if controller.sleepDeadline != nil, let status {
                    Text(status)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .queuePillSlot(on: status != nil, width: width)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sleep timer")
        .accessibilityValue(status ?? String(localized: "Off"))
        .help("Sleep timer")
    }
}

/// Dims what can't be used now; the plain style leaves it looking ready.
private struct PillSlotStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.55 : 1) : 0.35)
    }
}

private struct PillBackground: ViewModifier {
    let floating: Bool

    func body(content: Content) -> some View {
        if floating {
            content.clipShape(Capsule()).chromeGlass(in: Capsule())
        } else {
            content.background(.white.opacity(0.12)).clipShape(Capsule())
        }
    }
}

private extension View {
    func queuePillSlot(on: Bool, width: CGFloat) -> some View {
        scaledFont(size: 20, weight: .regular)
            .foregroundStyle(on ? Theme.accent : .white.opacity(0.75))
            .frame(width: width, height: 44)
            .background(on ? .white.opacity(0.14) : .clear)
            .contentShape(Rectangle())
    }
}

/// The same actions for the Mac's side panel, which has no transport and so no
/// pill to put them in.
struct QueueActionsMenu: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(AppModel.self) private var appModel
    @AppStorage("show_queue_history") private var showHistory = false

    var body: some View {
        LazyMenu {
            Toggle(isOn: Binding(
                get: { showHistory },
                set: { QueueActions.setHistory($0, controller) }
            )) {
                Label("History", systemImage: "clock.arrow.circlepath")
            }
            Button("Save as Playlist", systemImage: "music.note.list") {
                QueueActions.addToPlaylist(QueueActions.listed(controller, history: showHistory), appModel)
            }
            .disabled(controller.queue.isEmpty)
            SleepTimerMenu()
            Divider()
            Button("Clear Up Next", systemImage: "text.badge.xmark", role: .destructive) {
                QueueActions.clear(controller)
            }
            .disabled(controller.playingIndex + 1 >= controller.queue.count)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 24, height: 32)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More")
        .help("More")
    }
}
