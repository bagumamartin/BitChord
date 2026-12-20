import SwiftUI
import BitChordShared

/// Resonance (self-hosted scrobbling) settings.
///
/// New file, owned by the scrobbling port. Wire it into
/// `AccountIntegrationsView`'s Scrobbling section (or push it from a row)
/// — see the wiring notes in the port report. Nothing here is filled in by
/// default: a scrobble is the listener's history leaving the device, so the
/// destination is theirs to type, and the API key is created on their server
/// first.
struct ResonanceSettingsView: View {
    @State private var enabled = PlatformSettings.shared.getBoolean(key: "resonance_enabled", default: false)
    @State private var server = PlatformSettings.shared.getString(key: "resonance_server", default: "")
    @State private var username = PlatformSettings.shared.getString(key: "resonance_username", default: "")
    @State private var apiKey = PlatformSettings.shared.getSecret(key: "resonance_api_key") ?? ""
    @State private var threshold = Double(PlatformSettings.shared.getInt(key: "resonance_threshold_percent", default: 45))
    @State private var verifyState: VerifyState = .idle

    private enum VerifyState {
        case idle, checking, connected, rejected
    }

    private var trimmedServer: String {
        server.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedUsername: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var configured: Bool {
        !trimmedServer.isEmpty && !trimmedUsername.isEmpty && !apiKey.isEmpty
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $enabled) {
                    SettingsLine(
                        glyph: .listenBrainz,
                        title: "Resonance",
                        subtitle: configured
                            ? "Signed in as \(trimmedUsername)"
                            : "Enter your server and API key"
                    ) {
                        EmptyView()
                    }
                }
                .disabled(!configured)
                .accessibilityLabel("Resonance scrobbling")
                .accessibilityValue(enabled ? "On" : "Off")

                TextField("Server", text: $server)
                    .accessibilityLabel("Resonance server URL")
                TextField("Username", text: $username)
                    .accessibilityLabel("Resonance username")
                SecureField("API key", text: $apiKey)
                    .textContentType(.password)
                    .accessibilityLabel("Resonance API key")

                HStack(spacing: 12) {
                    Button("Verify") { verify() }
                        .disabled(!configured || verifyState == .checking)
                        .accessibilityLabel("Verify Resonance connection")
                        .accessibilityHint(configured ? "Checks the server, username and API key." : "Enter server, username and API key first.")
                    if verifyState == .checking {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Verifying")
                    }
                }

                switch verifyState {
                case .connected:
                    Text("Connected. Listens will scrobble to this server.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                case .rejected:
                    Text("That server, username or API key was rejected. Check each one and try again.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                case .idle, .checking:
                    EmptyView()
                }

                if enabled && configured {
                    SettingsSliderRow(
                        glyph: .listenBrainz,
                        title: "Scrobble threshold",
                        subtitle: "Scrobble once this much of the track has played",
                        valueText: "\(Int(threshold))%",
                        value: $threshold,
                        range: 10...100,
                        step: 5
                    )
                    Button("Disconnect Resonance", role: .destructive) {
                        disconnect()
                    }
                    .accessibilityLabel("Disconnect Resonance")
                    .accessibilityHint("Clears the saved server, username and API key.")
                }
            } header: {
                Text("Resonance")
            } footer: {
                Text("Scrobble to your own Resonance server. Create the API key on your server first, then type the server, username and key in — nothing is filled in for you.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Resonance")
        .onChange(of: enabled) { _, value in
            AppSettings.shared.setResonanceEnabled(value: value)
        }
        .onChange(of: server) { _, value in
            AppSettings.shared.setResonanceServer(value: value)
            verifyState = .idle
        }
        .onChange(of: username) { _, value in
            AppSettings.shared.setResonanceUsername(value: value)
            verifyState = .idle
        }
        .onChange(of: apiKey) { _, value in
            AppSettings.shared.setResonanceApiKey(value: value)
            verifyState = .idle
        }
        .onChange(of: threshold) { _, value in
            AppSettings.shared.setResonanceThresholdPercent(value: Swift.Int32(value))
        }
    }

    /// Checks the triple against the server's profile endpoint so a typo
    /// surfaces here rather than as silently absent scrobbles.
    private func verify() {
        verifyState = .checking
        let checkedServer = trimmedServer
        let checkedUsername = trimmedUsername
        let checkedKey = apiKey
        Task {
            let ok = try? await ResonanceManager.shared.checkCredentials(
                server: checkedServer,
                username: checkedUsername,
                apiKey: checkedKey
            )
            await MainActor.run {
                verifyState = (ok == true) ? .connected : .rejected
            }
        }
    }

    private func disconnect() {
        enabled = false
        server = ""
        username = ""
        apiKey = ""
        verifyState = .idle
        AppSettings.shared.clearResonance()
    }
}
