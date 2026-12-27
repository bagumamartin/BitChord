import SwiftUI

/// BitChord Connect's device sheet: what is nearby, what is paired, what is
/// connected, and the pairing code while one is being compared.
///
/// Presentation-agnostic: a sheet on iPhone and iPad, a sheet or popover on
/// Mac. Reads the playback controller from the environment for the handoff
/// buttons and talks to `ConnectManager.shared` for everything else.
struct ConnectDevicesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PlaybackController.self) private var controller

    @State private var manualHost = ""
    @State private var manualPort = String(ConnectProtocol.defaultPort)

    private var manager: ConnectManager { .shared }

    init() {}

    var body: some View {
        NavigationStack {
            Form {
                if let pairing = manager.pendingPairing {
                    pairingSection(pairing)
                }
                if let device = manager.connectedDevice {
                    connectionSection(device)
                }
                nearbySection
                pairedSection
                manualSection
                discoverableSection
                if let error = manager.lastError, !error.isEmpty {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Connect")
            #if os(macOS)
            .frame(minWidth: 380, minHeight: 420)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { manager.beginBrowsing() }
            .onDisappear { manager.endBrowsing() }
        }
    }

    // MARK: Pairing

    @ViewBuilder
    private func pairingSection(_ pairing: ConnectManager.PendingPairing) -> some View {
        Section {
            VStack(spacing: 8) {
                Text(pairing.code)
                    .font(.system(.largeTitle, design: .monospaced).bold())
                    .monospacedDigit()
                if pairing.incoming {
                    Text("Confirm this code matches on \(pairing.peerName)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else {
                    Text("Waiting for \(pairing.peerName) to confirm this code")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            HStack {
                if pairing.incoming {
                    Button("Decline") { manager.declinePairing() }
                        .buttonStyle(.bordered)
                    Button("Accept") { manager.acceptPairing() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Cancel") { manager.cancelPairing() }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity)
        } header: {
            Text("Pairing")
        }
    }

    // MARK: Active connection

    private func connectionSection(_ device: ConnectManager.Device) -> some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: Self.icon(for: device))
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(.headline)
                    Text(Self.subtitle(for: device))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if manager.isControllingRemote {
                    Text("Remote")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let state = manager.remoteState, let track = state.track {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.callout)
                        .lineLimit(1)
                    Text(statusLine(state, track: track))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            HStack {
                if showsHandOffHere {
                    Button("Hand Off Here") {
                        manager.takeBackPlayback(controller: controller)
                    }
                    .buttonStyle(.borderedProminent)
                } else if controller.current != nil {
                    Button("Hand Off to \(device.name)") {
                        manager.handoffToConnectedDevice(controller: controller)
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Disconnect") { manager.disconnect() }
                    .buttonStyle(.bordered)
            }
        } header: {
            Text("Connected")
        }
    }

    /// The remote holds the music, either because this device handed it off or
    /// because the peer is playing and this device is idle.
    private var showsHandOffHere: Bool {
        manager.isControllingRemote
            || (manager.remoteState?.active == true && !controller.isPlaying)
    }

    private func statusLine(_ state: ConnectState, track: ConnectTrack) -> String {
        var parts: [String] = []
        if let artist = track.artist, !artist.isEmpty {
            parts.append(artist)
        }
        parts.append(state.playing ? String(localized: "Playing (music)", defaultValue: "Playing") : String(localized: "Paused"))
        parts.append(String(localized: "\(formatMs(state.positionMs)) of \(formatMs(state.durationMs))"))
        return parts.joined(separator: " · ")
    }

    private func formatMs(_ ms: Int) -> String {
        let totalSeconds = max(ms, 0) / 1000
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    // MARK: Nearby

    private var nearbySection: some View {
        Section {
            if manager.discoveredDevices.isEmpty {
                Text("No devices nearby yet. The other device needs Allow Remote Control on.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(manager.discoveredDevices) { device in
                HStack(spacing: 12) {
                    Image(systemName: Self.icon(for: device))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                            .lineLimit(1)
                        Text(Self.subtitle(for: device))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if device.connected {
                        Text("Connected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button(device.paired ? "Connect" : "Pair") {
                            manager.connect(to: device)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        } header: {
            Text("Nearby Devices")
        }
    }

    // MARK: Paired

    private var pairedSection: some View {
        Section {
            if manager.pairedDevices.isEmpty {
                Text("No paired devices yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(manager.pairedDevices) { device in
                HStack(spacing: 12) {
                    Image(systemName: Self.icon(for: device))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                            .lineLimit(1)
                        Text(Self.subtitle(for: device))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if device.connected {
                        Text("Connected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Connect") {
                            manager.connect(to: device)
                        }
                        .buttonStyle(.bordered)
                        .disabled(device.serviceName == nil && device.host == nil)
                    }
                    Button(role: .destructive) {
                        manager.unpair(device)
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
        } header: {
            Text("Paired Devices")
        } footer: {
            if manager.pairedDevices.contains(where: { $0.serviceName == nil && !$0.connected }) {
                Text("A paired device can only reconnect while it is nearby, or by manual address.")
                    .font(.caption)
            }
        }
    }

    // MARK: Manual address

    private var manualSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("Address", text: $manualHost)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                TextField("Port", text: $manualPort)
                    .frame(width: 72)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                Button("Connect") {
                    manager.connectManual(
                        host: manualHost,
                        port: UInt16(manualPort) ?? ConnectProtocol.defaultPort
                    )
                }
                .buttonStyle(.bordered)
                .disabled(manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("Manual Address")
        } footer: {
            Text("If this network blocks device discovery, enter the other device's address and port directly.")
                .font(.caption)
        }
    }

    // MARK: Discoverable

    private var discoverableSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { manager.isDiscoverable },
                set: { manager.isDiscoverable = $0 }
            )) {
                Text("Allow Remote Control")
            }
            Text("Lets devices on this network find this one, pair with it, and control its playback.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Device presentation

    static func icon(for device: ConnectManager.Device) -> String {
        let platform = device.platform.lowercased()
        let form = device.form.lowercased()
        if platform.contains("android") { return "phone" }
        if platform.contains("ipad") || form == "tablet" { return "ipad" }
        if platform.contains("ios") || form == "phone" { return "iphone" }
        if form == "laptop" { return "laptopcomputer" }
        if platform.contains("mac") || form == "desktop" { return "desktopcomputer" }
        return "display"
    }

    static func subtitle(for device: ConnectManager.Device) -> String {
        var parts: [String] = []
        if !device.platform.isEmpty {
            parts.append(device.platform)
        }
        if device.paired {
            parts.append(String(localized: "Paired"))
        }
        if parts.isEmpty {
            return String(localized: "Nearby")
        }
        return parts.joined(separator: " · ")
    }
}
