import SwiftUI
import BitChordShared

/// Sing vocal reduction control. A single slider from Off (0.0) to Full (1.0)
/// drives the native center-extraction DSP stage on the mixed stream.
///
/// When the current output route bypasses BitChord's DSP entirely
/// (bit-perfect exclusive output or Apple's Dolby renderer), the slider has
/// no effect on what is heard — same pattern as SpeedPitchSheet.
struct SingControlSheet: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.dismiss) private var dismiss

    private var level: Double {
        Double(controller.singLevel)
    }

    private var isOff: Bool {
        level < 0.001
    }

    /// When the current output route bypasses BitChord's DSP entirely
    /// (bit-perfect exclusive output or Apple's Dolby renderer), Sing has no
    /// effect on what is heard. Say so rather than letting the listener move
    /// a slider that does nothing.
    private var bypassReason: String? {
        controller.settingsAudioReadout.processingBypass
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Spacer(minLength: 12)

                if let reason = bypassReason {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                        .padding(.bottom, 16)
                }

                levelSection
                    .padding(.bottom, 20)
                    .disabled(bypassReason != nil)

                if !isOff && bypassReason == nil {
                    Button("Reset") {
                        Haptics.play(.tap)
                        reset()
                    }
                    .padding(.top, 4)
                }

                Spacer(minLength: 0)

                Text("Sing reduces centered vocals so you can sing along. Instruments panned left or right are left mostly intact. Applies immediately and persists across tracks.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.bottom, 20)
            }
            .navigationTitle("Sing")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.height(380)])
        .presentationDragIndicator(.visible)
        #endif
    }

    // MARK: - Level

    private var levelSection: some View {
        VStack(spacing: 8) {
            Text(formatLevel(level))
                .scaledFont(size: 44, weight: .bold, design: .rounded)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.snappy, value: level)
                .foregroundStyle(.primary)

            Text("Vocal Reduction")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)

            HStack(spacing: 20) {
                stepButton("minus", label: String(localized: "Less reduction"), disabled: level <= 0) {
                    applyLevel(level - 0.1)
                }
                Slider(
                    value: Binding(
                        get: { level },
                        set: { applyLevel($0) }
                    ),
                    in: 0...1,
                    step: 0.05
                )
                .accessibilityLabel("Vocal reduction level")
                .accessibilityValue(formatLevel(level))
                stepButton("plus", label: String(localized: "More reduction"), disabled: level >= 1) {
                    applyLevel(level + 0.1)
                }
            }
            .padding(.horizontal, 28)
        }
    }

    // MARK: - Actions

    private func applyLevel(_ value: Double) {
        let clamped = min(max(value, 0), 1)
        let rounded = (clamped * 20).rounded() / 20 // snap to 0.05
        Haptics.play(.tap)
        PlatformSettings.shared.putFloat(key: "sing_level", value: Float(rounded))
        controller.updateSingLevel(Float(rounded))
    }

    private func reset() {
        PlatformSettings.shared.putFloat(key: "sing_level", value: 0.0)
        controller.updateSingLevel(0.0)
    }

    private func formatLevel(_ value: Double) -> String {
        if value < 0.001 {
            return String(localized: "Off")
        }
        return String(format: "%.0f%%", value * 100)
    }

    /// A −/+ button, disabled at whichever end of the range it has reached.
    private func stepButton(
        _ icon: String, label: String, disabled: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .scaledFont(size: 17, weight: .bold)
                .frame(width: 44, height: 44)
                .background(.quaternary, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .accessibilityLabel(label)
    }
}
