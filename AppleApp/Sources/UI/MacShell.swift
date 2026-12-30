#if os(macOS)
import SwiftUI
import AppKit
import BitChordShared

/// Stable identifiers for the window toolbar's own controls, so toolbar
/// customisation and SwiftUI's own diffing keep track of them.
enum MacToolbarItemID {
    static let searchField = "bitchord.searchField"
    static let searchSource = "bitchord.searchSource"
    static let account = "bitchord.account"
    static let downloads = "bitchord.downloads"
}

/// Which panel is open beside the library.
///
/// Lyrics and the queue used to be destinations *inside* the full player, which
/// on the Mac meant the whole window. Music keeps them in a trailing inspector
/// so the library stays where it is while you read the lyrics — this is that
/// panel, and the player keeps them too for when it is open.
enum MacInspectorKind: String, Identifiable {
    case lyrics
    case queue

    var id: String { rawValue }

    var label: String {
        self == .lyrics ? String(localized: "Lyrics") : String(localized: "Queue")
    }
}

extension EnvironmentValues {
    /// The inspector the pill's lyrics and queue buttons open and close.
    @Entry var macInspectorSelection: Binding<MacInspectorKind?> = .constant(nil)
    /// The main window's account sheet, owned by `MacWindowAccountToolbar`.
    @Entry var macAccountSheet: Binding<Bool> = .constant(false)
}

/// The main window's trailing controls: account, then Downloads.
struct MacWindowControls: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(id: MacToolbarItemID.account, placement: .primaryAction) {
            MacAccountToolbarButton()
        }
        ToolbarItem(id: MacToolbarItemID.downloads, placement: .primaryAction) {
            MacDownloadsButton()
        }
    }
}

/// The floating pill under a page in the browse stack. Each page carries it,
/// the root and every pushed one: an inset on the stack itself reaches only
/// its root page.
struct MacPillInset: ViewModifier {
    @State private var windowWidth: CGFloat = 0
    @Environment(\.macInspectorSelection) private var inspector
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let inspectorOpen = inspector.wrappedValue != nil
        // Only a window that is actually narrow gets the icon bar over the
        // pill. Keying it off a collapsed sidebar too put an iPhone-style
        // tab bar on top of the pill in a full-width window, and the
        // window's width reads 0 until AppKit reports it, which flashed
        // the bar on every page's first frame. A collapsed sidebar is one
        // click on the toolbar's sidebar button away.
        let compact = windowWidth > 0 && windowWidth < 900
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: compact ? 8 : 0) {
                if compact {
                    MacCompactNavigationBar()
                }
                PlaybackPill()
                    .frame(maxWidth: compact ? 620 : 940)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity)
            }
            .frame(height: compact ? 116 : 88, alignment: .bottom)
            // Glide the floating pill clear of the trailing Queue/Lyrics drawer
            // so the pill stays centered in the open canvas and its toggles
            // remain unobstructed without reflowing the browse content above.
            .padding(.trailing, inspectorOpen ? MacInspectorDrawer.width : 0)
            .animation(
                reduceMotion ? nil : MacInspectorDrawer.slideAnimation(opening: inspectorOpen),
                value: inspectorOpen
            )
        }
        .background(WindowWidthReader { windowWidth = $0 }.frame(width: 0, height: 0))
    }
}

/// Sidebar destinations stay reachable after the split view becomes too narrow
/// to show its leading column. The playback pill remains directly below them.
private struct MacCompactNavigationBar: View {
    @Environment(AppModel.self) private var appModel
    @SceneStorage("bitchord.selectedTab") private var selectedTab = AppModel.Tab.home.rawValue

    private let tabs: [(AppModel.Tab, String, String)] = [
        (.home, "Home", "house"),
        (.explore, "Explore", "safari"),
        (.radio, "Radio", "dot.radiowaves.left.and.right"),
        (.library, "Library", "music.note.list"),
        (.search, "Search", "magnifyingglass")
    ]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(tabs.indices, id: \.self) { index in
                let (tab, title, symbol) = tabs[index]
                Button {
                    appModel.requestedTab = tab
                } label: {
                    Label(title.localizedLabel, systemImage: symbol)
                        .labelStyle(.iconOnly)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .contentShape(Capsule())
                        .foregroundStyle(selectedTab == tab.rawValue ? Color.accentColor : Color.primary)
                        .background {
                            if selectedTab == tab.rawValue { Capsule().fill(Color.accentColor.opacity(0.12)) }
                        }
                }
                .buttonStyle(.plain)
                .help(title.localizedLabel)
                .accessibilityLabel(title.localizedLabel)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: 325)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(0.08), lineWidth: 1))
    }
}

private struct WindowWidthReader: NSViewRepresentable {
    var onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ReaderView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ReaderView)?.onChange = onChange
        (nsView as? ReaderView)?.reportWidth()
    }

    private final class ReaderView: NSView {
        var onChange: ((CGFloat) -> Void)?
        private var resizeObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
            resizeObserver = window.map { observedWindow in
                NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: observedWindow, queue: .main) { [weak self] _ in
                    self?.reportWidth()
                }
            }
            reportWidth()
        }

        func reportWidth() { onChange?(window?.frame.width ?? 0) }
    }
}

/// Account and profile switching is a first-class toolbar destination on Mac,
/// matching the account control used by the other Apple shells.
private struct MacAccountToolbarButton: View {
    @Environment(AuthController.self) private var auth
    @Environment(\.macAccountSheet) private var isPresented

    @MainActor
    private static func toolbarIcon(_ image: Image) -> NSImage? {
        let renderer = ImageRenderer(content: image.resizable().scaledToFill()
            .frame(width: 24, height: 24).clipShape(Circle()))
        renderer.scale = 2
        guard let pixels = renderer.cgImage else { return nil }
        return NSImage(cgImage: pixels, size: NSSize(width: 24, height: 24))
    }

    var body: some View {
        Menu {
            Button(auth.signedIn ? "Account and Profiles" : "Sign In", systemImage: "person.crop.circle") {
                isPresented.wrappedValue = true
            }
        } label: {
            Group {
                if auth.signedIn, let photo = auth.accountPhotoUrl {
                    // AppKit can extract the original image from a Menu label,
                    // bypassing SwiftUI's frame and clip. Give it only the crop.
                    AsyncImage(url: URL(string: photo)) { phase in
                        if let image = phase.image, let icon = Self.toolbarIcon(image) {
                            Image(nsImage: icon).renderingMode(.original)
                        } else {
                            Avatar(url: nil, name: auth.accountName ?? String(localized: "Account"), side: 24, host: .macToolbar)
                        }
                    }
                    .frame(width: 24, height: 24)
                } else if auth.signedIn, let name = auth.accountName, !name.isEmpty {
                    Avatar(url: nil, name: name, side: 24, host: .macToolbar)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle")
                        .font(.title3)
                }
            }
            .frame(width: 28, height: 28)
            .contentShape(Circle())
        }
        .help(auth.signedIn ? "Account and profiles" : "Sign in")
        .accessibilityLabel(auth.signedIn ? "Account and profiles" : "Sign in")
    }
}

struct MacWindowAccountToolbar: ViewModifier {
    @State private var presentsAccount = false

    func body(content: Content) -> some View {
        // The button itself is in `MacWindowControls`; this owns its sheet.
        content
            .environment(\.macAccountSheet, $presentsAccount)
            .sheet(isPresented: $presentsAccount) {
                AccountProfileSheet()
            }
    }
}

// MARK: - Settings window

/// Puts its window's toolbar in the unified style: one titlebar row holding
/// the traffic lights, the toolbar items and the title. A Settings scene opens
/// with the preferences style (a title strip over a separate toolbar row) and
/// does not take the scene-level toolbar style.
struct UnifiedTitlebar: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.toolbarStyle = .unified
            window.titleVisibility = .visible
        }
    }
}

// MARK: - Full screen

/// Enters or leaves full screen, and draws which: arrows pointing out to go
/// full screen, pointing in to come back.
struct MacFullScreenButton: View {
    @State private var isFullScreen = false

    var body: some View {
        Button(
            isFullScreen ? "Exit Full Screen" : "Enter Full Screen",
            systemImage: isFullScreen
                ? "arrow.down.right.and.arrow.up.left"
                : "arrow.up.left.and.arrow.down.right"
        ) {
            Self.playerWindow?.toggleFullScreen(nil)
        }
        .keyboardShortcut("f", modifiers: [.command, .control])
        .labelStyle(.iconOnly)
        .help(isFullScreen ? "Exit Full Screen" : "Enter Full Screen")
        .accessibilityLabel(isFullScreen ? "Exit Full Screen" : "Enter Full Screen")
        .onAppear {
            isFullScreen = Self.playerWindow?.styleMask.contains(.fullScreen) ?? false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isFullScreen = false
        }
    }
}

extension MacFullScreenButton {
    /// The window the player is in: the key one, or the main one when another
    /// app is in front.
    static var playerWindow: NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow
            ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
    }
}

// MARK: - Downloads

/// The titlebar's Downloads button. The list opens as a popover anchored to
/// the button, so a click anywhere else in the window puts it away, rather
/// than a sheet that holds the window until it is dismissed.
struct MacDownloadsButton: View {
    @Environment(AppModel.self) private var appModel

    var body: some View {
        @Bindable var appModel = appModel
        Button {
            appModel.downloadManagerPresented.toggle()
        } label: {
            Image(systemName: "arrow.down.circle")
        }
        .help("Downloads")
        .accessibilityLabel("Downloads")
        .popover(isPresented: $appModel.downloadManagerPresented, arrowEdge: .bottom) {
            DownloadManagerView()
        }
    }
}

// MARK: - Bare-key transport

/// Space plays and pauses, ← and → step the queue, and F, M and L are the full
/// player, mute and lyrics: for the whole window, from wherever the listener is.
///
/// Keep these out of menu key equivalents, which take precedence over text
/// editing. Also check the native field editor: toolbar text input can still
/// reach this handler while SwiftUI's content focus is catching up.
struct MacTransportKeys: ViewModifier {
    let controller: PlaybackController
    let appModel: AppModel

    func body(content: Content) -> some View {
        content
            .background { MacBareKeys(controller: controller, appModel: appModel) }
            .onKeyPress(.space, phases: .down) { press in
                guard press.modifiers.isEmpty, !MacKeyboardInput.isEditingText else { return .ignored }
                controller.togglePlayPause()
                return .handled
            }
            .onKeyPress(.leftArrow, phases: .down) { press in
                guard press.modifiers.isEmpty, !MacKeyboardInput.isEditingText else { return .ignored }
                controller.previous()
                return .handled
            }
            .onKeyPress(.rightArrow, phases: .down) { press in
                guard press.modifiers.isEmpty, !MacKeyboardInput.isEditingText else { return .ignored }
                controller.next()
                return .handled
            }
    }
}

/// SwiftUI hands a key press to what has the focus, and after a click on a
/// button or an empty part of the window nothing has. Then these keys come
/// from the window itself, as the letters always do.
private struct MacBareKeys: NSViewRepresentable {
    let controller: PlaybackController
    let appModel: AppModel

    func makeNSView(context: Context) -> Catcher { Catcher(controller: controller, appModel: appModel) }
    func updateNSView(_ view: Catcher, context: Context) {}
    static func dismantleNSView(_ view: Catcher, coordinator: ()) { view.stop() }

    final class Catcher: NSView {
        private let controller: PlaybackController
        private let appModel: AppModel
        private var monitor: Any?

        init(controller: PlaybackController, appModel: AppModel) {
            self.controller = controller
            self.appModel = appModel
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("not from a nib") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                MainActor.assumeIsolated { self?.take(event) == true ? nil : event }
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func take(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil,
                  event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
                  !MacKeyboardInput.isEditingText, !VideoTheaterHost.shared.presented else { return false }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f": if !event.isARepeat { PlayerKeys.fullPlayer(appModel, controller) }
            case "m": if !event.isARepeat { controller.toggleMute() }
            case "l": if !event.isARepeat { PlayerKeys.lyrics(appModel, controller) }
            default:
                guard window.firstResponder === window else { return false }
                switch event.keyCode {
                case 49: if !event.isARepeat { controller.togglePlayPause() }
                case 123: controller.previous()
                case 124: controller.next()
                default: return false
                }
            }
            return true
        }
    }
}

// MARK: - Inspector

/// GPU-composited trailing drawer for Queue and Lyrics on macOS.
///
/// Mounts off-screen on frame 0 so cold pane construction completes before the
/// spring slide begins, keeps the pane alive during dismissal so it glides out
/// cleanly, and releases its view tree once off-screen. Switching directly
/// between Queue and Lyrics swaps only the inner content while keeping the
/// backdrop and drawer frame stationary.
struct MacInspectorDrawer: View {
    static let width: CGFloat = 340

    static func slideAnimation(opening: Bool) -> Animation {
        opening
            ? .spring(response: 0.28, dampingFraction: 0.90)
            : .spring(response: 0.24, dampingFraction: 0.94)
    }

    let selection: MacInspectorKind?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var renderedKind: MacInspectorKind?
    @State private var shown = false
    @State private var transitionTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let kind = renderedKind {
                HStack(spacing: 0) {
                    Divider()
                    MacInspectorPane(kind: kind)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(width: Self.width)
                .frame(maxHeight: .infinity)
                .shadow(color: .black.opacity(shown ? 0.26 : 0), radius: 16, x: -4, y: 0)
                .offset(x: shown ? 0 : Self.width + 16)
                .allowsHitTesting(shown)
                .accessibilityHidden(!shown)
            }
        }
        .onAppear {
            if let selection {
                renderedKind = selection
                shown = true
            }
        }
        .onChange(of: selection) { _, next in
            transitionTask?.cancel()
            transitionTask = nil
            if let next {
                let wasMounted = renderedKind != nil
                renderedKind = next
                if shown {
                    // Already open: inner pane crossfades without moving the drawer.
                    return
                }
                if reduceMotion {
                    shown = true
                } else if wasMounted {
                    withAnimation(Self.slideAnimation(opening: true)) {
                        shown = true
                    }
                } else {
                    // Let the freshly mounted pane finish its initial layout
                    // off-screen before starting the spring so frame 1 never
                    // hitches mid-slide.
                    transitionTask = Task { @MainActor in
                        await Task.yield()
                        guard !Task.isCancelled, selection != nil else { return }
                        withAnimation(Self.slideAnimation(opening: true)) {
                            shown = true
                        }
                    }
                }
            } else {
                if reduceMotion {
                    shown = false
                    renderedKind = nil
                } else {
                    withAnimation(Self.slideAnimation(opening: false)) {
                        shown = false
                    }
                    transitionTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(320))
                        guard !Task.isCancelled, selection == nil else { return }
                        renderedKind = nil
                    }
                }
            }
        }
        .onDisappear {
            transitionTask?.cancel()
            transitionTask = nil
        }
    }
}

/// What the inspector shows: the same panes the player uses, so a permanent
/// queue panel and the player's queue column can never disagree.
struct MacInspectorPane: View {
    let kind: MacInspectorKind
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        ZStack {
            switch kind {
            case .lyrics:
                MacLyricsInspector()
                    .transition(.opacity)
            case .queue:
                UpNextPane()
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: kind)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // The panes are drawn for the player's dark backdrop and its white
            // text. Fill the whole inspector and keep an opaque underlay: the
            // mesh's transparent pixels must never reveal the library below it.
            ZStack {
                Color.black
                MeshBackdrop(
                    seed: controller.current?.id.hashValue ?? 0,
                    artwork: controller.current?.artworkData,
                    artworkURL: controller.current?.thumbnailUrl
                )
            }
            .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
    }
}

/// Lyrics in the inspector, on the same clock the player uses.
///
/// The pane is handed the controller's clock and never owns one of its own,
/// exactly as the player's lyrics are.
private struct MacLyricsInspector: View {
    @Environment(PlaybackController.self) private var controller
    @State private var offsetMs = LyricsOffsetBridge.offsetMs()
    @State private var showProviderPicker = false

    var body: some View {
        LyricsPane(
                lines: controller.lyrics,
                loading: controller.lyricsLoading,
                clock: LyricsClock(playing: controller.isPlaying, rate: controller.playbackRate) { [controller] in
                    controller.livePosition(at: $0)
                },
                fontSize: 24,
                hasTrack: controller.current != nil,
                sourceLabel: controller.lyricsSourceLabel,
                alignmentInProgress: controller.lyricsAligning,
                alignedLocally: controller.lyricsAlignedLocally,
                onChooseSource: { showProviderPicker = true },
                onSeek: { controller.seek(to: $0) },
                translator: controller.lyricsTranslator,
                trackId: controller.current?.id ?? "",
                offsetMs: offsetMs,
                onChangeSource: { showProviderPicker = true },
                trackTitle: controller.current?.title ?? "",
                trackArtist: controller.current?.artist ?? "",
                artworkData: controller.current?.artworkData,
                artworkUrl: controller.current?.thumbnailUrl
            )
        .onReceive(NotificationCenter.default.publisher(for: .lyricsOffsetChanged)) { _ in
            offsetMs = LyricsOffsetBridge.offsetMs()
        }
        .sheet(isPresented: $showProviderPicker) {
            LyricsProviderSheet()
        }
    }
}

#endif
