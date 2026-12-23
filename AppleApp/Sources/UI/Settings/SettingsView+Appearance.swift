import SwiftUI
import BitChordShared

// How the app, the player and the lyrics look.
extension SettingsView {
    func buildAppearanceRows(_ rows: inout SettingsRows) {
        rows.group("App Icon")
        rows.row("App Icon", "alternate icon", "home screen", "dock", "monochrome", "glass") {
            AppIconPicker()
        }

        rows.group()
        rows.row("Appearance", "theme", "dark mode", "light mode", "system") {
            SettingsPicker("Appearance", selection: $theme) {
                Text("System").tag("system")
                Text("Light").tag("light")
                Text("Dark").tag("dark")
            }
        }
        rows.row("Language", "app language", "locale", "english", "spanish", "french", "german", "portuguese",
                 "hindi", "japanese", "korean", "chinese") {
            SettingsPicker("Language", selection: $language) {
                Text("System").tag("")
                Divider()
                ForEach(["en", "es", "fr", "de", "pt", "hi", "ja", "ko", "zh-Hans"], id: \.self) { code in
                    Text(verbatim: Self.languageName(code)).tag(code)
                }
            }
        }
        #if os(macOS)
        rows.row("Show Player in Menu Bar", "status bar", "menu bar extra") {
            Toggle("Show Player in Menu Bar", isOn: $menuBarPlayer)
        }
        #endif

        rows.group("Effects")
        rows.row("Reduce Motion", "reduce animation", "gradient", "drift", "still") {
            SettingsToggle("Reduce Motion", detail: "Keeps the player background still", isOn: $reduceAnimation)
        }
        rows.row("Reduce Transparency", "reduce dynamic blur", "glass", "frosted", "contrast") {
            SettingsToggle("Reduce Transparency", detail: "Uses solid colors in place of glass", isOn: $reduceBlur)
        }
    }

    /// Each language in its own words, so it can be found by someone who
    /// cannot read the one the app is in.
    private static func languageName(_ code: String) -> String {
        let locale = Locale(identifier: code)
        return locale.localizedString(forIdentifier: code)?.capitalized(with: locale) ?? code
    }

    func buildNowPlayingRows(_ rows: inout SettingsRows) {
        rows.group("Artwork")
        rows.row("Full-Screen Cover Art", "full bleed", "sleeve", "edge") {
            Toggle("Full-Screen Cover Art", isOn: $fullBleed)
        }
        rows.row("Animated Cover Art", "canvas", "motion", "video", "loop") {
            Toggle("Animated Cover Art", isOn: $canvas.animation())
        }
        rows.row("Animate over Cellular", "canvas", "hotspot", "mobile data", when: canvas) {
            Toggle(MeteredNetwork.covers, isOn: $canvasCellular)
        }
        rows.row("Spotify Canvas", "sp_dc", "cookie", "motion art", when: canvas) {
            SettingsLink(
                "Spotify Canvas",
                value: spotifyCookie.isEmpty ? String(localized: "Not Set Up") : String(localized: "On")
            ) { SpotifyCanvasAuthView(cookie: $spotifyCookie) }
        }
        rows.row("Single-Color Background", "legacy mesh gradient", "backdrop", "wash") {
            SettingsToggle("Single-Color Background", detail: "Uses one color from the artwork", isOn: $legacyMesh)
        }

        rows.group("Show in Player")
        rows.row("Volume Slider", "hide volume bar") {
            Toggle("Volume Slider", isOn: inverted($hideVolume))
        }
        rows.row("Playing From", "hide song status", "caption", "source") {
            Toggle("Playing From", isOn: inverted($hideSongStatus))
        }
        rows.row("Best Part Button", "most replayed", "chorus", "heatmap", "skip") {
            SettingsToggle("Best Part Button", detail: "Jumps to the most replayed moment", isOn: Binding(
                get: { bestPartEnabled }, set: { bestPartEnabled = $0; controller.setBestPartEnabled($0) }
            ))
        }
        rows.row("Audio Details", "stats for nerds", "codec", "bitrate", "sample rate") {
            SettingsToggle("Audio Details", detail: "Codec, bitrate and sample rate", isOn: $nerdStats)
        }
        #if os(iOS)
        rows.row("Status Bar", "hide status bar", "immersive", "clock", "battery") {
            Toggle("Status Bar", isOn: inverted($hidePlayerStatusBar))
        }
        #endif

        rows.group()
        rows.row("Track Time", "total duration", "remaining", "elapsed", "timestamp") {
            SettingsPicker("Track Time", selection: $showTotalDuration) {
                Text("Time Remaining").tag(false)
                Text("Total Length").tag(true)
            }
        }
        rows.row("Keep Screen Awake", "idle", "timeout", "sleep", "display") {
            Toggle("Keep Screen Awake", isOn: $keepScreenOn)
        }

        rows.group("Artist Pages")
        rows.row("Artist Signatures", "autograph", "wikimedia", "logo") {
            Toggle("Artist Signatures", isOn: Binding(
                get: { artistSignatures },
                set: { value in
                    withAnimation { artistSignatures = value }
                    AppSettings.shared.setArtistSignaturesEnabled(value: value)
                }
            ))
        }
        rows.row("Signature Source", "wikimedia", "commons", "url", when: artistSignatures) {
            SettingsField("Source", text: Binding(
                get: { artistSignaturesWikimediaUrl },
                set: { value in
                    artistSignaturesWikimediaUrl = value
                    AppSettings.shared.setArtistSignaturesWikimediaUrl(value: value)
                }
            ), prompt: "commons.wikimedia.org", kind: .url)
        }
    }

    func buildLyricsRows(_ rows: inout SettingsRows) {
        rows.group()
        rows.row("Synced Lyrics", "karaoke", "time-synced") {
            SettingsToggle("Synced Lyrics", detail: "Lyrics follow the song as it plays", isOn: $syncedLyrics.animation())
        }
        rows.row("Prefer Word-by-Word", "word-synced", "syllable", "timing", when: syncedLyrics) {
            Toggle("Prefer Word-by-Word", isOn: $syllableSync)
        }
        #if !arch(x86_64)
        rows.row("Word Timing", "word-by-word", "karaoke", "align", when: syncedLyrics) {
            SettingsToggle(
                "Word Timing", detail: "Lights each word as it is sung. Works the device harder.",
                isOn: $lyricWordTiming.animation()
            )
            .onChange(of: lyricWordTiming) { _, on in
                if on { AutomixModelStore.shared.start(.lyrics, allowMetered: AutomixModelsPolicy.allowMetered) }
                controller.lyricsTimingChanged()
            }
        }
        // Still shown when switched off, for as long as there is something to remove.
        rows.row("Word Timing Model", "download", "storage",
                 when: syncedLyrics && (lyricWordTiming || AutomixModelStore.shared.status(of: .lyrics) != .notInstalled)) {
            AutomixModelRow(id: .lyrics, store: .shared)
                .task { await AutomixModelStore.shared.refresh() }
        }
        #endif
        rows.row("Blur Other Lines", "unfocused", "focus", when: syncedLyrics) {
            Toggle("Blur Other Lines", isOn: $lyricsBlur)
        }
        rows.row("Show Current Line in Player", "lyrics on player", "preview", "hide lyrics preview", when: syncedLyrics) {
            // Stored as two switches that must agree for the line to show.
            Toggle("Show Current Line in Player", isOn: Binding(
                get: { playerLyricLine && !hideLyricsPreview },
                set: { shown in
                    playerLyricLine = shown
                    if shown { hideLyricsPreview = false }
                }
            ))
        }

        rows.group()
        rows.row("Translate to", "translation language", "romanize") {
            SettingsLink("Translate to", value: translationLanguage.isEmpty
                ? String(localized: "App Language")
                : Locale.current.localizedString(forIdentifier: translationLanguage) ?? translationLanguage
            ) { TranslationPreferenceView(selection: $translationLanguage, translator: controller.lyricsTranslator) }
        }
        rows.row("Lyrics Sources", "provider", "paxsenix", "api key", "lrc", "genius", "musixmatch") {
            SettingsLink("Lyrics Sources", value: LyricsSourceOption.summary(lyricsSources)) {
                LyricsSourcesView(selection: $lyricsSources, order: $lyricsSourceOrder, syllableSync: $syllableSync)
            }
        }
    }

    /// A "hide" preference shown as the thing it hides, so on means shown.
    private func inverted(_ hidden: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { !hidden.wrappedValue }, set: { hidden.wrappedValue = !$0 })
    }
}

/// The cookie that lets Spotify's looping artwork be looked up.
struct SpotifyCanvasAuthView: View {
    @Binding var cookie: String

    var body: some View {
        Form {
            Section {
                SettingsField("sp_dc Cookie", text: $cookie, prompt: String(localized: "Paste"), kind: .secret)
                if !cookie.isEmpty {
                    Button("Remove Cookie", role: .destructive) { cookie = "" }
                }
            } footer: {
                Text("Sign in at open.spotify.com, then copy the cookie named sp_dc from your browser. BitChord uses it only to find looping artwork.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Spotify Canvas")
    }
}
