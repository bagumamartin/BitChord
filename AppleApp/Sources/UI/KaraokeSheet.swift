import SwiftUI
import BitChordShared

/// Karaoke: real source separation into four stems, each with its own
/// slider, plus the Sing vocal reduction that remains the fallback when this
/// device cannot run the stem model.
///
/// Native system controls only — a switch, sliders, a progress view — in a
/// List, so the sheet looks like every other settings surface. When the
/// current output route bypasses BitChord's DSP entirely (bit-perfect
/// exclusive output or Apple's Dolby renderer), neither Karaoke nor Sing
/// affects what is heard — same pattern as SpeedPitchSheet.
struct KaraokeSheet: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.dismiss) private var dismiss

    private var store: AutomixModelStore { .shared }

    /// When the current output route bypasses BitChord's DSP entirely,
    /// nothing in this sheet changes what is heard.
    private var bypassReason: String? {
        controller.settingsAudioReadout.processingBypass
    }

    /// The model's download and state; once Karaoke has it there is nothing to
    /// do about it, and before there is anything there is only the switch.
    private var showsModel: Bool {
        switch store.status(of: .stems) {
        case .installed: !controller.karaokeEnabled
        case .notInstalled: controller.karaokeEnabled
        default: true
        }
    }

    private var statusText: String {
        guard controller.karaokeEnabled else { return String(localized: "Off") }
        switch controller.karaokeStatus {
        case .off:
            return String(localized: "Off")
        case .preparing:
            return String(localized: "Preparing…")
        case .singing:
            return String(localized: "On")
        case .notOnThisOutput:
            return String(localized: "Not on this output")
        case .failed:
            return String(localized: "Failed on this track")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(String(localized: "Karaoke"), isOn: Binding(
                        get: { controller.karaokeEnabled },
                        set: { controller.setKaraokeEnabled($0) }
                    ))
                    .disabled(!KaraokeDevice.shared.mayRun || bypassReason != nil)
                    if let reason = bypassReason {
                        Text(reason)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if controller.karaokeEnabled {
                        LabeledContent(String(localized: "Status"), value: statusText)
                    }
                    if let explanation = controller.karaokeExplanation {
                        Text(explanation)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text(String(localized: "Source separation"))
                } footer: {
                    Text(String(localized: "Splits the song into vocals, drums, bass and other, each at its own level. Automix pauses while Karaoke is on."))
                }

                if controller.karaokeEnabled {
                    stemsSection
                }

                if showsModel {
                    Section(store.spec(.stems).displayName) { ModelDownloadRows(download: ModelDownload(ids: [.stems])) }
                }

                if !controller.karaokeEnabled { singSection }
            }
            .navigationTitle(String(localized: "Karaoke"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    // MARK: - Stems

    private var stemsSection: some View {
        Section {
            ForEach(KaraokeStem.allCases) { stem in
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent(stem.label, value: percent(controller.karaokeLevel(stem: stem)))
                    Slider(
                        value: Binding(
                            get: { Double(controller.karaokeLevel(stem: stem)) },
                            set: { controller.updateKaraokeLevel(stem: stem, value: Float($0)) }
                        ),
                        in: 0...1
                    )
                    .accessibilityLabel(stem.label)
                    .accessibilityValue(percent(controller.karaokeLevel(stem: stem)))
                }
            }
            Button(String(localized: "Reset")) {
                controller.resetKaraokeLevels()
            }
            .disabled(bypassReason != nil)
        } header: {
            Text(String(localized: "Stems"))
        } footer: {
            Text(String(localized: "Vocals starts turned down so you can sing along. Reset returns vocals to 20% and the rest to full."))
        }
        .disabled(bypassReason != nil)
    }

    // MARK: - Sing fallback

    private var singSection: some View {
        Section {
            LabeledContent(String(localized: "Vocal reduction"), value: formatLevel(Double(controller.singLevel)))
            Slider(
                value: Binding(
                    get: { Double(controller.singLevel) },
                    set: { controller.updateSingLevel(Float($0)) }
                ),
                in: 0...1,
                step: 0.05
            )
            .accessibilityLabel(String(localized: "Vocal reduction level"))
            .accessibilityValue(formatLevel(Double(controller.singLevel)))
            .disabled(bypassReason != nil)
            if controller.singLevel > 0.001 {
                Button(String(localized: "Reset")) {
                    PlatformSettings.shared.putFloat(key: "sing_level", value: 0.0)
                    controller.updateSingLevel(0.0)
                }
            }
        } header: {
            Text(String(localized: "Sing"))
        } footer: {
            Text(String(localized: "Sing reduces centered vocals so you can sing along. It stays available when Karaoke cannot run on this device."))
        }
    }

    private func percent(_ value: Float) -> String {
        String(format: "%.0f%%", Double(value) * 100)
    }

    private func formatLevel(_ value: Double) -> String {
        if value < 0.001 {
            return String(localized: "Off")
        }
        return String(format: "%.0f%%", value * 100)
    }
}
