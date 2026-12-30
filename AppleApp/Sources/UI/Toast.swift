import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Transient confirmation for actions that have no other visible result.
///
/// Upstream has this as `QueueActionNotice.kt` plus a `QueueActionNoticeHost` at
/// the root. This port had no equivalent at all, which is why adding to the
/// queue, playing next, downloading, liking, pinning, renaming and de-duplicating
/// all completed *silently* — for actions that are otherwise invisible and, in
/// two cases, destructive.
///
/// Hosted at the root (see `RootView`) and again on every cover, sheet and
/// window drawn over it (`toastHost()`): nothing the root draws can rise above
/// those, so with one host a notice raised in the iPhone's player was shown
/// behind the player. Exactly one host shows a notice, the frontmost.
@MainActor
@Observable
final class ToastCenter {
    /// One center for the app, for the player's own code as well as the views.
    static let shared = ToastCenter()

    /// A place notices can be drawn.
    struct Host {
        let id: UUID
        #if os(macOS)
        weak var window: NSWindow?
        #endif
    }

    /// An optional undo, offered as a trailing button on the banner.
    ///
    /// A struct rather than a tuple so `Notice` stays `Equatable` — the host
    /// animates on the current notice changing, and a closure member would take
    /// the synthesised conformance with it.
    struct Action: Equatable {
        let title: String
        let perform: () -> Void

        static func == (a: Action, b: Action) -> Bool { a.title == b.title }
    }

    struct Notice: Identifiable, Equatable {
        enum Kind: Equatable {
            case success
            case failure
            case info
        }
        let id = UUID()
        let message: String
        let kind: Kind
        var action: Action?
    }

    private(set) var current: Notice?

    /// A track-log viewer request, served by `ToastHost`'s sheet.
    ///
    /// Song menus are ephemeral — a `Menu` or context menu tears its content
    /// down the moment an item is tapped — so a `.sheet` hung off a menu item
    /// is torn down with it and never appears. This rides the one presenter
    /// that is always in the hierarchy instead.
    private(set) var trackLogEntry: QueueEntry?
    /// A destructive-action confirmation, served by `ToastHost`'s sheet.
    /// Same reason as `trackLogEntry`: confirmations raised from menus need a
    /// presenter that outlives the menu.
    private(set) var confirmation: ConfirmationRequest?

    /// In the order they appeared, so the last is on top.
    @ObservationIgnored private var hosts: [Host] = []
    /// The host drawing `current`.
    private(set) var noticeHost: UUID?
    /// The host whose sheet shows the track log or the confirmation. Kept apart
    /// from `noticeHost`, because that sheet hosts notices of its own.
    private(set) var sheetHost: UUID?

    @ObservationIgnored private var dismissTask: Task<Void, Never>?

    /// How long a notice stays. Long enough to read, short enough that a burst of
    /// actions does not stack up.
    private let dwell: Duration = .seconds(3)

    func show(_ message: String, kind: Notice.Kind = .success, action: Action? = nil) {
        // A button needs time to be reached as well as read.
        let floor = action == nil ? dwell : .seconds(6)
        show(message, kind: kind, action: action, dwell: Self.readingDwell(message, floor: floor))
        // These say something went wrong or can be put right, which nothing
        // else on screen tells a VoiceOver listener.
        if kind == .failure || action != nil { Self.announce(message) }
    }

    private static func announce(_ message: String) {
        #if canImport(UIKit)
        UIAccessibility.post(notification: .announcement, argument: message)
        #else
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
        #endif
    }

    func hostAppeared(_ host: Host) {
        hosts.removeAll { $0.id == host.id }
        hosts.append(host)
        #if os(iOS)
        // A cover that opens over a notice takes it along.
        noticeHost = host.id
        #endif
    }

    func hostDisappeared(_ id: UUID) {
        hosts.removeAll { $0.id == id }
        // A sheet that reports success and closes leaves its notice to the
        // screen underneath.
        if noticeHost == id { noticeHost = frontHost() }
        if sheetHost == id { sheetHost = frontHost() }
    }

    private func frontHost() -> UUID? {
        #if os(macOS)
        var window = NSApp.keyWindow ?? NSApp.mainWindow
        while let candidate = window {
            if let host = hosts.last(where: { $0.window === candidate }) { return host.id }
            window = candidate.sheetParent ?? candidate.parent
        }
        return (hosts.last { $0.window?.isVisible == true } ?? hosts.last)?.id
        #else
        return hosts.last?.id
        #endif
    }

    /// Long enough to read the whole message: a short confirmation keeps the
    /// usual three seconds, an explanation of what went wrong (YouTube's bot
    /// check, a lost session) gets about a second per twelve characters, up to
    /// ten. A sentence that is gone before the end of it has been read is a
    /// sentence nobody can act on.
    static func readingDwell(_ message: String, floor: Duration) -> Duration {
        let seconds = min(10, max(Double(floor.components.seconds), 1.5 + Double(message.count) / 12))
        return .milliseconds(Int(seconds * 1000))
    }

    /// Upstream `QueueActionNotice`: the transient "Playing next …" / "Added to
    /// queue" confirmation shown just above the playback pill.
    ///
    /// Shorter dwell than a general toast (2s vs 3s) because queue actions are
    /// high-frequency and back-to-back notices must not stack up. Same bottom
    /// placement as `ToastHost`, which sits above the pill at the root.
    func queueNotice(_ message: String) {
        show(message, kind: .info, dwell: .seconds(2))
    }

    private func show(_ message: String, kind: Notice.Kind, action: Action? = nil, dwell: Duration) {
        dismissTask?.cancel()
        noticeHost = frontHost()
        current = Notice(message: message, kind: kind, action: action)
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: dwell)
            guard !Task.isCancelled else { return }
            self?.current = nil
        }
    }

    /// The outcome of an edit to the account's library, which YouTube can refuse
    /// after the screen has already shown it as made. `done` is for edits
    /// nothing on screen would otherwise confirm.
    func libraryEdit(_ failure: String?, done: String? = nil) {
        if let failure {
            show(String(localized: "Couldn’t update library: \(failure)"), kind: .failure)
        } else if let done {
            show(done)
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        current = nil
    }

    /// Open the per-track playback log viewer for this entry.
    func showTrackLog(_ entry: QueueEntry) {
        sheetHost = frontHost()
        trackLogEntry = entry
    }

    func dismissTrackLog() {
        trackLogEntry = nil
    }

    /// Ask for confirmation before a destructive action. The dialog's Confirm
    /// runs `request.onConfirm`, then clears — so a stale confirm can never
    /// fire twice.
    func requestConfirmation(_ request: ConfirmationRequest) {
        sheetHost = frontHost()
        confirmation = request
    }

    func resolveConfirmation() {
        confirmation?.onConfirm()
        confirmation = nil
    }

    func dismissConfirmation() {
        confirmation = nil
    }
}

/// What `ToastCenter.requestConfirmation` presents.
///
/// A struct with an identity so `ToastHost` can show it with `.sheet(item:)`.
/// The handler is intentionally opaque to the host: the host confirms or
/// cancels, and the caller owns what confirming means.
struct ConfirmationRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirm: String
    let onConfirm: () -> Void
}

/// The host view, placed by `toastHost()` over a whole screen.
///
/// Also the presenter for the track-log viewer and destructive-action
/// confirmations (see `ToastCenter.trackLogEntry` / `confirmation`): both are
/// routinely raised from song menus, whose content is torn down on tap, so
/// hanging their sheets here is what lets them appear at all.
struct ToastHost: View {
    /// The full player shows notices at the top: at the bottom they would cover
    /// the very buttons they report on.
    var edge: VerticalEdge = .bottom
    @Environment(ToastCenter.self) private var center
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var id = UUID()

    private var notice: ToastCenter.Notice? { center.noticeHost == id ? center.current : nil }

    var body: some View {
        // Read here, not in the bindings, so that a change re-renders this.
        let sheets = center.sheetHost == id
        let log = sheets ? center.trackLogEntry : nil
        let request = sheets ? center.confirmation : nil
        VStack {
            if edge == .bottom { Spacer(minLength: 0) }
            if let notice {
                ToastBanner(notice: notice)
                    .transition(reduceMotion ? .opacity
                        : .move(edge: edge == .bottom ? .bottom : .top).combined(with: .opacity))
                    // On the Mac, clear of the floating playback pill (88pt
                    // band, see `MacPillInset`): sitting on it, a wrapped
                    // failure covered the transport it was reporting on.
                    .padding(.bottom, edge == .bottom ? Self.bottomClearance : 0)
                    .padding(.top, edge == .top ? 8 : 0)
                    .padding(.horizontal, 16)
            }
            if edge == .top { Spacer(minLength: 0) }
        }
        .animation(.spring(response: 0.36, dampingFraction: 0.86), value: notice)
        // A toast is decorative confirmation; the action it announces has already
        // happened, and re-announcing it would double up with whatever caused it.
        .allowsHitTesting(notice != nil)
        #if os(macOS)
        .background(ToastWindowReader { center.hostAppeared(.init(id: id, window: $0)) })
        #else
        .onAppear { center.hostAppeared(.init(id: id)) }
        #endif
        .onDisappear { center.hostDisappeared(id) }
        .sheet(item: Binding(
            get: { log },
            set: { if $0 == nil, center.sheetHost == id { center.dismissTrackLog() } }
        )) { entry in
            TrackLogSheet(entry: entry).toastHost()
        }
        .sheet(item: Binding(
            get: { request },
            set: { if $0 == nil, center.sheetHost == id { center.dismissConfirmation() } }
        )) { request in
            ConfirmationDialog(
                title: request.title,
                message: request.message,
                confirm: request.confirm
            ) {
                center.resolveConfirmation()
            }
        }
    }

    #if os(macOS)
    private static let bottomClearance: CGFloat = 96
    #else
    private static let bottomClearance: CGFloat = 8
    #endif
}

extension View {
    /// Lets notices be drawn over this screen. Put it on whatever covers the
    /// screen below: a full-screen cover, a sheet's content, a window's root.
    func toastHost(edge: VerticalEdge = .bottom) -> some View {
        overlay { ToastHost(edge: edge) }
    }
}

#if os(macOS)
/// Tells a host which window it is in, so a notice goes to the one in use.
private struct ToastWindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    final class Probe: NSView {
        var found: ((NSWindow) -> Void)?
        /// It lies over the whole window and must not take its clicks.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // Not during the view update that inserted this.
            DispatchQueue.main.async { [weak self] in self?.found?(window) }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.found = found
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) { probe.found = found }
}
#endif

private struct ToastBanner: View {
    let notice: ToastCenter.Notice
    @Environment(ToastCenter.self) private var center

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.callout)
                .foregroundStyle(tint)
            // Never truncated: the failure messages are the ones that say what
            // to do, and their advice is in the last clause (issue 17).
            Text(notice.message)
                .font(.callout)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let action = notice.action {
                Button(action.title) {
                    action.perform()
                    center.dismiss()
                }
                .buttonStyle(.plain)
                .font(.callout.weight(.semibold))
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        // A capsule only suits one line; a wrapped message in one has its
        // first and last lines cut into by the ends.
        .background(.regularMaterial, in: shape)
        .overlay {
            shape.strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .frame(maxWidth: 420)
        // The whole message on hover too, as issue 17 asked.
        .help(notice.message)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: notice.message.count > 48 ? 18 : 22, style: .continuous)
    }

    private var symbol: String {
        switch notice.kind {
        case .success: "checkmark.circle.fill"
        case .failure: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    private var tint: Color {
        switch notice.kind {
        case .success: .green
        case .failure: .orange
        case .info: .accentColor
        }
    }
}
