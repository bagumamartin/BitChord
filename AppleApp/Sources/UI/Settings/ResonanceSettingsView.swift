import SwiftUI
import BitChordShared

/// Resonance (self-hosted scrobbling) settings.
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
                SettingsField("Server", text: $server, prompt: "https://", kind: .url)
                SettingsField("Username", text: $username, prompt: String(localized: "Required"))
                SettingsField("API Key", text: $apiKey, prompt: String(localized: "Required"), kind: .secret)
                Button(action: verify) {
                    HStack {
                        Text("Test Connection")
                        Spacer()
                        if verifyState == .checking { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(!configured || verifyState == .checking)
            } footer: {
                switch verifyState {
                case .connected:
                    Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .rejected:
                    Text("The server didn’t accept these details.").foregroundStyle(.red)
                case .idle, .checking:
                    Text("Resonance is a scrobbling server you run yourself. Create the API key there first.")
                }
            }
            Section {
                Toggle("Scrobble Songs", isOn: $enabled.animation())
                    .disabled(!configured)
                if enabled && configured {
                    SettingsSlider(title: "After Playing", valueText: "\(Int(threshold))%",
                                   value: $threshold, range: 10...100, step: 5)
                }
            }
            if configured {
                Section { Button("Disconnect", role: .destructive, action: disconnect) }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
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
