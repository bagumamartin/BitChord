import SwiftUI
import BitChordShared

/// Settings ▸ Accounts: who is listening, and the services told about it.
/// Each service has a page of its own; this one says which are connected.
struct AccountIntegrationsView: View {
    @Environment(AuthController.self) private var auth
    @Binding var loginPresented: Bool
    @Binding var discordPresented: Bool
    @State private var showingSignOutConfirmation = false
    /// What each service row says, re-read whenever this page comes back.
    @State private var services = ServiceStatus()

    var body: some View {
        Form {
            // A session that is saved but could not be put back is otherwise
            // invisible: every request simply goes out signed out.
            if let reason = auth.sessionUnavailableReason {
                Section {
                    Label {
                        Text(reason)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }

            Section("YouTube Music") {
                if auth.signedIn {
                    HStack(spacing: 14) {
                        Avatar(url: auth.accountPhotoUrl, name: auth.accountName ?? "", side: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(auth.accountName ?? String(localized: "Signed In")).font(.headline)
                            if let email = auth.accountEmail, !email.isEmpty {
                                Text(email).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    // With one channel there is nothing to choose.
                    if let account = auth.listeningAs, account.profiles.count > 1 {
                        SettingsPicker("Channel", selection: Binding(
                            get: { account.activeProfileId ?? "" },
                            set: { auth.select(accountId: account.id, profileId: $0) }
                        )) {
                            ForEach(account.profiles) { Text($0.name).tag($0.id) }
                        }
                    }
                    SettingsLink("Manage Accounts") { ManageAccountsView { loginPresented = true } }
                    Button("Sign Out", role: .destructive) { showingSignOutConfirmation = true }
                } else {
                    Button("Sign In…") { loginPresented = true }
                }
            }

            Section {
                SettingsLink("Discord", value: services.discord) { DiscordSettingsPage(loginPresented: $discordPresented) }
                SettingsLink("Last.fm", value: services.lastFm) { LastFmSettingsPage() }
                SettingsLink("ListenBrainz", value: services.listenBrainz) { ListenBrainzSettingsPage() }
                SettingsLink("Resonance", value: services.resonance) { ResonanceSettingsView() }
            } header: {
                Text("Share What You Play")
            }

            if services.scrobbles {
                Section { SettingsLink("Scrobbling Rules") { ScrobblingRulesPage() } }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("Accounts")
        .onAppear { services = ServiceStatus() }
        .onChange(of: discordPresented) { _, _ in services = ServiceStatus() }
        .confirmationDialog(
            "Sign Out of YouTube Music?",
            isPresented: $showingSignOutConfirmation,
            titleVisibility: .visible
        ) {
            Button("Sign Out", role: .destructive, action: auth.signOut)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This also removes the sign-in from iCloud Keychain. Devices that already adopted it may remain signed in.")
        }
    }
}

/// Which services are connected, as the rows say it.
private struct ServiceStatus {
    var discord: String
    var lastFm: String
    var listenBrainz: String
    var resonance: String
    var scrobbles: Bool

    init() {
        let settings = PlatformSettings.shared
        func has(_ secret: String) -> Bool { !(settings.getSecret(key: secret) ?? "").isEmpty }
        func state(connected: Bool, enabled: Bool) -> String {
            guard connected else { return String(localized: "Not Connected") }
            return enabled ? String(localized: "On") : String(localized: "Off")
        }
        let lastFmOn = has("lastfm_session") && settings.getBoolean(key: "lastfm_enabled", default: false)
        let listenBrainzOn = has("listenbrainz_token") && settings.getBoolean(key: "listenbrainz_enabled", default: false)
        discord = state(connected: has("discord_token"), enabled: settings.getBoolean(key: "discord_rpc_enabled", default: true))
        lastFm = state(connected: has("lastfm_session"), enabled: lastFmOn)
        listenBrainz = state(connected: has("listenbrainz_token"), enabled: listenBrainzOn)
        resonance = state(connected: has("resonance_api_key"), enabled: settings.getBoolean(key: "resonance_enabled", default: false))
        scrobbles = lastFmOn || listenBrainzOn
    }
}

// MARK: - Discord

struct DiscordSettingsPage: View {
    @Binding var loginPresented: Bool

    @State private var connected = !(PlatformSettings.shared.getSecret(key: "discord_token") ?? "").isEmpty
    @State private var username = PlatformSettings.shared.getString(key: "discord_username", default: "")
    @State private var enabled = PlatformSettings.shared.getBoolean(key: "discord_rpc_enabled", default: true)
    @State private var status = PlatformSettings.shared.getString(key: "discord_status", default: "online")
    @State private var activity = PlatformSettings.shared.getString(key: "discord_activity_type", default: "listening")
    @State private var activityName = PlatformSettings.shared.getString(key: "discord_activity_name", default: "")
    @State private var swapped = PlatformSettings.shared.getBoolean(key: "discord_swap_title", default: false)
    @State private var leadsWithSong = PlatformSettings.shared.getBoolean(key: "discord_use_details", default: false)
    @State private var showAudioQuality = PlatformSettings.shared.getBoolean(key: "discord_show_audio_quality", default: true)
    @State private var customized = PlatformSettings.shared.getBoolean(key: "discord_advanced_mode", default: false)
    @State private var button1Text = PlatformSettings.shared.getString(key: "discord_button_1_text", default: "")
    @State private var button1Visible = PlatformSettings.shared.getBoolean(key: "discord_button_1_visible", default: true)
    @State private var button2Text = PlatformSettings.shared.getString(key: "discord_button_2_text", default: "")
    @State private var button2Visible = PlatformSettings.shared.getBoolean(key: "discord_button_2_visible", default: true)

    var body: some View {
        Form {
            if connected {
                Section {
                    if !username.isEmpty { LabeledContent("Account", value: "@\(username)") }
                    Toggle("Show What You’re Playing", isOn: $enabled.animation())
                }
                if enabled {
                    Section {
                        Toggle("Show Song in Status", isOn: $leadsWithSong)
                        Toggle("Swap Title and Artist", isOn: $swapped)
                        Toggle("Show Audio Quality", isOn: $showAudioQuality)
                        Toggle("Customize", isOn: $customized.animation())
                    }
                    if customized {
                        Section {
                            SettingsPicker("Status", selection: $status) {
                                Text("Online").tag("online")
                                Text("Idle").tag("idle")
                                Text("Do Not Disturb").tag("dnd")
                                Text("Invisible").tag("invisible")
                            }
                            SettingsPicker("Activity", selection: $activity) {
                                Text("Listening").tag("listening")
                                Text("Playing").tag("playing")
                                Text("Watching").tag("watching")
                                Text("Competing").tag("competing")
                            }
                            SettingsField("Name", text: $activityName, prompt: "BitChord")
                        } footer: {
                            Text("\("{song_name}, {artist_name}, {album_name}") are replaced with the song’s own.")
                        }
                        Section("Song Button") {
                            Toggle("Show Button", isOn: $button1Visible.animation())
                            if button1Visible { SettingsField("Label", text: $button1Text) }
                        }
                        Section("BitChord Button") {
                            Toggle("Show Button", isOn: $button2Visible.animation())
                            if button2Visible { SettingsField("Label", text: $button2Text) }
                        }
                    }
                }
                Section {
                    Button("Disconnect", role: .destructive, action: disconnect)
                }
            } else {
                Section {
                    Button("Connect to Discord…") { loginPresented = true }
                } footer: {
                    Text("Discord has no official way for apps to do this, so BitChord signs in as you. That is against Discord’s terms and at your own risk. Your sign-in stays on this device.")
                }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("Discord")
        .onChange(of: loginPresented) { _, _ in reload() }
        .onAppear(perform: reload)
        .onChange(of: enabled) { _, value in AppSettings.shared.setDiscordRpcEnabled(value: value) }
        .onChange(of: status) { _, value in AppSettings.shared.setDiscordStatus(value: value) }
        .onChange(of: activity) { _, value in AppSettings.shared.setDiscordActivityType(value: value) }
        .onChange(of: activityName) { _, value in AppSettings.shared.setDiscordActivityName(value: value) }
        .onChange(of: swapped) { _, value in AppSettings.shared.setDiscordSwapTitle(value: value) }
        .onChange(of: leadsWithSong) { _, value in AppSettings.shared.setDiscordUseDetails(value: value) }
        .onChange(of: showAudioQuality) { _, value in
            PlatformSettings.shared.putBoolean(key: "discord_show_audio_quality", value: value)
        }
        .onChange(of: customized) { _, value in AppSettings.shared.setDiscordAdvancedMode(value: value) }
        .modifier(DiscordButtonsPersist(
            text1: button1Text, visible1: button1Visible, text2: button2Text, visible2: button2Visible
        ))
    }

    private func reload() {
        connected = !(PlatformSettings.shared.getSecret(key: "discord_token") ?? "").isEmpty
        username = PlatformSettings.shared.getString(key: "discord_username", default: "")
    }

    private func disconnect() {
        DiscordGateway.shared.disconnect()
        AppSettings.shared.setDiscordToken(value: "")
        AppSettings.shared.setDiscordUsername(value: "")
        DiscordWebSession.clear()
        withAnimation { reload() }
    }
}

/// Split from the page so the type checker is not asked for one chain of eleven.
private struct DiscordButtonsPersist: ViewModifier {
    let text1: String
    let visible1: Bool
    let text2: String
    let visible2: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: text1) { _, value in AppSettings.shared.setDiscordButton1Text(value: value) }
            .onChange(of: visible1) { _, value in AppSettings.shared.setDiscordButton1Visible(value: value) }
            .onChange(of: text2) { _, value in AppSettings.shared.setDiscordButton2Text(value: value) }
            .onChange(of: visible2) { _, value in AppSettings.shared.setDiscordButton2Visible(value: value) }
    }
}

// MARK: - Last.fm

struct LastFmSettingsPage: View {
    @Environment(PlaybackController.self) private var controller
    @State private var user = PlatformSettings.shared.getString(key: "lastfm_username", default: "")
    @State private var session = PlatformSettings.shared.getSecret(key: "lastfm_session") ?? ""
    @State private var enabled = PlatformSettings.shared.getBoolean(key: "lastfm_enabled", default: false)
    @State private var scrobble = PlatformSettings.shared.getBoolean(key: "lastfm_scrobble", default: true)
    @State private var nowPlaying = PlatformSettings.shared.getBoolean(key: "lastfm_nowplaying", default: true)
    @State private var key = PlatformSettings.shared.getSecret(key: "lastfm_api_key") ?? ""
    @State private var secret = PlatformSettings.shared.getSecret(key: "lastfm_secret") ?? ""
    /// Set while the browser is asking the listener to allow the connection.
    @State private var waiting = false

    var body: some View {
        Form {
            if session.isEmpty {
                Section {
                    SettingsField("API Key", text: $key, prompt: String(localized: "Required"), kind: .secret)
                    SettingsField("Shared Secret", text: $secret, prompt: String(localized: "Required"), kind: .secret)
                } footer: {
                    Text("Create both at last.fm/api. They stay in your Keychain.")
                }
                Section {
                    if waiting {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Allow BitChord in your browser").foregroundStyle(.secondary)
                        }
                    } else {
                        Button("Connect to Last.fm…") {
                            waiting = true
                            controller.authoriseLastFm()
                        }
                        .disabled(key.isEmpty || secret.isEmpty)
                    }
                }
            } else {
                Section {
                    if !user.isEmpty { LabeledContent("Account", value: user) }
                    Toggle("Last.fm", isOn: $enabled.animation())
                    if enabled {
                        Toggle("Scrobble Songs", isOn: $scrobble)
                        Toggle("Show Now Playing", isOn: $nowPlaying)
                    }
                }
                Section {
                    Button("Disconnect", role: .destructive) {
                        AppSettings.shared.setLastFmSession(value: "")
                        AppSettings.shared.setLastFmUsername(value: "")
                        withAnimation { session = ""; user = ""; enabled = false }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("Last.fm")
        // The session arrives from the browser round trip; look for it while waiting.
        .task(id: waiting) {
            guard waiting else { return }
            for _ in 0..<130 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                let found = PlatformSettings.shared.getSecret(key: "lastfm_session") ?? ""
                if !found.isEmpty {
                    withAnimation {
                        session = found
                        user = PlatformSettings.shared.getString(key: "lastfm_username", default: "")
                        enabled = true
                    }
                    break
                }
            }
            waiting = false
        }
        .onChange(of: enabled) { _, value in AppSettings.shared.setLastFmEnabled(value: value) }
        .onChange(of: scrobble) { _, value in AppSettings.shared.setLastFmScrobble(value: value) }
        .onChange(of: nowPlaying) { _, value in AppSettings.shared.setLastFmNowPlaying(value: value) }
        .onChange(of: key) { _, value in AppSettings.shared.setLastFmApiKey(value: value) }
        .onChange(of: secret) { _, value in AppSettings.shared.setLastFmSecret(value: value) }
    }
}

// MARK: - ListenBrainz

struct ListenBrainzSettingsPage: View {
    @State private var token = PlatformSettings.shared.getSecret(key: "listenbrainz_token") ?? ""
    @State private var enabled = PlatformSettings.shared.getBoolean(key: "listenbrainz_enabled", default: false)

    var body: some View {
        Form {
            Section {
                SettingsField("User Token", text: $token, prompt: String(localized: "Required"), kind: .secret)
                Toggle("Scrobble Songs", isOn: $enabled)
                    .disabled(token.isEmpty)
            } footer: {
                Text("Find your token at listenbrainz.org/settings.")
            }
            if !token.isEmpty {
                Section {
                    Button("Disconnect", role: .destructive) { token = "" }
                }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("ListenBrainz")
        .onChange(of: token) { _, value in
            AppSettings.shared.setListenBrainzToken(value: value)
            if value.isEmpty { enabled = false }
        }
        .onChange(of: enabled) { _, value in AppSettings.shared.setListenBrainzEnabled(value: value) }
    }
}

// MARK: - When a song counts

/// Shared by Last.fm and ListenBrainz.
struct ScrobblingRulesPage: View {
    @Environment(PlaybackController.self) private var controller
    @State private var minimum = Double(PlatformSettings.shared.getInt(key: "scrobble_min_duration", default: 30))
    @State private var percent = Double(PlatformSettings.shared.getFloat(key: "scrobble_delay_percent", default: 0.5))
    @State private var longest = Double(PlatformSettings.shared.getInt(key: "scrobble_delay_seconds", default: 180))
    @State private var artist = PlatformSettings.shared.getString(key: "scrobble_primary_artist", default: "track")

    var body: some View {
        Form {
            Section {
                SettingsSlider(title: "After Playing", valueText: "\(Int((percent * 100).rounded()))%",
                               value: $percent, range: 0.25...0.9, step: 0.05)
                SettingsSlider(title: "Or at Most", valueText: "\(Int(longest)) s",
                               value: $longest, range: 30...480, step: 10)
            } footer: {
                Text("A song is scrobbled at whichever comes first.")
            }
            Section {
                SettingsSlider(title: "Ignore Songs Under", valueText: "\(Int(minimum)) s",
                               value: $minimum, range: 10...120, step: 5)
            }
            Section {
                SettingsPicker("Artist", selection: $artist) {
                    Text("All Artists").tag("track")
                    Text("Main Artist Only").tag("album")
                }
            }
        }
        .formStyle(.grouped)
        .tint(Color.accentColor)
        .navigationTitle("Scrobbling Rules")
        .onChange(of: minimum) { _, value in AppSettings.shared.setScrobbleMinDuration(value: Int32(value)) }
        .onChange(of: percent) { _, value in AppSettings.shared.setScrobbleDelayPercent(value: Float(value)) }
        .onChange(of: longest) { _, value in AppSettings.shared.setScrobbleDelaySeconds(value: Int32(value)) }
        .onChange(of: artist) { _, value in controller.updateScrobblePrimaryArtist(value) }
    }
}
