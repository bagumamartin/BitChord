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
        content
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

    #if os(macOS)
    /// Hangs from its button, like the Downloads list and the system's own
    /// sound menu, and is no taller than what it holds.
    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Play On")
                .font(.title3.weight(.bold))
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            title("Speakers")
            ForEach(outputs, id: \.device) { output in
                row(output.name, detail: output.kind == "AirPlay" ? output.kind : nil, symbol: Self.symbol(of: output),
                    selected: manager.device == nil && output.device == selected, busy: false) {
                    MacAudioRoutes.select(output.device)
                    selected = output.device
                    manager.disconnect(resumeHere: true)
                }
            }
            row(String(localized: "AirPlay Speakers…"), detail: nil, symbol: "airplayaudio", selected: false, busy: false) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
            .help("Choose an AirPlay speaker as the output in Sound settings, and BitChord plays there.")
            Divider().padding(.horizontal, 8).padding(.vertical, 8)
            title("Chromecast and Google Cast")
            castRows
            note
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.top, 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 14)
        .frame(width: 300)
    }

    private func title(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.bottom, 2)
    }
    #else
    private var content: some View {
        NavigationStack {
            List {
                Section {
                    row(Self.thisDeviceName, detail: nil, symbol: Self.thisDeviceSymbol,
                        selected: manager.device == nil, busy: false) {
                        manager.disconnect(resumeHere: true)
                        dismiss()
                    }
                }
                Section {
                    castRows
                } header: {
                    Text("Chromecast and Google Cast").textCase(nil)
                } footer: {
                    note
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Play On")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.fontWeight(.semibold) }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
    #endif

    @ViewBuilder
    private var castRows: some View {
        ForEach(listed) { device in
            let chosen = device.id == manager.device?.id
            row(device.name, detail: device.model, symbol: "tv.and.hifispeaker.fill",
                selected: chosen && manager.isCasting, busy: chosen && manager.isConnecting) {
                if !chosen { manager.connect(to: device) }
            }
        }
        if listed.isEmpty {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).frame(width: Self.badge, height: Self.badge)
                Text("Looking for devices…").foregroundStyle(.secondary)
            }
            .outputRow()
        }
    }

    @ViewBuilder
    private var note: some View {
        if let error = manager.error {
            Text(error).foregroundStyle(.red)
        } else if listed.isEmpty {
            Text("Devices need to be on the same Wi‑Fi network, and BitChord needs Local Network access in Settings.")
        }
    }

    /// The one in use stays listed even while it stops announcing itself.
    private var listed: [CastDevice] {
        guard let used = manager.device, !manager.devices.contains(where: { $0.id == used.id }) else { return manager.devices }
        return [used] + manager.devices
    }

    private func row(_ name: String, detail: String?, symbol: String, selected: Bool, busy: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                // Filled when the music is there, as Control Center shows it.
                Image(systemName: symbol)
                    .font(.system(size: Self.badge * 0.44, weight: .medium))
                    .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .frame(width: Self.badge, height: Self.badge)
                    .background(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary.opacity(0.1)), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).foregroundStyle(.primary).lineLimit(1)
                    if let detail, !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if busy { ProgressView().controlSize(.small) }
                #if os(iOS)
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
                #endif
            }
            .outputRow()
        }
        .buttonStyle(SheetRowButtonStyle())
        #if os(macOS)
        .clipShape(.rect(cornerRadius: 8, style: .continuous))
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    #if os(macOS)
    private static let badge: CGFloat = 28
    #else
    private static let badge: CGFloat = 34
    #endif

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

private extension View {
    func outputRow() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            #if os(macOS)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            #endif
            .contentShape(Rectangle())
    }
}

/// Opens the list from the player's toolbar.
struct OutputPickerButton: View {
    /// The window's own scheme, when the button sits on a surface that is
    /// always dark and the list should not be.
    var sheetScheme: ColorScheme?
    @Environment(\.colorScheme) private var colorScheme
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
        #if os(macOS)
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            OutputPickerSheet().environment(\.colorScheme, sheetScheme ?? colorScheme)
        }
        #else
        .sheet(isPresented: $presented) { OutputPickerSheet() }
        #endif
    }
}
