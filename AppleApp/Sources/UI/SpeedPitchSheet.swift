import SwiftUI
import BitChordShared

/// Speed changes tempo with WSOLA. Independent pitch control stretches
/// the audio first, then resamples it to restore the original duration.
struct SpeedPitchSheet: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.dismiss) private var dismiss

    /// Read from the controller rather than a `@State` copy, so the slider
    /// and the stepper buttons cannot disagree: both write through the
    /// controller and re-read the one number.
    private var speed: Double {
        Double(controller.playbackRate)
    }

    private var pitch: Double {
        Double(controller.pitchSemitones)
    }

    private var isNeutral: Bool {
        abs(speed - 1.0) < 0.001 && abs(pitch) < 0.001
    }

    /// When the current output route bypasses BitChord's DSP entirely
    /// (bit-perfect exclusive output or Apple's Dolby renderer), speed and
    /// pitch have no effect on what is heard. Say so rather than letting the
    /// listener move sliders that do nothing.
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

                speedSection
                    .padding(.bottom, 28)
                    .disabled(bypassReason != nil)

                Divider()
                    .padding(.horizontal, 28)
                    .padding(.bottom, 28)

                pitchSection
                    .padding(.bottom, 20)
                    .disabled(bypassReason != nil)

                if !isNeutral && bypassReason == nil {
                    Button("Reset") {
                        Haptics.play(.tap)
                        resetAll()
                    }
                    .padding(.top, 4)
                }

                Spacer(minLength: 0)

                Text("Speed changes tempo without pitch. Pitch transposes without tempo. Both apply immediately and persist across tracks.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.bottom, 20)
            }
            .navigationTitle("Speed & Pitch")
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
        .presentationDetents([.height(480)])
        .presentationDragIndicator(.visible)
        #endif
    }

    // MARK: - Speed

    private var speedSection: some View {
        VStack(spacing: 8) {
            Text(String(format: "%.2fx", speed))
                .scaledFont(size: 44, weight: .bold, design: .rounded)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.snappy, value: speed)
                .foregroundStyle(.primary)

            Text("Speed")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)

            HStack(spacing: 20) {
                stepButton("minus", label: String(localized: "Slower"), disabled: speed <= 0.5) {
                    applySpeed(speed - 0.05)
                }
                Slider(
                    value: Binding(
                        get: { speed },
                        set: { applySpeed($0) }
                    ),
                    in: 0.5...2.0,
                    step: 0.05
                )
                .accessibilityLabel("Playback speed")
                .accessibilityValue(String(format: "%.2fx", speed))
                stepButton("plus", label: String(localized: "Faster"), disabled: speed >= 2.0) {
                    applySpeed(speed + 0.05)
                }
            }
            .padding(.horizontal, 28)
        }
    }

    // MARK: - Pitch

    private var pitchSection: some View {
        VStack(spacing: 8) {
            Text(formatPitch(pitch))
                .scaledFont(size: 44, weight: .bold, design: .rounded)
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.snappy, value: pitch)
                .foregroundStyle(.primary)

            Text("Pitch")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)

            HStack(spacing: 20) {
                stepButton("minus", label: String(localized: "Down one semitone"), disabled: pitch <= -12) {
                    applyPitch(pitch - 1)
                }
                Slider(
                    value: Binding(
                        get: { pitch },
                        set: { applyPitch($0.rounded()) }
                    ),
                    in: -12...12,
                    step: 1
                )
                .accessibilityLabel("Pitch shift")
                .accessibilityValue(formatPitch(pitch))
                stepButton("plus", label: String(localized: "Up one semitone"), disabled: pitch >= 12) {
                    applyPitch(pitch + 1)
                }
            }
            .padding(.horizontal, 28)
        }
    }

    // MARK: - Actions

    private func applySpeed(_ value: Double) {
        let clamped = min(max(value, 0.5), 2.0)
        let rounded = (clamped * 20).rounded() / 20 // snap to 0.05
        Haptics.play(.tap)
        // Use the shared AppSettings setter, same as the Settings screen, so
        // the StateFlow stays in sync for any other observer.
        AppSettings.shared.setPlaybackSpeed(value: Float(rounded))
        controller.updateSpeed(Float(rounded))
    }

    private func applyPitch(_ value: Double) {
        let clamped = min(max(value, -12), 12).rounded()
        Haptics.play(.tap)
        // No AppSettings setter exists for pitch_semitones; PlatformSettings
        // is the persistence tier the controller reads back on startup.
        PlatformSettings.shared.putFloat(key: "pitch_semitones", value: Float(clamped))
        controller.updatePitch(Float(clamped))
    }

    private func resetAll() {
        AppSettings.shared.setPlaybackSpeed(value: 1.0)
        PlatformSettings.shared.putFloat(key: "pitch_semitones", value: 0.0)
        controller.updateSpeed(1.0)
        controller.updatePitch(0.0)
    }

    private func formatPitch(_ semitones: Double) -> String {
        let rounded = semitones.rounded()
        if rounded == 0 {
            return "0 st"
        }
        return String(format: "%+.0f st", rounded)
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
