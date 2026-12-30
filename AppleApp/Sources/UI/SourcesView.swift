import SwiftUI
import BitChordShared

/// Where the app is allowed to get audio from.
///
/// The order is fixed rather than something to argue with: the addons a listener
/// added are tried first, because those are the sources chosen on purpose, and
/// YouTube Music last, since it needs no setup and has the whole catalogue
/// behind it. Nothing on this screen downloads code, and nothing on it can teach
/// the app a new way to behave after it has shipped — an addon answers questions
/// with JSON, and this app is the only thing here running anything.
///
/// This replaces a screen built on four loose settings keys (`module_index_url`,
/// `module_disabled`, `module_order`, `custom_source_url`). That could not show
/// an addon at all, could not rank anything, and had no notion of a source
/// being *reachable* — so the one piece of feedback that tells someone a URL
/// they just pasted in was any good simply did not exist. The registry holds all
/// of it now.
struct SourcesView: View {
    @Environment(ToastCenter.self) private var toast
    @Environment(PlaybackController.self) private var controller

    @State private var sourceState = SourceListState.shared
    private var configs: [ConfigDocument] { sourceState.configs }
    private var health: [String: Health] { sourceState.health }
    private var probing: Set<String> { sourceState.probing }
    @State private var editing: ConfigDocument?
    @State private var removingAddon: ConfigDocument?
    /// The confirm JioSaavn opens before it is opted into — see `onConfirmJioSaavn`.
    @State private var confirmingJioSaavn = false
    /// The WebDAV editor. A sheet on this screen rather than inside Settings, which is
    /// where upstream raises it: this is the screen that says where audio is allowed
    /// to come from, and a personal library is exactly that.
    @State private var editingWebDav = false
    @State private var editingGlobalProxy = false
    @State private var webDavStore = WebDavStore.shared
    @State private var upgradeLengthSlackSeconds = Int(
        PlatformSettings.shared.getInt(key: "upgrade_length_slack_seconds", default: 3)
    )
    /// iOS only: `EditMode` does not exist on macOS, where the list is reordered
    /// by click-to-move instead.
    #if os(iOS)
    @State private var editMode: EditMode = .inactive
    #endif

    typealias Health = SourceHealthSnapshot

    var body: some View {
        Form {
            if let error = sourceState.loadError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                    Button("Try Again") { Task { await reload() } }
                        .disabled(sourceState.loading)
                }
            } else if sourceState.loading && configs.isEmpty {
                Section {
                    ProgressView("Loading sources…")
                }
            }

            Section {
                rowsView
                Button("Add Source…") { editing = .newAddon() }
                    .disabled(sourceState.changing != nil)
            } footer: {
                Text("Tried from top to bottom.")
            }

            Section {
                SettingsSlider(
                    title: "Length Tolerance",
                    valueText: "\(upgradeLengthSlackSeconds) s",
                    value: Binding(
                        get: { Double(upgradeLengthSlackSeconds) },
                        set: { value in
                            upgradeLengthSlackSeconds = Int(value)
                            AppSettings.shared.setUpgradeLengthSlackSeconds(value: Int32(value))
                        }
                    ),
                    range: Double(AppSettings.shared.MIN_UPGRADE_LENGTH_SLACK_SECONDS)...Double(AppSettings.shared.MAX_UPGRADE_LENGTH_SLACK_SECONDS),
                    step: 1
                )
            } header: {
                Text("Matching")
            } footer: {
                Text("How far a source’s copy may differ in length and still count as the same song.")
            }

            Section {
                editorRow("WebDAV Library", value: webDavStore.isConfigured
                    ? webDavStore.subtitle : String(localized: "Not Set Up")) { editingWebDav = true }
                editorRow("Proxy", value: proxyStatus) { editingGlobalProxy = true }
            } header: {
                Text("Network")
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("Sources")
        #if os(iOS)
        // The addons' priority is drag-reorderable, so edit mode is needed — but
        // an explicit Reorder control rather than a mode the user cannot leave.
        .environment(\.editMode, $editMode)
        .toolbar {
            if addonCount > 1 {
                ToolbarItem(placement: .automatic) {
                    Button(editMode == .active ? "Done" : "Reorder") {
                        withAnimation { editMode = editMode == .inactive ? .active : .inactive }
                    }
                }
            }
        }
        #endif
        .task { await reload() }
        .refreshable { await reload() }
        .sheet(item: $editing) { config in
            SourceEditorSheet(config: config) { await reload() }.toastHost()
        }
        .sheet(isPresented: $editingWebDav) {
            // The sheet’s Cancel and Save live in a navigation bar.
            NavigationStack { WebDavSettingsSheet() }.toastHost()
        }
        .sheet(isPresented: $editingGlobalProxy) {
            GlobalProxySheet().toastHost()
        }
        .alert(
            "Remove Source?",
            isPresented: Binding(
                get: { removingAddon != nil },
                set: { if !$0 { removingAddon = nil } }
            ),
            presenting: removingAddon
        ) { config in
            Button("Remove", role: .destructive) { removeAddon(config.id) }
            Button("Cancel", role: .cancel) {}
        } message: { config in
            Text("BitChord will stop looking for music on \(config.displayName).")
        }
        .confirmationDialog(
            "Enable JioSaavn?",
            isPresented: $confirmingJioSaavn,
            titleVisibility: .visible
        ) {
            Button("Enable") { setEnabled(jioSaavnId, true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("JioSaavn sometimes plays a different version of a song, such as a remix or a live take.")
        }
    }

    /// The rows, one at a time, each carrying its own health and its own switch.
    ///
    /// Broken out of `body` because the row takes eight things and the type
    /// checker gives up on the whole `Form` when it is inlined with them.
    @ViewBuilder
    private var rowsView: some View {
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, config in
            SourceRow(
                position: index + 1,
                config: config,
                health: health[config.id],
                probing: probing.contains(config.id),
                // The ceiling outranks the health line: a source that is not going
                // to be asked at all is not usefully described by whether its
                // server answered a probe.
                skippedByQuality: config.enabled && !ceilingPermits(config.kind),
                onMetered: isMetered,
                ceiling: ceilingLabel,
                onClick: config.needsServer ? { editing = config } : nil,
                // YouTube gets no switch at all. It needs no configuration, so a
                // switch off it would be a switch hiding itself — and
                // `SourceRegistry.setEnabled` refuses it there for the same reason.
                onToggle: toggle(for: config),
                onShare: config.kind == "ADDON" ? { shareLink(config.id) } : nil,
                // The grip is last in the row and deliberately outside the
                // dimming: a source switched off still has a position worth
                // setting for when it is switched back on.
                changing: sourceState.changing != nil,
                onCheck: config.needsServer && config.isComplete && config.enabled ? {
                    _ = Task<Void, Never> { await check(config) }
                } : nil,
                handle: config.kind == "ADDON" ? { AnyView(dragHandle(config.id)) } : nil
            )
            .moveDisabled(config.kind != "ADDON" || sourceState.changing != nil)
            #if os(iOS)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if config.kind == "ADDON" {
                    Button("Remove", systemImage: "trash") {
                        removingAddon = config
                    }
                    .tint(.red)
                    .disabled(sourceState.changing != nil)
                }
            }
            #endif
        }
        .onMove(perform: moveAddons)
    }

    /// A row that opens an editor, saying what is set up now.
    private func editorRow(_ title: LocalizedStringKey, value: String, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack(spacing: 8) {
                LabeledContent(title) { Text(value).lineLimit(1) }
                Image(systemName: "chevron.forward")
                    .scaledFont(size: 13, weight: .semibold)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var proxyStatus: String {
        let config = AppSettings.shared.proxyConfig
        if !config.enabled { return String(localized: "Off") }
        return config.isUsable ? "\(config.host):\(config.port)" : String(localized: "Needs Attention")
    }

    /// Nil for a source that cannot be switched off, which the row renders as a
    /// label rather than a switch.
    private func toggle(for config: ConfigDocument) -> ((Bool) -> Void)? {
        if config.kind == "YOUTUBE" { return nil }
        return { on in
            // JioSaavn is opt-in because its catalogue matching can select a
            // different recording, so the switch asks first.
            if config.kind == "JIOSAAVN", on, !config.enabled {
                confirmingJioSaavn = true
            } else {
                setEnabled(config.id, on)
            }
        }
    }

    // MARK: - The list

    /// The addons first, in the order the listener dragged them, then everything
    /// else ranked by kind.
    ///
    /// Split out because only the addons' order is the listener's. Everything
    /// else ranks by kind, which is fixed in `SourceKind` and not something a
    /// drag should be able to argue with — a gesture that let JioSaavn be
    /// dragged above an addon would be offering a choice the resolver does not
    /// actually honour.
    ///
    /// Still one continuously numbered list. The numbers say what order the
    /// sources are tried in, and restarting the count under a second heading
    /// would break the one thing this screen is for.
    private var rows: [ConfigDocument] {
        let addons = configs.filter { $0.kind == "ADDON" }
        let fixed = configs.filter { $0.kind != "ADDON" }
            .sorted { lhs, rhs in
                SourceResolverBridge.shared.rankOf(kind: lhs.kind)
                    < SourceResolverBridge.shared.rankOf(kind: rhs.kind)
            }
        return addons + fixed
    }

    private var addonCount: Int { configs.filter { $0.kind == "ADDON" }.count }

    private var jioSaavnId: String? { configs.first { $0.kind == "JIOSAAVN" }?.id }

    // MARK: - The ceiling in force right now

    /// The only ceiling this screen can speak for. The rows below are switches the
    /// listener set once, and whether a source is *reached* also depends on which
    /// connection is up — so it is asked live rather than read from a switch.
    ///
    /// Both questions are asked of the shared module rather than assembled from
    /// the two per-network settings here, because that derivation is where a
    /// mobile-data choice ends up following someone onto Wi-Fi.
    private var ceilingName: String { SourceResolverBridge.shared.activeCeiling() }

    private var ceilingLabel: String { AudioQuality(name: ceilingName).label }

    private func ceilingPermits(_ kind: String) -> Bool {
        SourceResolverBridge.shared.activeCeilingPermits(kind: kind)
    }

    // MARK: - Loading and probing

    @MainActor private func reload() async {
        let revision = sourceState.beginLoad()
        let document = await withCheckedContinuation { continuation in
            SourceResolverBridge.shared.configs(callback: ListingReader { continuation.resume(returning: $0) })
        }
        guard !Task.isCancelled else { sourceState.cancelLoad(revision); return }
        guard sourceState.finishLoad(document, revision: revision) else { return }
        for config in configs {
            guard !Task.isCancelled else { return }
            await check(config)
        }
    }

    @MainActor private func check(_ config: ConfigDocument) async {
        guard let request = sourceState.beginProbe(config) else { return }
        let answer = await withCheckedContinuation { continuation in
            SourceResolverBridge.shared.health(configId: config.id, callback: HealthProbe { _, name, detail in
                continuation.resume(returning: Health(name: name, detail: detail))
            })
        }
        sourceState.finishProbe(request, result: Task.isCancelled ? nil : answer)
    }

    @MainActor private func change(_ id: String, operation: @escaping (SourceResolverBridgeActionCallback) -> Void,
                                    accepted: @escaping () -> Void = {}) {
        guard sourceState.beginChange(id) else { return }
        Task { @MainActor in
            let result = await withCheckedContinuation { continuation in
                operation(NoReply { ok, message in continuation.resume(returning: (ok, message)) })
            }
            sourceState.finishChange()
            guard result.0 else {
                toast.show(result.1 ?? String(localized: "Could not save this source change. Try again."), kind: .failure)
                return
            }
            accepted()
            // A per-source route change invalidates every cached proxied
            // session: a keep-alive socket opened through the old route must
            // not carry the next request around the new one. The native
            // decoder's ureq agent is re-pushed as well, since a source that
            // now routes differently may also resolve stream hosts differently.
            ProxyTransport.shared.invalidateProxiedSessions()
            setHttpProxy(proxyUrl: SourceResolverBridge.shared.globalProxyUrl())
            await reload()
        }
    }

    private func setEnabled(_ id: String?, _ enabled: Bool) {
        guard let id else { return }
        change(id, operation: { callback in
            SourceResolverBridge.shared.setEnabled(configId: id, enabled: enabled, callback: callback)
        }, accepted: { sourceState.acceptEnabled(id, enabled) })
    }

    private func removeAddon(_ id: String) {
        guard configs.contains(where: { $0.id == id && $0.kind == "ADDON" }) else { return }
        change(id, operation: { callback in
            SourceResolverBridge.shared.remove(configId: id, callback: callback)
        }, accepted: { sourceState.acceptRemoved(id) })
    }

    /// The addon's address as a share blob, on the pasteboard.
    ///
    /// The blob hides the host from a casual glance while it travels — chat,
    /// screenshot, QR — and decodes back to the same address anywhere the app
    /// accepts an addon URL. It is obfuscation, not encryption.
    private func shareLink(_ id: String) {
        SourceResolverBridge.shared.shareBlob(configId: id, callback: ShareBlobReader { blob in
            Task { @MainActor in
                guard let blob, !blob.isEmpty else {
                    toast.show(String(localized: "Could not create a share link for this source"), kind: .failure)
                    return
                }
                PlayerParity.copyToPasteboard(blob)
                toast.show(String(localized: "Share link copied"), kind: .success)
            }
        })
    }

    // MARK: - Reordering

    private func moveAddons(from source: IndexSet, to dest: Int) {
        // Only the addons' relative order is the listener's to set, and the
        // registry stores exactly that — so the gesture is applied to the addon
        // subsequence and the fixed ranks behind it are left alone.
        var ordered = rows
        ordered.move(fromOffsets: source, toOffset: dest)
        let ids = ordered.filter { $0.kind == "ADDON" }.map(\.id)
        change("reorder", operation: { callback in
            SourceResolverBridge.shared.reorderAddons(orderedIds: ids, callback: callback)
        }, accepted: { sourceState.acceptOrder(ids) })
    }

    /// macOS has no `EditMode` and no drag-to-reorder in a `List`, so the handle
    /// moves the row up or down instead. The same outcome, reached the way the
    /// platform allows.
    private func dragHandle(_ id: String) -> some View {
        #if os(macOS)
        return AnyView(
            Menu {
                Button("Move Up") { nudge(id, by: -1) }
                    .disabled(rows.first?.id == id)
                Button("Move Down") { nudge(id, by: 1) }
                    .disabled(rows.filter { $0.kind == "ADDON" }.last?.id == id)
            } label: {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.secondary)
                    .help("Change this addon's position")
                    .accessibilityLabel("Reorder")
            }
        )
        #else
        return AnyView(EmptyView())
        #endif
    }

    private func nudge(_ id: String, by offset: Int) {
        var ordered = rows.filter { $0.kind == "ADDON" }
        guard let from = ordered.firstIndex(where: { $0.id == id }) else { return }
        let to = from + offset
        guard to >= 0, to < ordered.count else { return }
        ordered.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        let ids = ordered.filter { $0.kind == "ADDON" }.map(\.id)
        change("reorder", operation: { callback in
            SourceResolverBridge.shared.reorderAddons(orderedIds: ids, callback: callback)
        }, accepted: { sourceState.acceptOrder(ids) })
    }

}

// MARK: - The row

/// One source: where it sits, what it is, whether it answers, and whether it is
/// wanted.
private struct SourceRow: View {
    let position: Int
    let config: ConfigDocument
    let health: SourcesView.Health?
    let probing: Bool
    let skippedByQuality: Bool
    let onMetered: Bool
    let ceiling: String
    let onClick: (() -> Void)?
    /// Nil for a source that cannot be switched off, which gets a label instead.
    let onToggle: ((Bool) -> Void)?
    /// Nil for a kind that has no shareable address.
    let onShare: (() -> Void)?
    let changing: Bool
    let onCheck: (() -> Void)?
    let handle: (() -> AnyView)?

    var body: some View {
        // Dimmed for the same reason an off source is: it is not in the walk. The
        // switch stays where the listener left it, so the row reads "on, but not
        // today" rather than "off".
        let dimmed = !config.enabled || skippedByQuality

        HStack(spacing: 12) {
            Text("\(position)")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 16, alignment: .leading)
                .opacity(dimmed ? 0.4 : 1)

            VStack(alignment: .leading, spacing: 2) {
                if let onClick {
                    Button(action: onClick) { description }
                        .buttonStyle(.plain)
                        .disabled(changing)
                        .accessibilityHint("Edit this source")
                } else {
                    description
                }
                if let onCheck, config.enabled, health?.name == "unreachable" || health?.name == "rejected" {
                    Button("Try Again", action: onCheck)
                        .font(.caption).disabled(probing || changing)
                }
            }

            Spacer(minLength: 8)

            if let onToggle {
                Toggle("", isOn: Binding(get: { config.enabled }, set: onToggle))
                    .labelsHidden()
                    .disabled(changing)
                    .accessibilityLabel("Enable \(config.displayName)")
            } else {
                Text("Always On")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            if onClick != nil || onCheck != nil || onShare != nil {
                Menu {
                    if let onClick { Button("Edit…", action: onClick) }
                    if let onShare { Button("Copy Share Link", action: onShare) }
                    if let onCheck { Button("Check Again", action: onCheck).disabled(probing) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(changing)
                .accessibilityLabel("Actions for \(config.displayName)")
            }
            if let handle { handle().disabled(changing) }
        }
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
    }

    private var description: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(config.displayName).font(.body).lineLimit(1)
            Text(statusText)
                .font(.footnote)
                .foregroundStyle(lineColour)
                .lineLimit(1)
        }
        .opacity(!config.enabled || skippedByQuality ? 0.4 : 1)
    }

    /// A concise one-line status: capability plus readiness, never a sentence.
    private var statusText: String {
        if !config.enabled { return String(localized: "Off") }
        if !config.isComplete { return String(localized: "Needs setup") }
        if config.kind == "JIOSAAVN" { return String(localized: "May play other versions") }
        if skippedByQuality { return String(localized: "Off at this streaming quality") }
        if probing { return String(localized: "Checking…") }

        let capability = config.canServeLossless ? String(localized: "Lossless") : String(localized: "Lossy")
        if let health {
            switch health.name {
            case "ok": return String(localized: "\(capability) · Ready")
            case "rejected": return String(localized: "Needs attention")
            default: return String(localized: "Unreachable")
            }
        }
        if config.needsServer { return capability }
        return config.labels.prefix(2).joined(separator: " · ")
    }

    /// Only a rejection is coloured, and only when it is what the line actually
    /// says. A server that is merely down will be up again without anyone doing
    /// anything, and painting that red trains people to ignore the colour by the
    /// time it means something.
    private var lineColour: Color {
        guard !skippedByQuality, !probing, config.isComplete,
              config.kind != "JIOSAAVN", health?.name == "rejected"
        else { return .secondary }
        return .red
    }

}

// MARK: - Helpers

/// The shared `AudioQuality`, wrapped so the screen can read the ceiling without
/// hard-coding its cases.
struct AudioQuality {
    var name: String

    var label: String {
        AudioQualityOption.label(name, in: AudioQualityOption.stream)
    }
}


// MARK: - Bridge callbacks

private final class ListingReader: SourceResolverBridgeConfigsCallback {
    private let handler: (String?) -> Void
    init(_ handler: @escaping (String?) -> Void) { self.handler = handler }
    func onResult(json: String?) { handler(json) }
}

private final class HealthProbe: SourceResolverBridgeHealthCallback {
    private let handler: (String, String, String) -> Void
    init(_ handler: @escaping (String, String, String) -> Void) { self.handler = handler }
    func onResult(configId: String, health: String, detail: String) {
        handler(configId, health, detail)
    }
}

private final class NoReply: SourceResolverBridgeActionCallback {
    private let handler: (Bool, String?) -> Void
    init(_ handler: @escaping (Bool, String?) -> Void) { self.handler = handler }
    func onResult(ok: Bool, message: String?) { handler(ok, message) }
}

private final class ShareBlobReader: SourceResolverBridgeTextCallback {
    private let handler: (String?) -> Void
    init(_ handler: @escaping (String?) -> Void) { self.handler = handler }
    func onResult(text: String?) { handler(text) }
}

/// The shared kind's place in the walk, by name.
///
/// Asked of the enum rather than mirrored in a host-side table, so a kind added
/// to the registry sorts correctly here without a second list to keep in step.
/// Whether the connection up right now is the metered one.
///
/// Read alongside the ceiling because the row's "not used on …" line has to name
/// *which* connection, and a ceiling on its own cannot say that.
private var isMetered: Bool {
    SourceResolverBridge.shared.activeConnectionIsMetered()
}
