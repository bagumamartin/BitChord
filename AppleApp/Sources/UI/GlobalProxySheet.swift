import SwiftUI
import BitChordShared

/// App-wide HTTP proxy configuration.
///
/// One endpoint that every built-in source and every source set to "Use app
/// proxy" routes through. The per-source override in `SourceEditorSheet` can
/// still bypass this for a single addon; this sheet is the default they all
/// inherit.
///
/// ## Scope — what this proxy actually covers
///
/// **Enforced:**
/// - Module script fetches and downloads (Swift `ModuleJsEngine` via `ProxyTransport`)
/// - Addon search/stream/manifest calls (Kotlin `AddonClient` over Ktor Darwin)
/// - The shared `Http` seam — lyrics, WebDAV, InnerTube metadata, stream probes
/// - InnerTubeX extraction stack (session-granularity)
/// - Party sync REST calls
/// - Swift `URLSession` users — artwork, video chunks, updates, WebDAV uploads,
///   canvas media, JioSaavn, SponsorBlock (via `ProxyTransport`)
/// - The native decoder's ureq agent (via `setHttpProxy`, pushed on save)
///
/// **Not enforced:**
/// - WebSocket connections (party socket, Discord gateway) — URLSession
///   WebSocket tasks cannot take a `connectionProxyDictionary` for the handshake
/// - Background file downloads — a background `URLSession` takes its proxy as a
///   whole-session configuration fixed at creation time
///
/// **Unavailable:**
/// - SOCKS5 — URLSession on Apple platforms cannot speak SOCKS5. A SOCKS5 route
///   fails closed rather than silently connecting direct.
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
                    if !enabled { Text("Sends BitChord’s traffic through an HTTP proxy.") }
                }

                if enabled {
                    Section {
                        SettingsField("Server", text: $host, prompt: "proxy.example.com", kind: .url)
                        SettingsField("Port", text: $port, prompt: "8080")
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    } footer: {
                        if protocolSelection != "HTTP" { Text("The saved proxy type isn’t supported here. Saving switches it to HTTP.") }
                    }
                    Section {
                        SettingsField("Username", text: $username, prompt: String(localized: "Optional"))
                        SettingsField("Password", text: $password,
                                      prompt: passwordSet ? String(localized: "Saved") : String(localized: "Optional"), kind: .secret)
                    } footer: {
                        Text("Party connections, Discord and downloads in the background don’t use the proxy.")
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
        protocolSelection = "HTTP"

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
        // every cached proxied URLSession, so a keep-alive socket opened
        // through the old route cannot carry the next request around the new
        // one.
        setHttpProxy(proxyUrl: SourceResolverBridge.shared.globalProxyUrl())
        ProxyTransport.shared.invalidateProxiedSessions()

        saving = false
        toast.show(String(localized: "Proxy saved"), kind: .success)
        dismiss()
    }
}
