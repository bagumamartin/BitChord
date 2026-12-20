import SwiftUI
import BitChordShared

/// Add or edit a source that has an address.
///
/// Test is offered rather than required: a server that happens to be asleep is
/// still worth saving, and refusing to store it until it answers would make
/// setting one up from a coffee shop impossible. What Test does buy is the
/// difference between "not answering" and "answering, but not with something
/// this app can use" — a manifest missing its `stream` resource is a mistake
/// worth hearing about before the first track rather than after it.
struct SourceEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast

    /// The config being edited, or a blank one for a new source.
    let config: ConfigDocument

    var onSaved: () async -> Void

    @State private var url = ""
    @State private var name = ""
    @State private var testing = false
    @State private var result: TestOutcome?
    @State private var saving = false
    @State private var autoRefresh = false
    @State private var refreshUrl = ""
    @State private var proxyMode = "INHERIT"
    @State private var proxyProtocol = "HTTP"
    @State private var proxyHost = ""
    @State private var proxyPort = ""
    @State private var proxyUsername = ""
    @State private var proxyPassword = ""
    @State private var localNetworkOptIn = false

    struct TestOutcome {
        var name: String
        var detail: String
    }

    private var isNew: Bool { config.id.isEmpty }

    /// The kinds a person configured themselves — the only ones with a proxy
    /// route of their own. Built-in sources follow the app-wide setting.
    private var isUserAdded: Bool {
        config.kind == "ADDON" || config.kind == "MODULE" || config.kind == "CUSTOM_MODULE"
    }

    /// Whether the address as typed is plain HTTP, where the local-network
    /// rules apply.
    private var isCleartext: Bool {
        normalised.lowercased().hasPrefix("http://")
    }

    /// The kind's name, passed to the registry as a string.
    ///
    /// Deliberately not the shared enum: a name crosses the bridge without the
    /// host needing a case for it, so a kind added to the registry becomes
    /// editable here without a second list kept in step on this side.
    private var kindName: String { config.kind }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…", text: $url)
                        .textContentType(.URL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    TextField("Name (optional)", text: $name)
                } header: {
                    Text("Address")
                } footer: {
                    Text(urlHelp)
                }

                if config.kind == "ADDON" {
                    Section {
                        Toggle("Automatically renew temporary URLs", isOn: $autoRefresh)
                        if autoRefresh {
                            TextField("Renewal link from the addon provider", text: $refreshUrl)
                                .textContentType(.URL)
                                #if os(iOS)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                #endif
                        }
                    } header: {
                        Text("Automatic renewal")
                    } footer: {
                        if config.refreshUrlUnavailable == true {
                            Text("The renewal link is temporarily unavailable. Unlock your device or Keychain, then reopen this editor to edit it.")
                        }
                        Text("Use a renewal link supplied by the addon provider. Supported services can return a fresh addon URL automatically. Pages requiring sign-in or a CAPTCHA need manual renewal.")
                    }
                }

                if isCleartext {
                    Section {
                        Toggle("Allow local network sources", isOn: $localNetworkOptIn)
                            .onChange(of: localNetworkOptIn) { _, value in
                                SourceResolverBridge.shared.setLocalNetworkOptIn(
                                    enabled: value,
                                    callback: NoReply { _, _ in }
                                )
                            }
                    } header: {
                        Text("Local network")
                    } footer: {
                        Text("Plain http is only used for addresses on this device or the local network — never a public host, where the token in an addon's URL path would travel in the clear. Link-local addresses (169.254.x.x, fe80::) are never contacted.")
                    }
                }

                if isUserAdded {
                    Section {
                        Picker("Route", selection: $proxyMode) {
                            Text("Use app proxy").tag("INHERIT")
                            Text("Direct connection").tag("DIRECT")
                            Text("Custom proxy").tag("CUSTOM")
                        }
                        if proxyMode == "CUSTOM" {
                            Picker("Protocol", selection: $proxyProtocol) {
                                Text("HTTP").tag("HTTP")
                                Text("SOCKS5 (not supported on Apple)").tag("SOCKS5")
                            }
                            TextField("Proxy host", text: $proxyHost)
                                #if os(iOS)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                #endif
                            TextField("Port", text: $proxyPort)
                                #if os(iOS)
                                .keyboardType(.numberPad)
                                #endif
                            TextField("Username (optional)", text: $proxyUsername)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                #endif
                            SecureField(
                                config.proxyPasswordSet == true ? "Password (saved — leave blank to keep)" : "Password (optional)",
                                text: $proxyPassword
                            )
                            if config.proxyPasswordUnavailable == true {
                                Text("The saved password is temporarily unavailable. Unlock your device or Keychain, then reopen this editor to change it.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("Proxy")
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Direct connection bypasses any app-wide proxy for this source. A custom route that is enabled but unusable fails the request rather than silently connecting direct.")
                            Text("HTTP proxies are routed for module script fetches, addon calls, stream downloads, artwork, lyrics, WebDAV, party sync, and the native decoder. SOCKS5 is not supported by URLSession on Apple platforms — a SOCKS5 route fails closed rather than connecting direct. WebSocket connections (party socket, Discord gateway) and background file downloads use the platform's own networking and cannot honor per-request proxy routes.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Button {
                        test()
                    } label: {
                        HStack {
                            Text("Test")
                            Spacer()
                            if testing { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(testing || !validConfiguration)

                    if let result, !testing {
                        Label {
                            Text(result.detail)
                        } icon: {
                            Image(systemName: icon(for: result.name))
                                .foregroundStyle(colour(for: result.name))
                        }
                        .font(.subheadline)
                    }

                    Button(isNew ? "Add" : "Save") { save() }
                        .disabled(!validConfiguration || saving)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? "Add an addon" : "Edit source")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 380)
        #endif
        .onAppear {
            url = config.baseUrl
            name = config.label
            autoRefresh = config.refreshEnabled ?? false
            refreshUrl = config.refreshUrl ?? ""
            proxyMode = config.proxyMode ?? "INHERIT"
            proxyProtocol = config.proxyProtocol ?? "HTTP"
            proxyHost = config.proxyHost ?? ""
            proxyPort = config.proxyPort.map(String.init) ?? ""
            proxyUsername = config.proxyUsername ?? ""
            localNetworkOptIn = SourceResolverBridge.shared.localNetworkOptIn()
        }
    }

    /// The URL as it will be stored.
    ///
    /// Trailing slashes go: two sources that differ only by one are two rows that
    /// look like one, and the duplicate check that stops a source being added
    /// twice would not see them as the same.
    private var normalised: String {
        url.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private var validConfiguration: Bool {
        guard !normalised.isEmpty else { return false }
        if autoRefresh && refreshUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && config.refreshUrlUnavailable != true {
            return false
        }
        // A cleartext address on the local network needs the opt-in first; the
        // shared policy refuses the save either way, and the toggle says why.
        if isCleartext && !localNetworkOptIn,
           let verdict = SourceResolverBridge.shared.sourceUrlVerdict(url: normalised),
           !verdict.isEmpty {
            return false
        }
        if proxyMode == "CUSTOM" {
            let host = proxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let port = Int(proxyPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            if host.isEmpty || port <= 0 || port > 65535 { return false }
        }
        return true
    }

    /// What the kind actually needs, said before the field rather than after a
    /// failure.
    private var urlHelp: String {
        switch config.kind {
        case "MODULE":
            return "The module index — the JSON document listing plugins. Each plugin ships a JavaScript file that BitChord runs to search and stream."
        case "CUSTOM_MODULE":
            return "A module index configured by an earlier build. Still works, but new sources should be addons."
        default:
            return "Paste the addon's URL — its root, its manifest.json, or a share blob. BitChord reads what it can search and stream, then asks it for tracks."
        }
    }

    private func icon(for name: String) -> String {
        switch name {
        case "ok": return "checkmark.circle.fill"
        case "rejected": return "exclamationmark.triangle.fill"
        default: return "wifi.slash"
        }
    }

    private func colour(for name: String) -> Color {
        // Only a rejection is coloured. A server that is merely down will be up
        // again without anyone doing anything, and painting that red trains
        // people to ignore the colour by the time it means something.
        name == "rejected" ? .red : .secondary
    }

    // MARK: - Actions

    /// Test the address *as typed*, without saving it.
    ///
    /// A source that has never been stored has no id, and the probe takes a
    /// config rather than an id precisely so this is possible — otherwise the
    /// only way to find out whether a pasted URL is any good would be to save it
    /// and then remove it again.
    private func test() {
        guard validConfiguration else { return }
        testing = true
        result = nil
        SourceResolverBridge.shared.probeCandidateWithRefresh(
            kind: kindName, baseUrl: normalised, label: name,
            refreshEnabled: autoRefresh, refreshUrl: refreshUrl,
            proxyMode: proxyMode, proxyProtocol: proxyProtocol,
            proxyHost: proxyHost,
            proxyPort: Int32(proxyPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0,
            proxyUsername: proxyUsername, proxyPassword: proxyPassword,
            callback: Verdict { ok, message in
                Task { @MainActor in
                    testing = false
                    let detail = message ?? ""
                    result = TestOutcome(
                        name: ok ? "ok" : "rejected",
                        // An empty detail is not a pass: the sheet has to say
                        // something when the server answered with nothing usable,
                        // or a blank line reads as a result.
                        detail: detail.isEmpty
                            ? (ok
                                ? "Reachable"
                                : "The server answered, but not with something BitChord can use")
                            : detail,
                    )
                }
            }
        )
    }

    private func save() {
        guard validConfiguration else { return }
        // Refuse a second copy of a source already configured. Same address,
        // different trailing slash, or written as its manifest rather than its
        // root — all the same source, and all of them would otherwise end up as
        // two rows in a list where the order is the whole point.
        if SourceResolverBridge.shared.isDuplicate(
            url: normalised, exceptId: config.id.nilIfEmpty
        ) {
            toast.show("That address is already configured", kind: .failure)
            return
        }
        saving = true
        SourceResolverBridge.shared.saveWithRefresh(
            id: config.id.nilIfEmpty ?? UUID().uuidString,
            kind: kindName,
            label: name,
            baseUrl: normalised,
            enabled: config.enabled,
            refreshEnabled: autoRefresh,
            refreshUrl: refreshUrl,
            preserveUnavailableRefreshUrl: config.refreshUrlUnavailable == true && refreshUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            proxyMode: proxyMode,
            proxyProtocol: proxyProtocol,
            proxyHost: proxyHost,
            proxyPort: Int32(proxyPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0,
            proxyUsername: proxyUsername,
            proxyPassword: proxyPassword,
            callback: Saved { ok, message in
                Task { @MainActor in
                    saving = false
                    guard ok else {
                        toast.show(message ?? "Could not save this source", kind: .failure)
                        return
                    }
                    // The source's proxy route may have changed. Drop every
                    // cached proxied session so a keep-alive socket opened
                    // through the old route cannot carry the next request
                    // around the new one, and re-push the global endpoint to
                    // the native decoder's ureq agent.
                    ProxyTransport.shared.invalidateProxiedSessions()
                    setHttpProxy(proxyUrl: SourceResolverBridge.shared.globalProxyUrl())
                    await onSaved()
                    dismiss()
                }
            }
        )
    }
}

extension String {
    /// Nil rather than an empty string, for a bridge parameter that means
    /// "except nothing".
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Bridge callbacks

/// The shared bridges take protocols rather than closures, so each gets a small
/// adapter. Named for what it carries rather than for the bridge it serves, so
/// the file reads as one per question.
private final class Verdict: SourceResolverBridgeActionCallback {
    private let handler: (Bool, String?) -> Void
    init(_ handler: @escaping (Bool, String?) -> Void) { self.handler = handler }
    func onResult(ok: Bool, message: String?) { handler(ok, message) }
}

private final class Saved: SourceResolverBridgeActionCallback {
    private let handler: (Bool, String?) -> Void
    init(_ handler: @escaping (Bool, String?) -> Void) { self.handler = handler }
    func onResult(ok: Bool, message: String?) { handler(ok, message) }
}

private final class NoReply: SourceResolverBridgeActionCallback {
    private let handler: (Bool, String?) -> Void
    init(_ handler: @escaping (Bool, String?) -> Void) { self.handler = handler }
    func onResult(ok: Bool, message: String?) { handler(ok, message) }
}
