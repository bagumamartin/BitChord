import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
import CoreAudio
#endif

/// Where to send the music: this device, or a Cast receiver on the network.
///
/// On a Mac this device is each of its outputs, AirPlay speakers among them.
/// The engine plays to whichever the system has chosen, so music sent over
/// AirPlay keeps its transitions, equalizer and gapless joins. On iPhone and
/// iPad that choice is the system's own picker, beside this button.
struct OutputPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    private var manager: CastManager { .shared }
    #if os(macOS)
    @State private var outputs: [MacAudioRoutes.Snapshot] = []
    @State private var selected: AudioDeviceID = 0
    #endif

    var body: some View {
        NavigationStack {
            List {
                #if os(macOS)
                Section("Speakers") {
                    ForEach(outputs, id: \.device) { output in
                        row(output.name, detail: output.kind == "AirPlay" ? output.kind : nil, symbol: Self.symbol(of: output),
                            selected: manager.device == nil && output.device == selected, busy: false) {
                            MacAudioRoutes.select(output.device)
                            selected = output.device
                            manager.disconnect(resumeHere: true)
                        }
                    }
                    Button("AirPlay Speakers…", systemImage: "airplayaudio") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Choose an AirPlay speaker as the output in Sound settings, and BitChord plays there.")
                }
                #else
                Section {
                    row(Self.thisDeviceName, detail: nil, symbol: Self.thisDeviceSymbol,
                        selected: manager.device == nil, busy: false) {
                        manager.disconnect(resumeHere: true)
                        dismiss()
                    }
                }
                #endif
                Section {
                    ForEach(listed) { device in
                        let chosen = device.id == manager.device?.id
                        row(device.name, detail: device.model, symbol: "tv.and.hifispeaker.fill",
                            selected: chosen && manager.isCasting, busy: chosen && manager.isConnecting) {
                            if !chosen { manager.connect(to: device) }
                        }
                    }
                    if listed.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Looking for devices…").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Chromecast and Google Cast")
                } footer: {
                    if let error = manager.error {
                        Text(error).foregroundStyle(.red)
                    } else if listed.isEmpty {
                        Text("Devices need to be on the same Wi‑Fi network, and BitChord needs Local Network access in Settings.")
                    }
                }
            }
            .navigationTitle("Play On")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(width: 360, height: 380)
        #endif
        #if os(macOS)
        .task {
            // Speakers come and go, and one may be picked in Sound settings
            // while this is open.
            while !Task.isCancelled {
                let (found, current) = (MacAudioRoutes.outputs(), MacAudioRoutes.current().device)
                if found != outputs { outputs = found }
                if current != selected { selected = current }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        #endif
        .onAppear { manager.error = nil; manager.startBrowsing() }
        .onDisappear { manager.stopBrowsing() }
        .onChange(of: manager.isCasting) { _, casting in if casting { dismiss() } }
    }

    /// The one in use stays listed even while it stops announcing itself.
    private var listed: [CastDevice] {
        guard let used = manager.device, !manager.devices.contains(where: { $0.id == used.id }) else { return manager.devices }
        return [used] + manager.devices
    }

    private func row(_ name: String, detail: String?, symbol: String, selected: Bool, busy: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                    if let detail, !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    #if os(macOS)
    private static func symbol(of output: MacAudioRoutes.Snapshot) -> String {
        switch output.kind {
        case "AirPlay": "airplayaudio"
        case "Built-in": "laptopcomputer"
        case "Bluetooth": "headphones"
        default: "hifispeaker"
        }
    }
    #else
    private static var thisDeviceName: String {
        UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "This iPad") : String(localized: "This iPhone")
    }

    private static var thisDeviceSymbol: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    }
    #endif
}

/// Opens the list from the player's toolbar.
struct OutputPickerButton: View {
    @State private var presented = false

    private var symbol: String {
        #if os(macOS)
        CastManager.shared.isCasting ? "tv.and.hifispeaker.fill" : "airplayaudio"
        #else
        "tv.and.hifispeaker.fill"
        #endif
    }

    var body: some View {
        Button { presented = true } label: {
            Label("Play On", systemImage: symbol)
                .labelStyle(.iconOnly)
                .foregroundStyle(CastManager.shared.isCasting ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .help("Choose where the music plays")
        .sheet(isPresented: $presented) { OutputPickerSheet() }
    }
}
