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
        guard proxyProtocol == .http else { return false }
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
                    Toggle("Enable global proxy", isOn: $enabled)
                } footer: {
                    Text("When off, all sources that inherit the app proxy connect directly. Per-source overrides are not affected.")
                }

                if enabled {
                    Section {
                        Picker("Protocol", selection: $protocolSelection) {
                            Text("HTTP").tag("HTTP")
                            if protocolSelection != "HTTP" {
                                Text("Unsupported (select HTTP)").tag(protocolSelection)
                            }
                        }
                        TextField("Proxy host", text: $host)
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                        TextField("Port", text: $port)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                        TextField("Username (optional)", text: $username)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                        SecureField(
                            passwordSet ? "Password (saved — leave blank to keep)" : "Password (optional)",
                            text: $password
                        )
                    } header: {
                        Text("Endpoint")
                    }
                }

                Section {
                    Button("Save") { save() }
                        .disabled(!validConfiguration || saving)
                }

                Section {
                    DisclosureGroup("What this proxy covers") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Enforced")
                                .font(.subheadline.bold())
                            Text("Module requests, addon lookups, artwork, lyrics, WebDAV and party requests use the configured routes. The native audio decoder uses the global proxy for new streams, regardless of per-source overrides.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("Not enforced")
                                .font(.subheadline.bold())
                                .padding(.top, 4)
                            Text("Party and Discord sockets, background transfers and Automix model downloads use separate connections.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("SOCKS5 unavailable")
                                .font(.subheadline.bold())
                                .padding(.top, 4)
                            Text("This version supports HTTP proxies only.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 4)
                    }
                } header: {
                    Text("Scope")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Global Proxy")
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
        // every cached proxied URLSession, so a keep-alive socket opened
        // through the old route cannot carry the next request around the new
        // one.
        setHttpProxy(proxyUrl: SourceResolverBridge.shared.globalProxyUrl())
        ProxyTransport.shared.invalidateProxiedSessions()

        saving = false
        toast.show("Global proxy saved", kind: .success)
        dismiss()
    }
}
