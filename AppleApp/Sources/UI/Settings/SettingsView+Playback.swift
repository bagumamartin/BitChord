import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#endif

// Playback, and the transitions between songs.
extension SettingsView {
    func buildPlaybackRows(_ rows: inout SettingsRows) {
        rows.group()
        rows.row("Playback Speed", "tempo", "rate", "pitch", "slow", "fast") {
            SettingsSlider(
                title: "Playback Speed",
                valueText: playbackSpeed.formatted(.number.precision(.fractionLength(0...2))) + "×",
                value: $playbackSpeed, range: 0.5...2, step: 0.05
            )
        }
        #if os(macOS)
        rows.row("Single-Click to Play", "double click", "mouse", "select") {
            Toggle("Single-Click to Play", isOn: $singleClickToPlay)
        }
        #endif
        #if os(iOS)
        // iPad has no haptic motor for UIImpactFeedbackGenerator; the row is
        // iPhone-only, as upstream's haptic switch is a phone setting.
        if UIDevice.current.userInterfaceIdiom == .phone {
            rows.row("Haptic Feedback", "haptic", "vibration", "feedback", "touch", "buzz") {
                SettingsToggle("Haptic Feedback", detail: "Vibrates on controls and playback actions", isOn: $hapticFeedback)
            }
        }
        #endif
        rows.row("Downloaded Music Only", "offline", "offline playback", "saved", "airplane mode") {
            Toggle("Downloaded Music Only", isOn: Binding(
                get: { offlineOnly },
                set: { enabled in
                    offlineOnly = enabled
                    OfflinePlaybackPolicy.setEnabled(enabled)
                    if enabled { controller.offlinePlaybackEnabled() }
                }
            ))
        }
        #if os(iOS)
        rows.row("Play Alongside Other Apps", "mix", "background audio", "interrupt") {
            SettingsToggle("Play Alongside Other Apps", detail: "Other apps keep their sound while BitChord plays. iOS may then hide BitChord's controls on the Lock Screen and in Control Center.", isOn: Binding(
                get: { controller.mixWithOtherAudio }, set: { controller.setMixWithOtherAudio($0) }
            ))
        }
        #endif
        rows.row("Auto-play on Bluetooth", "bluetooth", "auto", "play", "headphones", "speaker", "connect") {
            SettingsToggle("Auto-play on Bluetooth", detail: "Resumes playback when Bluetooth headphones or a speaker connect, unless you paused it yourself. While BitChord is open or in the background.", isOn: Binding(
                get: { PlatformSettings.shared.getBoolean(key: "autoplay_on_bluetooth", default: false) },
                set: { PlatformSettings.shared.putBoolean(key: "autoplay_on_bluetooth", value: $0) }
            ))
        }

        rows.group("Queue")
        rows.row("Swipe a Song to", "swipe", "play next", "add to queue", "gesture") {
            SettingsPicker("Swipe a Song to", selection: $swipeNext) {
                Text("Play Next").tag(true)
                Text("Play Last").tag(false)
            }
        }
        rows.row("Avoid Repeats", "don’t repeat songs", "suggestions", "autoplay", "session", "duplicate") {
            SettingsToggle("Avoid Repeats", detail: "Suggestions skip songs you just heard", isOn: $dontRepeat)
        }
        rows.row("Show Queue History", "previously played", "played songs") {
            Toggle("Show Queue History", isOn: $showQueueHistory)
        }

        rows.group("Power & Efficiency", footer: "Auto reduces transition visuals, skips speculative upgrades and defers heavy analysis when Low Power Mode is on, the device warms up, or battery is below 20%.")
        rows.row("Battery Saver", "power", "battery", "heat", "efficient", "cpu", "energy") {
            SettingsPicker("Battery Saver", selection: $batterySaverMode) {
                Text("Auto").tag(BatterySaverMode.auto.rawValue)
                Text("On").tag(BatterySaverMode.on.rawValue)
                Text("Off").tag(BatterySaverMode.off.rawValue)
            }
        }

        rows.group("Videos")
        rows.row("Show Music Videos", "clip", "picture", "mv") {
            Toggle("Show Music Videos", isOn: $showMusicVideos.animation())
        }
        rows.row("Preload Videos for Instant Toggle", "warm", "preload", "video", "instant", "data", when: !showMusicVideos) {
            SettingsToggle("Preload Videos for Instant Toggle", detail: "Prepares video metadata on Wi-Fi while the player is open so toggling Video on starts faster", isOn: $preloadVideosForToggle)
        }
        rows.row("Stream Videos over Cellular", "hotspot", "mobile data", when: showMusicVideos) {
            Toggle(MeteredNetwork.videos, isOn: $videoOverCellular)
        }
        rows.row("Play Audio for Video Songs", "convert", "stop converting", "music video") {
            SettingsToggle("Play Audio for Video Songs", detail: "Uses the song’s audio release when there is one", isOn: $convertVideo)
        }
        rows.row("Prefer Official Releases", "prefer music only", "catalogue", "upload", "video") {
            SettingsToggle("Prefer Official Releases", detail: "Chooses album versions over fan uploads", isOn: $preferMusicOnly)
        }

        #if os(macOS)
        rows.group("Pause Music")
        rows.row("When BitChord Is Hidden", "stop when backgrounded", "background", "pause") {
            Toggle("When BitChord Is Hidden", isOn: $stopBackground)
        }
        rows.row("When the Window Closes", "stop music on close", "quit", "pause") {
            Toggle("When the Window Closes", isOn: $stopMusicOnClose)
        }
        #endif
    }

    func buildTransitionRows(_ rows: inout SettingsRows) {
        let bypassed = controller.settingsAudioReadout.processingBypass != nil

        rows.group(footer: bypassed ? "Transitions are off for the way this song is playing." : nil)
        rows.row("Automix", "blend", "beat", "smart fade", "auto fade", "dj", "transition") {
            SettingsToggle("Automix", detail: "Blends songs together on the beat", isOn: $automix.animation())
        }
        rows.row("Blend Length", "phrase length", "bars", "8 bars", "16 bars", "automix", when: automix) {
            SettingsPicker("Blend Length", selection: Binding(
                get: { controller.automixPhraseBars }, set: { controller.setAutomixPhraseBars($0) }
            )) {
                Text("Automatic").tag(0)
                Text("8 Bars").tag(8)
                Text("16 Bars").tag(16)
            }
        }
        rows.row("Smart Sequencing", "sequence", "order", "suggestions", "shuffle", "automix", when: automix) {
            SettingsToggle("Smart Sequencing", detail: "Orders the queue so songs mix well", isOn: $automixSequence)
        }
        rows.row("Mix on Skip", "next", "echo", "automix", when: automix) {
            SettingsToggle("Mix on Skip", detail: "Blends when you skip, too", isOn: Binding(
                get: { controller.automixOnSkipEnabled }, set: { controller.setAutomixOnSkipEnabled($0) }
            ))
        }
        rows.row("LoopMix", "loop", "instrumental", "beatmatch", "automix", when: automix) {
            SettingsToggle("LoopMix", detail: "Loops an instrumental part to carry the blend", isOn: Binding(
                get: { controller.automixLoopMixEnabled }, set: { controller.setAutomixLoopmixEnabled($0) }
            ))
        }
        rows.row("Mixing Visuals", "visual", "visuals", "picture", "cover", "artwork", "mix", "style", "automix", when: automix) {
            SettingsPicker("Mixing Visuals", selection: Binding(
                get: { VisualMixMode(rawValue: PlatformSettings.shared.getString(key: "visual_mix_mode", default: "MATCH_MIX")) ?? .matchMix },
                set: { PlatformSettings.shared.putString(key: "visual_mix_mode", value: $0.rawValue) }
            )) {
                Text("Match the Mix").tag(VisualMixMode.matchMix)
                Text("Shuffle").tag(VisualMixMode.shuffle)
                Text("Crossfade").tag(VisualMixMode.crossfade)
            }
        }

        rows.group("Song Analysis", footer: "Higher performance finds beats sooner and uses more battery. Cached Only uses saved analyses or smooth crossfades while the screen is off.")
        rows.row("Analysis Performance", "automix performance", "cpu", "threads", "efficient", "balanced", "battery", when: automix) {
            SettingsPicker("Performance", selection: $automixPerf) {
                Text("Efficient").tag("EFFICIENT")
                Text("Balanced").tag("BALANCED")
                Text("High").tag("PERFORMANCE")
            }
        }
        #if os(iOS)
        rows.row("Background Analysis", "background automix", "locked", "battery", "cpu", "cached", when: automix) {
            SettingsPicker("Background Analysis", selection: $backgroundAnalysisMode) {
                Text("Cached Only").tag(BackgroundAnalysisMode.cachedOnly.rawValue)
                Text("Paced").tag(BackgroundAnalysisMode.paced.rawValue)
            }
        }
        #endif
        rows.row("Automix Models", "beat", "downbeat", "vocal", "core ml", "download models", when: automix) {
            SettingsLink("Automix Models", value: automixModelsValue) { AutomixModelsPage() }
        }

        rows.group("Crossfade", footer: automix
            ? "Used when Automix can’t time a song."
            : "When off, songs follow each other without a gap.")
        rows.row("Crossfade", "fade", "blend", "gapless", "seconds") {
            SettingsSlider(
                title: "Length",
                valueText: crossfade == 0 ? String(localized: "Off") : "\(crossfade) s",
                value: Binding(get: { Double(crossfade) }, set: { crossfade = Int($0) }),
                range: 0...12, step: 1
            )
            .disabled(bypassed)
        }

        rows.group("Silence", footer: controller.soundMode == "ENHANCED"
            ? nil
            : "Shorten Pauses needs the Enhanced sound mode.")
        rows.row("Shorten Pauses", "skip silence", "dead air", "gaps") {
            Toggle("Shorten Pauses", isOn: $skipSilence)
                .disabled(controller.soundMode != "ENHANCED" || bypassed)
        }
        rows.row("Trim Song Edges", "silence", "leading", "trailing", "gap") {
            SettingsToggle("Trim Song Edges", detail: "Skips silence at the start and end", isOn: Binding(
                get: { trimEdges },
                set: { value in
                    trimEdges = value
                    PlatformSettings.shared.putBoolean(key: "trim_edge_silence", value: value)
                    controller.refreshPlaybackRegions()
                }
            ))
        }
        rows.row("Skip Non-Music Parts", "non-music segments", "skit", "intro", "talking", "sponsorblock") {
            SettingsToggle("Skip Non-Music Parts", detail: "Skips skits and spoken intros", isOn: Binding(
                get: { skipNonMusic },
                set: { value in
                    skipNonMusic = value
                    PlatformSettings.shared.putBoolean(key: "skip_non_music", value: value)
                    controller.refreshPlaybackRegions()
                }
            ))
        }
    }

    private var automixModelsValue: String {
        let store = AutomixModelStore.shared
        if store.isUsingPreviousGraph(.beat) || store.isUsingPreviousGraph(.beatCoreML) || store.isUsingPreviousGraph(.vocals) {
            return String(localized: "Update Available")
        }
        let installed = [store.status(of: .beat), store.status(of: .vocals)].filter(\.isInstalled).count
        switch installed {
        case 0: return String(localized: "Not Installed")
        case 1: return String(localized: "1 of 2")
        default: return String(localized: "Installed")
        }
    }
}
