import SwiftUI
import BitChordShared

// Audio: what is streamed, how it sounds, and how it leaves the device.
extension SettingsView {
    func buildAudioRows(_ rows: inout SettingsRows) {
        let readout = controller.settingsAudioReadout

        rows.group("Quality", footer: "Highest Available plays lossless when a source has it.")
        rows.row("Wi-Fi Streaming", "wifi", "quality", "lossless", "flac", "hi-res", "bitrate", "data saver") {
            SettingsPicker("Wi-Fi Streaming", selection: $wifiQuality) {
                AudioQualityOption.choices(AudioQualityOption.stream)
            }
        }
        rows.row("Cellular Streaming", "hotspot", "mobile data", "metered", "quality", "lossless", "flac", "bitrate", "data saver") {
            SettingsPicker(MeteredNetwork.streaming, selection: $cellQuality) {
                AudioQualityOption.choices(AudioQualityOption.stream)
            }
        }
        rows.row("YouTube Music", "codec", "opus", "aac", "ytm", "format", "premium", "256", "bitrate") {
            SettingsLink("YouTube Music", value: YouTubeAudio.current(
                codec: ytmCodecPreference, premium: youtubePremium, signedIn: auth.signedIn
            ).name) {
                YouTubeAudioPage(
                    codec: $ytmCodecPreference, premium: $youtubePremium,
                    capped: [wifiQuality, cellQuality].contains { $0 == "LOW" || $0 == "MEDIUM" }
                )
            }
        }
        rows.row("Apply to Current Song", "refresh", "reload", "current track", "quality", when: canReapplyQuality) {
            Button(qualityAppliedTo == qualityToApply ? "Applied to Current Song" : "Apply to Current Song") {
                controller.applySavedQualityToCurrentTrack()
                qualityAppliedTo = qualityToApply
            }
            .disabled(qualityAppliedTo == qualityToApply)
        }

        rows.group("Sound", footer: soundFooter(readout))
        rows.row("Sound Mode", "transparent", "enhanced", "dynamic", "clarity", "compressor", "match loudness", "compare", "exciter") {
            SettingsLink("Sound Mode", value: SoundModePage.name(controller.soundMode)) { SoundModePage() }
        }
        rows.row("Equalizer", "eq", "bands", "bass", "treble", "tone", "balance") {
            SettingsLink("Equalizer") { EqualizerView() }
        }
        rows.row("Loudness Normalization", "volume", "level", "replaygain", "track", "album", "normalize") {
            SettingsPicker("Loudness Normalization", selection: normalization) {
                Text("Off").tag("OFF")
                Text("By Track").tag("TRACK")
                Text("By Album").tag("ALBUM")
            }
        }
        #if os(iOS)
        rows.row("Normalize on Built-In Speaker", "speaker", "loudness", when: loudness) {
            Toggle("Normalize on Built-In Speaker", isOn: Binding(
                get: { !loudnessOffOnSpeaker }, set: { loudnessOffOnSpeaker = !$0 }
            ))
        }
        #endif
        #if os(macOS)
        rows.row("Apple Spatial Audio", "airpods", "spatialize stereo", "head tracked") {
            SettingsToggle("Apple Spatial Audio",
                detail: preferUsbDac ? "Not available while Prefer USB Audio is on"
                    : "Turn head tracking on or off in Control Center while music plays",
                isOn: $appleSpatialAudio)
                .onChange(of: appleSpatialAudio) { _, enabled in controller.updateAppleSpatialAudio(enabled) }
                .disabled(preferUsbDac)
        }
        #endif
        rows.row("Spatial Effect", "spatial audio", "head tracking", "widening", "stereo", "airpods") {
            SettingsToggle("Spatial Effect", detail: "Widens stereo and follows your head", isOn: $spatial)
                .disabled(controller.soundMode != "ENHANCED")
                #if os(macOS)
                .disabled(appleSpatialAudio && !preferUsbDac)
                #endif
        }
        rows.row("Dolby Atmos", "surround", "immersive") {
            SettingsToggle(
                "Dolby Atmos",
                detail: AppleDolbyRenderer.available ? nil : "Not supported on this device",
                isOn: AppleDolbyRenderer.available ? $dolbyAtmos : .constant(false)
            )
            .disabled(!AppleDolbyRenderer.available)
        }

        #if os(macOS)
        rows.group("Output", footer: bitPerfect ? "Bit-perfect output bypasses volume, effects and transitions." : nil)
        #else
        rows.group("Output")
        #endif
        rows.row("Match Sample Rate", "hz", "resampling", "source sample rate", "clock") {
            SettingsToggle("Match Sample Rate", detail: "Plays each song at its own rate when the output allows it", isOn: $matchSourceRate)
        }
        rows.row("Prefer USB Audio", "usb", "dac", "headphone amp") {
            Toggle("Prefer USB Audio", isOn: $preferUsbDac)
        }
        #if os(macOS)
        rows.row("Bit-Perfect Output", "exclusive", "hog", "lossless", "dac", "bypass") {
            SettingsToggle("Bit-Perfect Output", detail: "Takes exclusive control of the output", isOn: $bitPerfect)
        }
        rows.row("Output Precision", "bit depth", "pcm 16", "float 32", "precision") {
            SettingsPicker("Output Precision", selection: $outputPcm) {
                Text("16-Bit").tag("PCM_16")
                Text("32-Bit Float").tag("FLOAT_32")
            }
        }
        #endif
        rows.row("Audio Pipeline", "current output", "decoder", "format", "sample rate", "diagnostics", "processing", "technical") {
            Button("Show Audio Pipeline…") { showingPipeline = true }
        }
    }

    /// Off, by track or by album: one question, stored as a switch and a mode.
    private var normalization: Binding<String> {
        Binding(
            get: { loudness ? loudnessModeSelection : "OFF" },
            set: { mode in
                if mode != "OFF" { loudnessModeSelection = mode }
                loudness = mode != "OFF"
            }
        )
    }

    /// The song with the choices above it, so changing one offers it again.
    private var qualityToApply: String {
        [controller.current?.id ?? "", wifiQuality, cellQuality, ytmCodecPreference, "\(youtubePremium)"].joined(separator: "|")
    }

    /// A streamed song can be fetched again at the quality just chosen. A
    /// local file, or anything while offline, has only the copy it has.
    private var canReapplyQuality: Bool {
        guard let current = controller.current, !current.isLocal else { return false }
        return !offlineOnly && controller.resolvedOrigin[current.id] != .local
    }

    /// Why something in the group is dimmed or silent, when something is.
    private func soundFooter(_ readout: AudioSettingsReadout) -> LocalizedStringKey? {
        if readout.appleRenderer { return "Sound effects don’t apply to the Dolby Atmos song playing now." }
        if readout.processingBypass != nil { return "Sound effects are off while output is bit-perfect." }
        if controller.soundMode != "ENHANCED" { return "The equalizer and spatial effect need the Enhanced sound mode." }
        return nil
    }
}

/// What YouTube Music is asked for: one question, stored as a codec and a switch.
enum YouTubeAudio: CaseIterable {
    case automatic, opus, aac, premium

    static func current(codec: String, premium: Bool, signedIn: Bool) -> YouTubeAudio {
        // The same rule the stream itself is chosen by.
        if premium, signedIn, codec != "AAC" { return .premium }
        switch codec {
        case "OPUS": return .opus
        case "AAC": return .aac
        default: return .automatic
        }
    }

    var codec: String {
        switch self {
        case .automatic: return "AUTO"
        case .opus, .premium: return "OPUS"
        case .aac: return "AAC"
        }
    }

    var name: String {
        switch self {
        case .automatic: return String(localized: "Automatic")
        case .opus: return "Opus"
        case .aac: return "AAC"
        case .premium: return "Premium"
        }
    }

    func detail(signedIn: Bool) -> LocalizedStringKey {
        switch self {
        case .automatic: return "The best sound your connection allows"
        case .opus: return "Always Opus, the format YouTube Music prefers"
        case .aac: return "Always AAC, for speakers and headphones that play it best"
        case .premium:
            return signedIn ? "256 kbps Opus, with a YouTube Premium membership"
                : "Sign in to an account with YouTube Premium to use this"
        }
    }
}

struct YouTubeAudioPage: View {
    @Environment(AuthController.self) private var auth
    @Binding var codec: String
    @Binding var premium: Bool
    /// A connection held to Low or Medium has no room for Premium's bitrate.
    let capped: Bool

    var body: some View {
        let current = YouTubeAudio.current(codec: codec, premium: premium, signedIn: auth.signedIn)
        Form {
            Section {
                ForEach(YouTubeAudio.allCases, id: \.self) { choice in
                    let locked = choice == .premium && !auth.signedIn
                    SettingsChoice(
                        title: LocalizedStringKey(choice.name), detail: choice.detail(signedIn: auth.signedIn),
                        selected: current == choice
                    ) {
                        codec = choice.codec
                        premium = choice == .premium
                    }
                    .disabled(locked)
                    .opacity(locked ? 0.5 : 1)
                }
            } footer: {
                if current == .premium, capped {
                    Text("Premium needs streaming quality set to High or Highest Available.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("YouTube Music")
    }
}

/// The sound modes, each with what it does, and the controls Enhanced adds.
struct SoundModePage: View {
    @Environment(PlaybackController.self) private var controller

    static func name(_ mode: String) -> String {
        switch mode {
        case "ENHANCED": return String(localized: "Enhanced")
        case "DYNAMIC": return String(localized: "Dynamic")
        default: return String(localized: "Transparent")
        }
    }

    private static let modes: [(id: String, title: LocalizedStringKey, detail: LocalizedStringKey)] = [
        ("TRANSPARENT", "Transparent", "The recording as it was made"),
        ("ENHANCED", "Enhanced", "Adds clarity, and allows the equalizer and spatial effect"),
        ("DYNAMIC", "Dynamic", "Louder and fuller, with evened-out peaks"),
    ]

    var body: some View {
        Form {
            Section {
                ForEach(Self.modes, id: \.id) { mode in
                    SettingsChoice(title: mode.title, detail: mode.detail, selected: controller.soundMode == mode.id) {
                        withAnimation { controller.updateSoundMode(mode.id) }
                    }
                }
            }
            if controller.soundMode == "ENHANCED" {
                Section("Clarity") {
                    SettingsPicker("Tuned For", selection: Binding(
                        get: { controller.clarityPreset }, set: { controller.updateClarity(preset: $0) }
                    )) {
                        Text("Reference").tag("REFERENCE")
                        Text("Speakers").tag("SPEAKER")
                        Text("Headphones").tag("HEADPHONE")
                        Text("External DAC").tag("DAC")
                    }
                    SettingsSlider(
                        title: "Amount",
                        valueText: controller.clarityWet == 0 ? String(localized: "Off") : "\(Int((controller.clarityWet * 100).rounded()))%",
                        value: Binding(
                            get: { Double(controller.clarityWet) },
                            set: { controller.updateClarity(wet: .init($0)) }
                        ),
                        range: 0...1, step: 0.05
                    )
                }
            }
            Section {
                Toggle("Match Loudness", isOn: Binding(
                    get: { controller.matchesSoundModeLoudness },
                    set: { controller.matchesSoundModeLoudness = $0 }
                ))
            } footer: {
                Text("Plays every mode equally loud so you can compare them fairly. Turns off when you quit BitChord.")
            }
        }
        .formStyle(.grouped)
        .disabled(controller.settingsAudioReadout.processingBypass != nil)
        .navigationTitle("Sound Mode")
    }
}

struct AudioQualityOption: Identifiable {
    let id: String
    let title: String

    static let stream: [AudioQualityOption] = [
        .init(id: "LOW", title: String(localized: "Low")),
        .init(id: "MEDIUM", title: String(localized: "Medium")),
        .init(id: "HIGH", title: String(localized: "High")),
        .init(id: "LOSSLESS", title: String(localized: "Highest Available")),
    ]

    static let download: [AudioQualityOption] = [
        .init(id: "STANDARD", title: String(localized: "Standard")),
        .init(id: "HIGH", title: String(localized: "High")),
        .init(id: "LOSSLESS", title: String(localized: "Highest Available")),
    ]

    static func label(_ id: String, in options: [AudioQualityOption]) -> String {
        options.first { $0.id == id }?.title ?? id.capitalized
    }

    static func choices(_ options: [AudioQualityOption]) -> some View {
        ForEach(options) { Text($0.title).tag($0.id) }
    }
}

@MainActor extension PlaybackController {
    var settingsAudioReadout: AudioSettingsReadout {
        let loaded = current != nil && current?.id == engineLoadedId
        let device = outputDevice
        return AudioSettingsReadout(loaded: loaded, appleRenderer: dolbyRenderer != nil,
            outputStarted: device.started, sourceRate: loaded ? nerd?.sampleRate ?? 0 : 0,
            outputRate: device.sampleRate, outputFormat: device.sampleFormat,
            bitPerfectActive: device.bitPerfectActive, bitPerfectReason: device.bitPerfectReason,
            activeStages: loaded ? nerd?.activeStages ?? [] : [])
    }
}
