import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// Playback: the Transitions group (Crossfade, Automix and its timing, Skip
// Silence), then the rest of playback.
extension SettingsView {
    func buildPlaybackRows(_ rows: inout SettingsRows) {
        #if os(macOS)
        rows.row("Single-Click to Play", "single click", "double click", "mouse", "song", "select") {
            SettingsToggleLine(
                glyph: .singleClick,
                title: "Single-Click to Play",
                subtitle: "Play songs with a single click",
                isOn: $singleClickToPlay
            )
        }
        #endif

        // MARK: Transitions — crossfade, Automix and silence trimming sit
        // together because they all shape the seam between one track and the
        // next. Crossfade stays adjustable whether or not Automix is on: Automix
        // picks musical timing per track, and this slider is the fallback blend
        // for tracks it has not analyzed, or the manual blend when Automix is off.

        rows.row("Crossfade", "crossfade", "fade", "timing", "transition", "automix", "silence",
                 "blend", "gapless", "cross fade", "fade length", "transition timing") {
            VStack(alignment: .leading, spacing: 6) {
                SettingsSliderRow(glyph: .crossfade, title: "Crossfade",
                    subtitle: crossfadeSubtitle,
                    valueText: crossfade == 0 ? "Off" : "\(crossfade)s",
                    value: Binding(get: { Double(crossfade) }, set: { crossfade = Int($0.rounded()) }),
                    range: 0...12, step: 1)
                    .disabled(controller.settingsAudioReadout.processingBypass != nil)
                if let reason = controller.settingsAudioReadout.processingBypass {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        rows.row("Automix", "automix", "blend", "transition", "beat", "model", "timing", "crossfade",
                 "overheating", "lag", "smart fade", "auto fade") {
            SettingsToggleLine(
                glyph: .automix,
                title: "Automix [Beta]",
                subtitle: automixSubtitle,
                isOn: $automix
            )
        }
        rows.child("Phrase Length", "automix", "phrase", "bars", "adaptive", "8 bars", "16 bars",
                 "transition", "timing") {
            Picker("Phrase Length", selection: Binding(
                get: { controller.automixPhraseBars },
                set: { controller.setAutomixPhraseBars($0) }
            )) {
                Text("Adaptive").tag(0)
                Text("8 bars").tag(8)
                Text("16 bars").tag(16)
            }
            .disabled(!automix)
            .accessibilityHint(automix ? "Choose the phrase length for AutoMix effects" : "Enable Automix to use phrase timing")
            if !automix { Text("Inactive · enable Automix to use phrase timing.").font(.footnote).foregroundStyle(.secondary) }
        }
        rows.child("Smart Sequencing", "sequence", "order", "suggestions", "autoplay", "transition", "shuffle",
                 "automix") {
            SettingsToggleLine(
                glyph: .smartSequence,
                title: "Smart Sequencing",
                subtitle: automix ? "Orders upcoming tracks for smooth transitions" : "Enable Automix to use",
                isOn: $automixSequence
            ).disabled(!automix)
        }
        rows.child("Mix on Skip", "skip", "next", "transition", "echo", "beat", "automix", "crossfade") {
            SettingsToggleLine(
                glyph: .mixOnSkip,
                title: "Mix on Skip",
                subtitle: automix ? "Blends into the next track on skip" : "Enable Automix to use",
                isOn: Binding(
                    get: { controller.automixOnSkipEnabled },
                    set: { controller.setAutomixOnSkipEnabled($0) }
                )
            ).disabled(!automix)
        }
        rows.child("LoopMix", "loopmix", "loop mix", "loop", "instrumental", "beat-matched", "beatmatch",
                 "automix", "transition", "dj") {
            SettingsToggleLine(
                glyph: .loopMix,
                title: "LoopMix",
                subtitle: automix
                    ? "Beat-matched instrumental loop transitions between compatible tracks"
                    : "Enable Automix to use",
                isOn: Binding(
                    get: { controller.automixLoopMixEnabled },
                    set: { controller.setAutomixLoopmixEnabled($0) }
                )
            )
            .disabled(!automix)
            .accessibilityHint(
                automix
                    ? "Allows Automix to transition between compatible tracks by beat-matching their instrumental loops"
                    : "Enable Automix to use LoopMix"
            )
            if !automix { Text("Inactive · enable Automix to use LoopMix.").font(.footnote).foregroundStyle(.secondary) }
        }
        rows.row("Skip Silence", "silence", "skip silence", "silence trimming", "gaps", "trim", "crossfade",
                 "transition", "automix", "dead air") {
            SettingsToggleLine(
                glyph: .skipSilence,
                title: "Skip Silence",
                subtitle: skipSilenceSubtitle,
                isOn: $skipSilence
            )
        }
        rows.row("Trim Leading and Trailing Silence", "silence", "trim", "edges", "gap", "crossfade",
                 "transition", "leading", "trailing") {
            Toggle("Trim Leading and Trailing Silence", isOn: $trimEdges)
                .onChange(of: trimEdges) { _, value in
                    PlatformSettings.shared.putBoolean(key: "trim_edge_silence", value: value)
                    controller.refreshPlaybackRegions()
                }
        }
        rows.row("Skip Non-Music Segments", "non-music", "segments", "skit", "intro", "podcast", "silence") {
            Toggle("Skip Non-Music Segments", isOn: $skipNonMusic)
                .onChange(of: skipNonMusic) { _, value in
                    PlatformSettings.shared.putBoolean(key: "skip_non_music", value: value)
                    controller.refreshPlaybackRegions()
                }
        }
        rows.child("Non-music Segments", "automix", "boundaries", "segments") {
            Text("Non-music segments and audible boundaries are always used by Automix.")
                .font(.caption).foregroundStyle(.secondary)
        }

        // MARK: Rest of playback

        rows.row("Show Music Videos", "video", "music video", "clip", "picture", "avc", "mv") {
            SettingsToggleLine(
                glyph: .video,
                title: "Show Music Videos",
                subtitle: "Shows music videos in the player",
                isOn: $showMusicVideos
            )
        }
        rows.child("Play Music Videos over Cellular", "video", "cellular", "mobile data") {
            SettingsSubToggle(title: "Play Music Videos over Cellular", isOn: $videoOverCellular).disabled(!showMusicVideos)
            if !showMusicVideos { Text("Inactive · Show Music Videos is off.").font(.footnote).foregroundStyle(.secondary) }
        }
        rows.row("Diagnostic Reports", "debug", "log", "report", "diagnostics") {
            PushLink("Diagnostic Reports") { DiagnosticReportsView() }
        }
        rows.row("Playback Speed", "speed", "tempo", "rate", "pitch", "slow", "fast") {
            SettingsSliderRow(
                glyph: .speed,
                title: "Playback Speed",
                subtitle: "Adjusts speed without changing pitch",
                valueText: String(format: "%.2fx", playbackSpeed),
                value: $playbackSpeed,
                range: 0.5...2.0,
                step: 0.05
            )
        }
        rows.row("Best Part", "best part", "skip", "replay", "heatmap", "most replayed", "chorus") {
            SettingsToggleLine(
                glyph: .bestPart,
                title: "Best Part button",
                subtitle: "Skips to the most-replayed part",
                isOn: Binding(
                    get: { bestPartEnabled },
                    set: { bestPartEnabled = $0; controller.setBestPartEnabled($0) }
                )
            )
        }
#if os(iOS)
        rows.row("Play Alongside Other Apps", "mix", "other apps", "background audio", "interrupt") {
            SettingsToggleLine(
                glyph: .musicOnly,
                title: "Play Alongside Other Apps",
                subtitle: "Mixes with other apps' audio",
                isOn: Binding(
                    get: { controller.mixWithOtherAudio },
                    set: { controller.setMixWithOtherAudio($0) }
                )
            )
        }
#endif
        rows.row("Show Stats for Nerds", "nerds", "stats", "codec", "bitrate", "sample rate") {
            SettingsToggleLine(
                glyph: .nerd,
                title: "Show Stats for Nerds",
                subtitle: "Codec, bitrate and sample rate on the player",
                isOn: $nerdStats
            )
        }
        rows.row("Stop Converting Video Songs to Audio", "video", "music video", "convert", "audio") {
            SettingsToggleLine(
                glyph: .videoKeep,
                title: "Stop Converting Video Songs to Audio",
                subtitle: "Keeps video uploads as video",
                isOn: Binding(
                    get: { !convertVideo },
                    set: { convertVideo = !$0 }
                )
            )
        }
        rows.row("Prefer Music Only", "music video", "video", "catalogue", "upload") {
            SettingsToggleLine(
                glyph: .musicOnly,
                title: "Prefer Music Only",
                subtitle: "Prefers catalogue audio over video uploads",
                isOn: $preferMusicOnly
            )
        }
        rows.row("Offline Playback", "offline", "saved audio", "downloaded", "device only", "airplane mode") {
            SettingsToggleLine(
                glyph: .download,
                title: "Offline Playback",
                subtitle: "Plays downloaded tracks only",
                isOn: Binding(
                    get: { OfflinePlaybackPolicy.isEnabled },
                    set: { enabled in
                        OfflinePlaybackPolicy.setEnabled(enabled)
                        if enabled { controller.offlinePlaybackEnabled() }
                    }
                )
            )
        }
    }

    /// What the Crossfade slider says, adaptive to whether Automix is on.
    ///
    /// The slider is never disabled by Automix: the two settings answer
    /// different questions. Automix chooses *when* to blend from each track's
    /// musical timing; Crossfade sets *how long* the blend lasts when Automix
    /// is off, or when a track has not been analyzed and Automix falls back.
    private var crossfadeSubtitle: String {
        if let bypass = controller.settingsAudioReadout.processingBypass {
            return "Inactive: \(bypass)"
        }
        if automix {
            if crossfade == 0 {
                return "Automix times transitions. At 0s, unanalyzed tracks cut gapless."
            }
            return "Automix times transitions; this sets the \(crossfade)s fallback blend."
        }
        if crossfade == 0 {
            return "Off: gapless playback. Raise to blend tracks."
        }
        return "Blends \(crossfade)s between tracks."
    }

    /// What the Skip Silence row says, adaptive to the sound mode and to how it
    /// interacts with the transition settings around it.
    private var skipSilenceSubtitle: String {
        if controller.soundMode == "TRANSPARENT" {
            return "Inactive in Transparent mode. Choose Enhanced."
        }
        if controller.soundMode == "DYNAMIC" {
            return "Inactive in Dynamic mode. Choose Enhanced."
        }
        if let bypass = controller.settingsAudioReadout.processingBypass {
            return "Inactive: \(bypass)"
        }
        if skipSilence {
            return "Trims dead air before transitions."
        }
        return "Trims silence gaps before transitions."
    }

    private var automixSubtitle: String {
        if let bypass = controller.settingsAudioReadout.processingBypass { return "Inactive: " + bypass }
        guard automix else { return "Blends transitions automatically when enabled." }
        if AutomixModelStore.shared.beatAvailable { return "Blends transitions from each track's timing." }
        return "Uses tempo analysis. Install the beat model under Advanced."
    }

    func buildAutomixAdvancedRows(_ rows: inout SettingsRows) {
        rows.row("Automix Performance", "cpu", "threads", "analysis", "budget", "efficient", "balanced", "performance", "battery") {
            PushLink {
                AutomixPerformancePage(selection: $automixPerf)
            } label: {
                SettingsLine(
                    glyph: .cpu,
                    title: "Automix Performance",
                    subtitle: "Up to \(controller.automixInferenceThreads) inference worker\(controller.automixInferenceThreads == 1 ? "" : "s")"
                ) {
                    Text(Self.automixPerfLabel(automixPerf))
                        .foregroundStyle(.secondary)
                }
            }
        }
        rows.row("Automix Models", "models", "model", "onnx", "beat", "downbeat", "vocal", "install", "download models") {
            PushLink {
                AutomixModelsPage()
            } label: {
                SettingsLine(
                    glyph: .models,
                    title: "Automix Models",
                    subtitle: Self.automixModelsSubtitle
                ) {
                    EmptyView()
                }
            }
        }
    }

    private static func automixPerfLabel(_ mode: String) -> String {
        switch mode {
        case "EFFICIENT": return "Efficient"
        case "PERFORMANCE": return "Performance"
        default: return "Balanced"
        }
    }

    /// What the Automix Models row says without opening it.
    ///
    /// State rather than instruction: "Not installed" is the fact, and the row's
    /// destination is where the action is — a subtitle that also shouts "tap here"
    /// is a settings row pretending to be a button.
    private static var automixModelsSubtitle: String {
        let store = AutomixModelStore.shared
        if store.isUsingPreviousGraph(.beat) || store.isUsingPreviousGraph(.beatCoreML) || store.isUsingPreviousGraph(.vocals) {
            return "Update available. Using previous version, \(AutomixModelStore.bytes(store.totalBytesOnDisk)) on disk"
        }
        let beat = store.status(of: .beat).isInstalled
        let vocals = store.status(of: .vocals).isInstalled
        let accelerated = store.status(of: .beatCoreML).isInstalled
        switch (beat, vocals) {
        case (true, true):
            if accelerated {
                return "All models installed, Core ML accelerated, \(AutomixModelStore.bytes(store.totalBytesOnDisk)) on disk"
            }
            return "All models installed, \(AutomixModelStore.bytes(store.totalBytesOnDisk)) on disk"
        case (true, false):
            if accelerated {
                return "Beat model installed with Core ML. Add vocals for clash avoidance."
            }
            return "Beat model installed. Add vocals for clash avoidance."
        case (false, true):
            return "Vocal model installed. Automix uses tempo analysis."
        case (false, false):
            return "Not installed. Automix uses tempo analysis."
        }
    }

    // MARK: - Appearance
}
