import SwiftUI
import BitChordShared
import AVKit
import AVFoundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Animated Audio Pipeline

/// The live signal path, decoder to output, drawn as an animated vertical
/// signal chain. Active stages glow in the accent colour and are joined by
/// flowing pulse connectors while audio plays; bypassed stages dim with a
/// crisp "Bypassed" pill. Under Reduce Motion, or while paused, the
/// connectors hold still — a paused engine must not show motion it does not
/// have.
struct AudioPipelineSheet: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showDiagnostics = false

    /// When pushed inside `OutputDeviceSheet`'s NavigationStack, the binding
    /// lets the pipeline expand the hosting sheet to `.large` on appear (iOS only).
    var selectedDetent: Binding<PresentationDetent>? = nil

    private var isAnimating: Bool {
        controller.isPlaying && !reduceMotion
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Live signal path, decoder to output")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.bottom, 18)

                // Source → Decoder
                pipelineStage(
                    icon: "doc.text",
                    title: "Source",
                    isActive: true,
                    badges: sourceBadges,
                    railActive: true
                ) {
                    row("Requested Quality", claimedQuality)
                    row("Measured Stream", measuredStream)
                    row("Source", sourceName)
                    if let id = controller.current?.id, let note = controller.sourceDecisionNotes[id] {
                        row("Source decision", note)
                    }
                }

                // Decoder
                pipelineStage(
                    icon: "waveform",
                    title: "Decoder",
                    isActive: true,
                    badges: decoderBadges,
                    railActive: true
                ) {
                    row("Decoder", decoderName)
                    row("Format", codec)
                    row("Bit Depth", bitDepth)
                    row("Sample Rate", sourceRate)
                    // DSD's bit depth and sample rate above are the decimator's
                    // output (1-bit, 176.4 kHz float); this row names the source.
                    if let dsd = dsdLabel {
                        row("DSD Source", dsd)
                    }
                }

                // Resampler (conditional — only shown when actually resampling)
                if isResampling {
                    pipelineStage(
                        icon: "arrow.up.arrow.down",
                        title: "Resampler",
                        isActive: true,
                        badges: resamplerBadges,
                        railActive: true
                    ) {
                        row("I/O Rate", ioRate)
                        row("Type", resamplerType)
                        row("Quality", resamplerQuality)
                    }
                }

                // DSP / Processing — the stage with sub-components
                dspStage()

                // Output Route
                pipelineStage(
                    icon: AudioRouteState.shared.routeSymbol,
                    title: "Output Route",
                    isActive: nativeOutputReady || isAppleRenderer,
                    badges: outputBadges,
                    railActive: false
                ) {
                    if isAppleRenderer {
                        row("Renderer", String(localized: "Apple AVFoundation (system)"))
                        row("Format", nerd?.codec ?? "—")
                        row("Sample Rate", (nerd?.sampleRate ?? 0) > 0 ? "\(nerd!.sampleRate) Hz" : "—")
                        row("Channels", (nerd?.channels ?? 0) > 0 ? "\(nerd!.channels)" : "—")
                        row("Bit-perfect", bitPerfectStatus)
                        row("Sample Path", samplePathVerdict)
                    } else {
                        row("Device", deviceName)
                        row("Sample Rate", deviceRate)
                        row("Channels", deviceChannels)
                        row("Format", pcmFormat)
                        row("Bit-perfect", bitPerfectStatus)
                        #if os(macOS)
                        if controller.dacVolumeActive {
                            row("Volume", String(localized: "\(String(format: "%.1f dB", controller.dacVolumeDb)) (DAC hardware)"))
                        }
                        #endif
                        row("Sample Path", samplePathVerdict)
                    }
                }

                // Automix / Transition — final stage, no rail below
                pipelineStage(
                    icon: "shuffle",
                    title: "Automix",
                    isActive: controller.automixEnabled,
                    badges: automixBadges,
                    showsRail: false
                ) {
                    row("Next Transition", controller.analysisTier ?? "—")
                    row("Why", controller.transitionReason ?? "—")
                    row("Analysis", controller.analysisSources ?? "—")
                    row("Analysis Budget", controller.analysisBudgetSummary)
                }

                // Floating diagnostics button
                Button { showDiagnostics = true } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.path.ecg")
                            .scaledFont(size: 13, weight: .medium)
                        Text("Playback Diagnostics")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .scaledFont(size: 11, weight: .semibold)
                            .foregroundStyle(.white.opacity(0.3))
                    }
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .padding(.top, 24)

                note(String(localized: "Values are read from the engine as it runs. “—” is a figure the system does not report, not one this app chose to hide."))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .background(Color.black.opacity(0.4))
        .navigationTitle("Audio Pipeline")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            withAnimation { selectedDetent?.wrappedValue = .large }
        }
        #endif
        .sheet(isPresented: $showDiagnostics) {
            PlaybackDiagnosticsSheet()
                .environment(controller)
                #if os(iOS)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
                #endif
        }
        .modifier(ReadsLiveStats())
    }

    // MARK: - Stage building blocks

    /// One stage in the signal chain. A fixed 40pt leading column holds the
    /// 34pt icon disc at the top and — for every stage except the last — a
    /// continuous vertical rail drawn from directly below the disc down
    /// through the full height of the stage content to the top edge of the
    /// next stage's disc, with zero gap. Every disc and rail shares the same
    /// center-X (20pt), so the whole pipeline reads as one unbroken vertical
    /// bus from Source to Automix.
    private func pipelineStage<Content: View>(
        icon: String,
        title: LocalizedStringKey,
        isActive: Bool,
        badges: [StageBadge],
        showsRail: Bool = true,
        railActive: Bool = true,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            // Leading column: fixed 40pt, disc centered at x=20.
            ZStack {
                Circle()
                    .fill(isActive ? Theme.accent.opacity(0.22) : .white.opacity(0.08))
                    .frame(width: 34, height: 34)
                if isActive {
                    Circle()
                        .stroke(Theme.accent.opacity(0.5), lineWidth: 1.5)
                        .frame(width: 34, height: 34)
                }
                Image(systemName: icon)
                    .scaledFont(size: 16, weight: .semibold)
                    .foregroundStyle(isActive ? Theme.accent : .white.opacity(0.35))
            }
            .frame(width: 40, height: 34)
            .animation(Motion.once(reduceMotion, duration: 0.3), value: isActive)

            // Content column: title, badges, detail rows. Bottom padding
            // lives here (inside the HStack) so the rail overlay spans it.
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(isActive ? .white : .white.opacity(0.4))

                    Spacer()

                    if !isActive {
                        Text("Bypassed")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.4))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.white.opacity(0.08), in: Capsule())
                    }
                }

                if !badges.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(badges) { badge in
                                stageBadge(badge)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 0) {
                    content()
                }
                .opacity(isActive ? 1 : 0.45)
                .animation(Motion.once(reduceMotion, duration: 0.3), value: isActive)
            }
            .padding(.bottom, showsRail ? 20 : 4)
        }
        .overlay {
            // Rail: from directly below the disc (y=34) to the bottom of this
            // stage row, which — with VStack spacing: 0 — is exactly the top
            // edge of the next stage's disc. Zero gap.
            if showsRail {
                GeometryReader { geo in
                    stageRail(isActive: railActive)
                        .frame(width: 40, height: max(0, geo.size.height - 34))
                        .offset(y: 34)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    /// A crisp technical badge — codec, sample rate, bit depth, gain, etc.
    private func stageBadge(_ badge: StageBadge) -> some View {
        HStack(spacing: 4) {
            if let icon = badge.icon {
                Image(systemName: icon)
                    .scaledFont(size: 9, weight: .semibold)
            }
            Text(badge.label)
                .font(.caption2.monospacedDigit().weight(.medium))
        }
        .foregroundStyle(badge.tinted ? Theme.accent : .white.opacity(0.6))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            badge.tinted ? Theme.accent.opacity(0.15) : .white.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(badge.tinted ? Theme.accent.opacity(0.3) : .white.opacity(0.1), lineWidth: 0.5)
        )
    }

    /// The vertical rail segment below a stage's icon disc. Drawn along the
    /// leading column's center-X (20pt of the 40pt column) from y=0 to the
    /// full height of the connector, so it meets the next stage's disc with
    /// zero gap. When audio is playing and Reduce Motion is off, pulse dots
    /// flow down the line; otherwise it holds as a static hairline — a paused
    /// engine shows no motion.
    private func stageRail(isActive: Bool) -> some View {
        TimelineView(.animation(minimumInterval: 0.03, paused: !isAnimating || !isActive)) { context in
            Canvas { graphics, size in
                let lineX = size.width / 2

                // The base hairline, full height.
                var basePath = Path()
                basePath.move(to: CGPoint(x: lineX, y: 0))
                basePath.addLine(to: CGPoint(x: lineX, y: size.height))
                graphics.stroke(
                    basePath,
                    with: .color(isActive ? Theme.accent.opacity(0.3) : .white.opacity(0.1)),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
                )

                guard isAnimating, isActive else { return }

                // Flowing pulse dots along the same center-X.
                let flowOffset = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2
                for i in 0..<3 {
                    let progress = (flowOffset + Double(i) / 3.0).truncatingRemainder(dividingBy: 1.0)
                    let y = size.height * CGFloat(progress)
                    let fade = sin(progress * .pi)
                    var dotPath = Path()
                    dotPath.addArc(
                        center: CGPoint(x: lineX, y: y),
                        radius: 3,
                        startAngle: .zero,
                        endAngle: .radians(.pi * 2),
                        clockwise: false
                    )
                    graphics.fill(
                        dotPath,
                        with: .color(Theme.accent.opacity(0.8 * fade))
                    )
                }
            }
        }
    }

    /// The DSP stage with its sub-components (EQ, Loudness, Spatial, Automix),
    /// each shown as an active or bypassed sub-row.
    @ViewBuilder private func dspStage() -> some View {
        // Under Apple's renderer every native DSP stage is structurally
        // bypassed — the renderer owns decoding through output. Show the
        // stage as bypassed with an explicit reason rather than listing
        // native stages that cannot run.
        if isAppleRenderer {
            pipelineStage(
                icon: "slider.horizontal.3",
                title: "DSP / Processing",
                isActive: false,
                badges: [],
                railActive: false
            ) {
                row("Status", String(localized: "Bypassed · Apple's renderer owns the full decode-to-output path"))
            }
        } else {
            nativeDSPStage()
        }
    }

    private func nativeDSPStage() -> some View {
        let eqOn = equalizerEnabled
        let loudnessOn = nerd?.activeStages.contains("Normalization") == true
        let spatialOn = spatial && AudioRouteState.shared.permitsCustomSpatial
        let compressorOn = (nerd?.protectionInterventions ?? 0) > 0 || nerd?.activeStages.contains(where: { $0.contains("Compressor") || $0.contains("Protection") }) == true
        let anyActive = eqOn || loudnessOn || spatialOn || compressorOn

        return pipelineStage(
            icon: "slider.horizontal.3",
            title: "DSP / Processing",
            isActive: anyActive,
            badges: dspBadges,
            railActive: anyActive
        ) {
            dspSubRow("EQ", isOn: eqOn, detail: eqPreset)
            dspSubRow("Loudness", isOn: loudnessOn, detail: loudness)
            dspSubRow("Dynamic Compressor", isOn: compressorOn, detail: compressorOn ? String(localized: "Active") : String(localized: "Off"))
            dspSubRow("Spatial / Clarity", isOn: spatialOn, detail: spatialOn ? String(localized: "On") : AudioRouteState.shared.spatialDescription)
            row("PCM Format", pcmFormat)
            row("Output API", "CoreAudio")
        }
    }

    /// One sub-component row inside the DSP stage, with an accent-tinted dot
    /// when active and a dimmed "Off" pill when bypassed.
    private func dspSubRow(_ label: LocalizedStringKey, isOn: Bool, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(isOn ? Theme.accent : .white.opacity(0.2))
                .frame(width: 6, height: 6)
            Text(label)
                .font(.callout)
                .foregroundStyle(isOn ? .white.opacity(0.85) : .white.opacity(0.4))
            Spacer(minLength: 12)
            if isOn {
                Text(detail)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(Theme.accent)
            } else {
                Text("Off")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.35))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.06), in: Capsule())
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: - Badge models

    private struct StageBadge: Identifiable {
        let id = UUID()
        let label: String
        let icon: String?
        let tinted: Bool

        init(_ label: String, icon: String? = nil, tinted: Bool = false) {
            self.label = label
            self.icon = icon
            self.tinted = tinted
        }
    }

    private var sourceBadges: [StageBadge] {
        var badges: [StageBadge] = []
        if codec != "—" { badges.append(StageBadge(codec, tinted: true)) }
        if sourceRate != "—" { badges.append(StageBadge(sourceRate)) }
        if bitDepth != "—" { badges.append(StageBadge(bitDepth)) }
        if channels != "—" { badges.append(StageBadge(channels)) }
        if bitrate != "—" { badges.append(StageBadge(bitrate)) }
        return badges
    }

    private var decoderBadges: [StageBadge] {
        var badges: [StageBadge] = []
        if decoderName != "—" { badges.append(StageBadge(decoderName, icon: "cpu", tinted: true)) }
        if let dsd = dsdLabel {
            badges.append(StageBadge(dsd, tinted: true))
        } else if codec != "—" {
            badges.append(StageBadge(codec))
        }
        return badges
    }

    private var resamplerBadges: [StageBadge] {
        [StageBadge(ioRate, icon: "arrow.up.arrow.down", tinted: true)]
    }

    private var dspBadges: [StageBadge] {
        var badges: [StageBadge] = []
        if equalizerEnabled { badges.append(StageBadge("EQ", tinted: true)) }
        if nerd?.activeStages.contains("Normalization") == true {
            if let gain = nerd?.loudnessGainDb {
                badges.append(StageBadge(String(format: "%+.1f dB", gain), tinted: true))
            } else {
                badges.append(StageBadge(String(localized: "Loudness"), tinted: true))
            }
        }
        if spatial && AudioRouteState.shared.permitsCustomSpatial {
            badges.append(StageBadge(String(localized: "Spatial"), tinted: true))
        }
        if pcmFormat != "—" { badges.append(StageBadge(pcmFormat)) }
        return badges
    }

    private var outputBadges: [StageBadge] {
        var badges: [StageBadge] = []
        if isAppleRenderer {
            badges.append(StageBadge(String(localized: "Apple renderer"), icon: "sparkles", tinted: true))
            if let codec = nerd?.codec, !codec.isEmpty { badges.append(StageBadge(codec)) }
            return badges
        }
        if deviceRate != "—" { badges.append(StageBadge(deviceRate, tinted: true)) }
        if deviceChannels != "—" { badges.append(StageBadge("\(deviceChannels) ch")) }
        if pcmFormat != "—" { badges.append(StageBadge(pcmFormat)) }
        if device.bitPerfectActive { badges.append(StageBadge(String(localized: "Bit-perfect"), icon: "checkmark.seal.fill", tinted: true)) }
        return badges
    }

    private var automixBadges: [StageBadge] {
        var badges: [StageBadge] = []
        if controller.automixEnabled {
            badges.append(StageBadge("AutoMix", tinted: true))
            if let tier = controller.analysisTier, !tier.isEmpty {
                badges.append(StageBadge(tier))
            }
        }
        return badges
    }

    // MARK: - Helpers

    private var isResampling: Bool {
        // Under Apple's renderer the native engine's output device is not the
        // one playing, so comparing source rate against it is meaningless.
        if isAppleRenderer { return false }
        let src = nerd?.sampleRate ?? 0
        let out = device.sampleRate
        return src > 0 && out > 0 && src != out
    }

    private var dspHasActiveComponent: Bool {
        equalizerEnabled
            || nerd?.activeStages.contains("Normalization") == true
            || (spatial && AudioRouteState.shared.permitsCustomSpatial)
    }

    private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.white.opacity(0.55))
            Spacer(minLength: 12)
            Text(value)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.white.opacity(0.9))
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 3)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.white.opacity(0.45))
            .padding(.top, 18)
    }

    // MARK: - The figures

    /// Nerd stats are shown for both the native engine and Apple's Dolby
    /// renderer. The renderer's own stats carry an explicit "native DSP and
    /// bit-perfect output bypassed" stage so the pipeline never implies the
    /// native DAC path is active when it is not.
    private var nerd: NerdStatsRec? { controller.settingsAudioReadout.loaded ? controller.nerd : nil }
    private var device: OutputDeviceRec { controller.outputDevice }
    /// Whether Apple's Dolby renderer currently owns the audio path.
    private var isAppleRenderer: Bool { controller.dolbyRenderer != nil }

    private var sourceName: String {
        controller.playbackSourceName ?? "—"
    }

    private var codec: String { nerd?.codec.isEmpty == false ? nerd!.codec : "—" }
    private var bitDepth: String { (nerd?.bitDepth ?? 0) > 0 ? "\(nerd!.bitDepth)-bit" : "—" }
    private var bitrate: String { (nerd?.kbps ?? 0) > 0 ? "\(nerd!.kbps) kbps" : "—" }
    private var sourceRate: String { (nerd?.sampleRate ?? 0) > 0 ? "\(nerd!.sampleRate) Hz" : "—" }
    private var claimedQuality: String {
        let metered = NetworkQuality.shared.metered
        let quality = AppSettings.shared.effectiveAudioQuality(metered: metered).name
        let name = AudioQualityOption.label(quality, in: AudioQualityOption.stream)
        return metered
            ? String(localized: "\(name) requested on mobile data")
            : String(localized: "\(name) requested on Wi-Fi")
    }
    private var measuredStream: String {
        let values = [codec, bitrate, sourceRate, bitDepth].filter { $0 != "—" }
        return values.isEmpty ? "—" : values.joined(separator: " · ")
    }
    private var channels: String {
        let n = nerd?.channels ?? 0
        guard n > 0 else { return "—" }
        return n > 2 ? String(localized: "\(n) (Surround)") : "\(n)"
    }

    private var decoderName: String { nerd?.decoderImplementation.isEmpty == false ? nerd!.decoderImplementation : "—" }

    /// The DSD source format badge ("DSD64 · DSF") when the playing track is
    /// DSD; the container is sniffed from the local file's own magic.
    private var dsdLabel: String? {
        guard let nerd else { return nil }
        return DsdTrackFormat.label(codec: nerd.codec, sourcePath: controller.current?.source)
    }

    private var deviceRate: String {
        nativeOutputReady && device.sampleRate > 0 ? "\(device.sampleRate) Hz" : "—"
    }
    private var deviceChannels: String {
        nativeOutputReady && device.channels > 0 ? "\(device.channels)" : "—"
    }
    private var deviceName: String {
        nativeOutputReady && !device.name.isEmpty ? device.name : String(localized: "Not open yet")
    }

    private var ioRate: String {
        let src = nerd?.sampleRate ?? 0
        let out = device.sampleRate
        guard src > 0, out > 0 else { return "—" }
        return src == out ? String(localized: "\(out) Hz (no conversion)") : "\(src) → \(out) Hz"
    }

    private var resamplerType: String {
        let src = nerd?.sampleRate ?? 0
        guard src > 0, device.sampleRate > 0 else { return "—" }
        return src == device.sampleRate ? String(localized: "Bypassed") : "libsoxr HQ"
    }

    private var resamplerQuality: String {
        let src = nerd?.sampleRate ?? 0
        guard src > 0, device.sampleRate > 0 else { return "—" }
        return src == device.sampleRate ? String(localized: "Not applicable") : String(localized: "Band-limited")
    }

    /// Whether the output stage has live figures to show. Under Apple's
    /// renderer the native engine's output device is not the one playing, so
    /// device rows are hidden and the renderer's own status is shown instead.
    private var nativeOutputReady: Bool {
        controller.settingsAudioReadout.loaded && !isAppleRenderer && device.started
    }
    private var pcmFormat: String {
        guard nativeOutputReady else { return "—" }
        return AudioSettingsReadout.pcmLabel(device.sampleFormat)
    }

    private var bitPerfectStatus: String {
        // When Apple's renderer owns the path, the native bit-perfect output
        // is not merely inactive — it is structurally bypassed. Say so
        // directly rather than letting the generic status imply the native
        // DAC path was considered and declined.
        if isAppleRenderer {
            return String(localized: "Bypassed · Apple's renderer owns the output path; native bit-perfect output does not apply.")
        }
        return controller.settingsAudioReadout.bitPerfectStatus(requested: controller.bitPerfectOutput)
    }

    private var loudness: String {
        guard nerd?.activeStages.contains("Normalization") == true else { return String(localized: "Off / no figure") }
        guard let gain = nerd?.loudnessGainDb else { return String(localized: "No figure") }
        if gain == 0 { return String(localized: "Unity (0 dB)") }
        return String(format: "%+.1f dB", gain)
    }

    private var equalizerEnabled: Bool {
        nerd?.activeStages.contains("Manual EQ / tone") == true
    }
    private var spatial: Bool {
        nerd?.activeStages.contains("Spatial / head tracking") == true
    }
    private var eqPreset: String {
        guard equalizerEnabled else { return "Off" }
        let preset = PlatformSettings.shared.getString(key: "equalizer_preset", default: "")
        return preset.isEmpty ? String(localized: "Custom") : preset
    }

    private var samplePathVerdict: String {
        if isAppleRenderer {
            // Apple's renderer decodes and outputs through its own pipeline.
            // No claim about bit-perfect or DAC-direct output can be made —
            // the system mixer and any system processing are in the path.
            if controller.dolbyRenderer?.isAC4Source == true {
                return String(localized: "AC-4 source · no Apple decoder exists; this track cannot play through this renderer")
            }
            return String(localized: "Apple system renderer · native bit-perfect and DSP are bypassed; system mixing applies")
        }
        guard nativeOutputReady else { return "—" }
        if device.bitPerfectActive {
            return String(localized: "Yes (exclusive integer PCM; engine DSP and system mixing bypassed)")
        }
        if PlatformSettings.shared.getBoolean(key: "bit_perfect_output", default: false) {
            return String(localized: "No (\(device.bitPerfectReason))")
        }
        let src = nerd?.sampleRate ?? 0
        let resampling = src > 0 && device.sampleRate > 0 && src != device.sampleRate
        if nerd?.activeStages.isEmpty == false { let stages = nerd!.activeStages.joined(separator: ", "); return String(localized: "Processing active: \(stages)") }
        if (nerd?.protectionInterventions ?? 0) > 0 { return String(localized: "Overload protection intervened") }
        if let gain = nerd?.loudnessGainDb, gain != 0 { return String(localized: "No (loudness correction active)") }
        if device.sampleFormat == "PCM_16" { return String(localized: "No (16-bit quantization at the output)") }
        if resampling { return String(localized: "No (resampling \(src) → \(device.sampleRate) Hz)") }
        return String(localized: "No conversion in engine; CoreAudio path unverified")
    }
}

// MARK: - Playback Diagnostics Sheet

/// The diagnostics detail, moved out of the main output sheet and out of the
/// pipeline stage list. Presented as a medium-detent floating sheet from the
/// bottom of [AudioPipelineSheet].
struct PlaybackDiagnosticsSheet: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.dismiss) private var dismiss
    @State private var captureRunning = false
    @State private var captureMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        diagnosticsSection
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .navigationTitle("Playback Diagnostics")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 380)
        #endif
        .modifier(ReadsLiveStats())
    }

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            diagnosticRow("Buffered", String(localized: "\(Int(controller.outputHealth.bufferedFrames)) frames"))
            diagnosticRow("Silent callbacks", "\(controller.outputHealth.callbackUnderruns)")
            diagnosticRow("Output rebuilds", "\(controller.outputHealth.outputRebuilds)")
            diagnosticRow("Device xruns", "\(controller.outputHealth.outputXruns)")
            diagnosticRow("Output peak", String(format: "%.4f", controller.outputHealth.outputPeak))
            diagnosticRow("Upgrade correlation", upgradeCorrelation)
            diagnosticRow("Active Processing", nerd?.activeStages.joined(separator: " · ") ?? "—")
            diagnosticRow("Converter Delay", String(format: "%.1f frames", nerd?.converterDelayFrames ?? 0))
            diagnosticRow("Protection Reduction", String(format: "%.2f dB", nerd?.protectionReductionDb ?? 0))
            diagnosticRow("Protection Interventions", "\(nerd?.protectionInterventions ?? 0)")
            diagnosticRow("Decoded Layout", nerd?.decodedLayout ?? "—")
            diagnosticRow("Loudness Source", nerd?.loudnessOrigin ?? "—")
            diagnosticRow("Queue Target", "\(nerd?.queuedTargetMs ?? 0) ms")
            diagnosticRow("Engine Build", nerd?.buildRevision ?? "—")

            Button(captureRunning ? "Capturing 30 seconds…" : "Capture 30 seconds") {
                capturePlayback()
            }
            .disabled(captureRunning || controller.current == nil)
            .padding(.top, 16)
            if let captureMessage {
                Text(captureMessage)
                    .font(.caption)
                    .textSelection(.enabled)
                    .padding(.top, 8)
            }

            Text("Compare counter changes while a track plays. The output callback also runs with an empty queue, so idle silent callbacks are expected.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 16)
        }
    }

    private func diagnosticRow(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.callout.monospacedDigit())
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 4)
    }

    private var nerd: NerdStatsRec? { controller.settingsAudioReadout.loaded && controller.dolbyRenderer == nil ? controller.nerd : nil }

    private var upgradeCorrelation: String {
        guard let rho = nerd?.swapCorrelation else { return "—" }
        let deviationDb = 10 * log10((1 + rho) / 2)
        return String(format: "ρ=%.3f (%.2f dB from flat)", rho, deviationDb)
    }

    private func capturePlayback() {
        let engine = controller.engine
        let identity = controller.current?.source ?? "unknown"
        let recording = controller.current?.id ?? "unknown"
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AudioDiagnostics", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        captureRunning = true
        captureMessage = nil
        Task {
            do {
                try engine.startDiagnosticCapture(directory: directory.path, seconds: 30)
                try await Task.sleep(for: .seconds(30))
                try await Task.detached(priority: .utility) { try engine.finishDiagnosticCapture() }.value
                let details: [String: String] = ["recording_identity": recording, "selected_source": identity]
                let data = try JSONEncoder().encode(details)
                try data.write(to: directory.appendingPathComponent("recording.json"), options: .atomic)
                captureMessage = String(localized: "Saved capture: \(directory.path)")
            } catch {
                captureMessage = String(localized: "Capture failed: \(error.localizedDescription)")
            }
            captureRunning = false
        }
    }
}

// MARK: - Audio Output Row (summary)

/// The summary row that opens the output sheet. "Float32 · 48 kHz", or the
/// device name once there is one.
struct AudioOutputRow: View {
    @Environment(PlaybackController.self) private var controller
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 13) {
                Image(systemName: "slider.horizontal.3")
                    .scaledFont(size: 16, weight: .medium)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 40, height: 40)
                    .background(.white.opacity(0.08), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Audio Pipeline")
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.forward")
                    .scaledFont(size: 13, weight: .semibold)
                    .foregroundStyle(.white.opacity(0.35))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var summary: String {
        let device = controller.outputDevice
        guard controller.settingsAudioReadout.loaded else { return String(localized: "Not open for the selected track") }
        if controller.dolbyRenderer != nil { return String(localized: "Apple Dolby renderer") }
        guard device.started else { return String(localized: "Nothing open yet") }
        var parts: [String] = [AudioSettingsReadout.pcmLabel(device.sampleFormat)]
        if device.sampleRate > 0 {
            let khz = Double(device.sampleRate) / 1000
            parts.append(String(format: khz == khz.rounded() ? "%.0f kHz" : "%.1f kHz", khz))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Output Device Sheet (root of the NavigationStack)

/// Current outputs, AirPlay, app volume, then a NavigationLink that pushes the
/// live pipeline inside the same sheet — no nested second modal.
struct OutputDeviceSheet: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(\.dismiss) private var dismiss
    @State private var routeRevision = 0

    /// Optional binding to the hosting sheet's selected detent. On iOS, pushing
    /// into `AudioPipelineSheet` expands the sheet to `.large` and popping back
    /// restores `.medium`. Callers without a binding still compile. Ignored on macOS.
    var selectedDetent: Binding<PresentationDetent>? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        ForEach(routeRows) { route in
                            HStack(spacing: 12) {
                                Image(systemName: route.symbol)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(route.name)
                                    if !route.kind.isEmpty {
                                        Text(route.kind)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                                    .accessibilityLabel(Text(LocalizedStringResource("Playing (music)", defaultValue: "Playing")))
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    AirPlayOutputRow()
                } header: {
                    Text("Audio Output")
                }
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: controller.sliderVolume == 0 ? "speaker.slash.fill" : "speaker.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                        Slider(value: Binding(
                            get: { controller.sliderVolume },
                            set: { controller.sliderVolume = $0 }
                        ), in: 0...1)
                        .disabled(controller.volumeSliderDisabled)
                        .accessibilityLabel("Volume")
                        .accessibilityHint(controller.volumeSliderDisabledReason.map { Text($0) } ?? Text(""))
                        .help(controller.volumeSliderDisabledReason ?? "")
                        #if os(macOS)
                        if controller.dacVolumeActive {
                            Text(String(format: "%.1f dB", controller.dacVolumeDb))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 62, alignment: .trailing)
                        } else {
                            Text("\(Int(controller.sliderVolume * 100))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 42, alignment: .trailing)
                        }
                        #else
                        Text("\(Int(controller.sliderVolume * 100))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 42, alignment: .trailing)
                        #endif
                    }
                    #if os(macOS)
                    if controller.dacVolumeActive && !controller.dacVolumeHasControl {
                        Text(controller.volumeSliderDisabledReason ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    #endif
                } header: {
                    Text("Volume")
                }
                Section {
                    NavigationLink {
                        AudioPipelineSheet(selectedDetent: selectedDetent)
                            .environment(controller)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "slider.horizontal.3")
                                .foregroundStyle(.secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Audio Pipeline")
                                    .foregroundStyle(.primary)
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    Text(pipelineSummary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Audio Output")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                // Restore the compact detent when returning from the pipeline.
                withAnimation { selectedDetent?.wrappedValue = .medium }
            }
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 380)
        #endif
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            routeRevision &+= 1
            AudioRouteState.shared.refresh()
        }
        #endif
    }

    private var device: OutputDeviceRec { controller.outputDevice }

    private var routeRows: [OutputRouteRowModel] {
        _ = routeRevision
        #if os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if outputs.isEmpty {
            let route = AudioRouteState.shared
            return [OutputRouteRowModel(name: route.name, kind: route.kind, symbol: route.routeSymbol)]
        }
        return outputs.map { output in
            OutputRouteRowModel(
                name: outputDisplayName(output),
                kind: outputLabel(output.portType),
                symbol: output.uid == outputs.first?.uid ? AudioRouteState.shared.routeSymbol : outputSymbol(output.portType, portName: output.portName)
            )
        }
        #else
        let route = MacAudioRoutes.current()
        let displayName = route.kind == "Built-in" ? String(localized: "Mac Speaker") : route.name
        return [OutputRouteRowModel(name: displayName, kind: route.kind, symbol: AudioRouteState.shared.routeSymbol)]
        #endif
    }

    private var pipelineSummary: String {
        guard controller.settingsAudioReadout.loaded else { return String(localized: "Not open for the selected track") }
        if controller.dolbyRenderer != nil { return String(localized: "Apple Dolby renderer") }
        guard device.started else { return "—" }
        var parts = [AudioSettingsReadout.pcmLabel(device.sampleFormat)]
        if device.sampleRate > 0 { parts.append("\(device.sampleRate) Hz") }
        return parts.joined(separator: " · ")
    }

    #if os(iOS)
    private func outputLabel(_ type: AVAudioSession.Port) -> String {
        switch type {
        case .builtInSpeaker:
            UIDevice.current.userInterfaceIdiom == .pad
                ? String(localized: "iPad Speaker")
                : String(localized: "iPhone Speaker")
        case .headphones, .headsetMic, .lineOut: String(localized: "Headphones")
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: String(localized: "Bluetooth")
        case .airPlay: String(localized: "AirPlay")
        case .usbAudio: String(localized: "USB Audio")
        case .HDMI: String(localized: "HDMI")
        case .carAudio: String(localized: "CarPlay")
        case .builtInReceiver: String(localized: "Receiver")
        default: String(localized: "Output")
        }
    }

    /// The human-readable name for a route row. Built-in speakers get a
    /// device-specific name ("iPhone Speaker", "iPad Speaker"); everything
    /// else uses the system-reported port name.
    private func outputDisplayName(_ output: AVAudioSessionPortDescription) -> String {
        if output.portType == .builtInSpeaker {
            return UIDevice.current.userInterfaceIdiom == .pad
                ? String(localized: "iPad Speaker")
                : String(localized: "iPhone Speaker")
        }
        return output.portName
    }

    private func outputSymbol(_ type: AVAudioSession.Port, portName: String) -> String {
        // Prefer the shared route-symbol logic so the pill and this list agree.
        let lowered = portName.lowercased()
        if lowered.contains("airpods pro") { return "airpodspro" }
        if lowered.contains("airpods max") { return "airpodsmax" }
        if lowered.contains("airpods") { return "airpods" }
        if lowered.contains("beats") { return "beats.headphones" }
        if lowered.contains("homepod") { return "homepod.fill" }
        return switch type {
        case .builtInSpeaker:
            UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        case .builtInReceiver: "phone"
        case .headphones, .headsetMic, .lineOut: "headphones"
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: "headphones"
        case .airPlay: "airplayaudio"
        case .usbAudio, .HDMI: "hifispeaker.fill"
        case .carAudio: "car.fill"
        default: "hifispeaker"
        }
    }
    #endif
}

private struct OutputRouteRowModel: Identifiable {
    let name: String
    let kind: String
    let symbol: String
    var id: String { "\(kind):\(name)" }
}

private struct AirPlayOutputRow: View {
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "airplayaudio")
                .foregroundStyle(.secondary)
                .frame(width: 24)
            Text("AirPlay")
            Spacer()
            SystemRoutePickerView()
                .frame(width: 44, height: 36)
            .accessibilityLabel("AirPlay")
        }
        .accessibilityElement(children: .contain)
    }
}

#if os(iOS)
private struct SystemRoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.activeTintColor = Theme.accentPlatformColor
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

#else
private struct SystemRoutePickerView: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView {
        AVRoutePickerView()
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {}
}
#endif

/// Keeps the engine's figures moving while a view that shows them is open.
private struct ReadsLiveStats: ViewModifier {
    @Environment(PlaybackController.self) private var controller

    func body(content: Content) -> some View {
        content
            .onAppear { controller.liveStatsReaders += 1 }
            .onDisappear { controller.liveStatsReaders = max(0, controller.liveStatsReaders - 1) }
    }
}
