import SwiftUI
import BitChordShared

/// App-wide HTTP or SOCKS5 proxy configuration.
///
/// One endpoint that every built-in source and every source set to "Use app
/// proxy" routes through. The per-source override in `SourceEditorSheet` can
/// still bypass this for a single addon; this sheet is the default they all
/// inherit.
///
/// HTTP and SOCKS5 proxies both cover every path: pages, search, lyrics,
/// addons, artwork, downloads, party and Discord connections, and the stream
/// the native decoder reads. A proxy that is down fails the request; nothing
/// connects around it.
///
/// **Never proxied:** `ConnectSession` — LAN-only by design, stays direct.
///
/// The password is stored in the Keychain secret tier by `AppSettings` and is
/// never logged. The field below reads "saved — leave blank to keep" when one
/// is already stored, because the password never crosses the bridge back to
/// the editor.
struct GlobalProxySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ToastCenter.self) private var toast

    @State private var enabled = false
    @State private var protocolSelection = "HTTP"
    @State private var host = ""
    @State private var port = ""
    @State private var username = ""
    @State private var password = ""
    @State private var saving = false

    // Never carry credentials to a different proxy or login.
    private var passwordSet: Bool {
        let saved = AppSettings.shared.proxyConfig
        return !saved.password.isEmpty && saved.protocol == proxyProtocol
            && saved.host.lowercased() == host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            && saved.port == portInt
            && saved.username == username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var portInt: Int32 {
        Int32(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private var validConfiguration: Bool {
        if !enabled { return true }
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = portInt
        return ProxyConfig(enabled: true, protocol: .http, host: h, port: p,
                           username: "", password: "").isConfigured
    }

    private var proxyProtocol: ProxyProtocol {
        switch protocolSelection {
        case "HTTPS": return .https
        case "SOCKS5": return .socks5
        default: return .http
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Use a Proxy", isOn: $enabled.animation())
                } footer: {
                    if !enabled { Text("Sends BitChord’s traffic through an HTTP or SOCKS5 proxy.") }
                }

                if enabled {
                    Section {
                        SettingsPicker("Proxy Type", selection: $protocolSelection.animation()) {
                            Text("HTTP").tag("HTTP")
                            Text("HTTPS").tag("HTTPS")
                            Text("SOCKS5").tag("SOCKS5")
                        }
                        SettingsField("Server", text: $host, prompt: "proxy.example.com", kind: .url)
                        SettingsField("Port", text: $port, prompt: "8080")
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    } footer: {
                        if proxyProtocol == .https {
                            Text("BitChord connects to an HTTPS proxy without encryption.")
                        }
                    }
                    Section {
                        SettingsField("Username", text: $username, prompt: String(localized: "Optional"))
                        SettingsField("Password", text: $password,
                                      prompt: passwordSet ? String(localized: "Saved") : String(localized: "Optional"), kind: .secret)
                    } footer: {
                        Text("Party connections, Discord and downloads use the proxy too; LAN-only Connect sessions stay direct.")
                    }
                }
            }
            .formStyle(.grouped)
            .tint(Color.accentColor)
            .navigationTitle("Proxy")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!validConfiguration || saving)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 380)
        #endif
        .onAppear {
            let config = AppSettings.shared.proxyConfig
            enabled = config.enabled
            protocolSelection = config.protocol.name
            host = config.host
            port = config.port > 0 ? String(config.port) : ""
            username = config.username
        }
    }

    private func save() {
        guard validConfiguration else { return }
        saving = true

        let config = ProxyConfig(
            enabled: enabled,
            protocol: proxyProtocol,
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: portInt,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password.isEmpty && passwordSet
                ? AppSettings.shared.proxyConfig.password
                : password
        )

        AppSettings.shared.setProxyConfig(config: config)

        // Push the new endpoint to the native decoder's ureq agent and drop
        // every cached proxied session, so a keep-alive socket opened through
        // the old route cannot carry the next request around the new one. The
        // download transport drops its foreground proxied sessions too.
        setHttpProxy(proxyUrl: SourceResolverBridge.shared.globalProxyUrl())
        ProxyTransport.shared.invalidateProxiedSessions()

        saving = false
        toast.show(String(localized: "Proxy saved"), kind: .success)
        dismiss()
    }
}
