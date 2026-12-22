import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// Your data, miscellaneous and advanced options, About, and updates.
extension SettingsView {
    func buildYourDataRows(_ rows: inout SettingsRows) {
        rows.row("Replay", "top songs", "top artists", "stats", "year", "listening") {
            Button {
                appModel.replayPresented = true
            } label: {
                SettingsLine(
                    glyph: .replay,
                    title: "Replay",
                    subtitle: "Top songs, artists and genres"
                ) {
                    EmptyView()
                }
            }
            .buttonStyle(.plain)
        }
        rows.row("Work Out Genres", "genres", "last.fm", "lastfm", "replay", "chart", "artist") {
            SettingsToggleLine(
                glyph: .genres,
                title: "Work Out Genres",
                subtitle: replayGenres
                    ? "Sends artist names to Last.fm for genre lookup"
                    : "Genre chart is hidden while this is off",
                isOn: $replayGenres
            )
        }
        rows.row("Backup & Restore", "backup", "export", "import", "restore", "json", "data",
                 "history", "snapshot", "icloud", "drive", "google", "reset", "erase", "privacy") {
            PushLink {
                BackupSettingsView()
            } label: {
                SettingsLine(
                    glyph: .export,
                    title: "Backup & Restore",
                    subtitle: "Device snapshots to iCloud Drive, Google Drive or any folder"
                ) {
                    EmptyView()
                }
            }
        }
    }

    // MARK: - Miscellaneous

    func buildMiscellaneousRows(_ rows: inout SettingsRows) {
        rows.row("Play Next on Swipe", "swipe", "queue", "next", "gesture", "song") {
            SettingsToggleLine(
                glyph: .swipe,
                title: "Play Next on Swipe",
                subtitle: swipeNext
                    ? "Swiping plays the song next"
                    : "Swiping adds to the queue end",
                isOn: $swipeNext
            )
        }
        rows.row("Don’t Repeat Songs in Current Session", "repeat", "suggestions", "autoplay", "session", "duplicate") {
            SettingsToggleLine(
                glyph: .dontRepeat,
                title: "Don’t Repeat Songs in Current Session",
                subtitle: "Avoids repeating songs this session",
                isOn: $dontRepeat
            )
        }
        rows.row("Hide Volume Bar", "volume", "bar", "slider", "player", "hide") {
            SettingsToggleLine(
                glyph: .hideVolume,
                title: "Hide Volume Bar",
                subtitle: "Removes the player volume slider",
                isOn: $hideVolume
            )
        }
        rows.row("Hide Song Status", "song status", "playing from", "played by", "caption", "hide", "player") {
            SettingsToggleLine(
                glyph: .songStatus,
                title: "Hide Song Status",
                subtitle: "Hides the Playing from caption",
                isOn: $hideSongStatus
            )
        }
        #if os(iOS)
        rows.row("Hide Status Bar in Player", "status bar", "immersive", "fullscreen", "player") {
            SettingsToggleLine(
                glyph: .hideStatusBar,
                title: "Hide Status Bar in Player",
                subtitle: "Hides the status bar in Now Playing",
                isOn: $hidePlayerStatusBar
            )
        }
        #endif
        rows.row("Show Queue History", "queue", "history", "previously played", "player") {
            SettingsToggleLine(
                glyph: .queueHistory,
                title: "Show Queue History",
                subtitle: "Shows played tracks above Now Playing",
                isOn: $showQueueHistory
            )
        }
        #if os(macOS)
        rows.row("Stop When Backgrounded", "background", "stop", "pause", "close", "quit") {
            SettingsToggleLine(
                glyph: .stopBackgrounded,
                title: "Stop When Backgrounded",
                subtitle: "Pauses playback when BitChord is hidden",
                isOn: $stopBackground
            )
        }
        rows.row("Stop Music on Close", "close", "window", "quit", "pause", "stop") {
            SettingsToggleLine(
                glyph: .stopOnClose,
                title: "Stop Music on Close",
                subtitle: "Pauses playback when the main window closes",
                isOn: $stopMusicOnClose
            )
        }
        #endif
        rows.row("Listen together", "listen together", "party", "jam", "invite", "party code", "party server",
                 "in sync", "synchronise", "synchronize") {
            PushLink {
                ListenTogetherView()
            } label: {
                SettingsLine(
                    glyph: .listenTogether,
                    title: "Listen together",
                    subtitle: listenTogetherSubtitle,
                    badge: partyBadge
                ) {
                    EmptyView()
                }
            }
        }
        rows.row("Spotify Canvas", "spotify", "canvas", "sp_dc", "cookie", "motion art") {
            PushLink {
                SpotifyCanvasAuthView(cookie: $spotifyCookie)
            } label: {
                SettingsLine(
                    glyph: .canvas,
                    title: "Spotify Canvas",
                    subtitle: spotifyCookie.isEmpty ? "Optional sp_dc cookie for motion art" : "Cookie saved"
                ) {
                    EmptyView()
                }
            }
        }
        rows.row("App Language", "language", "locale", "translate", "english", "spanish", "french", "german", "portuguese", "hindi", "japanese", "korean", "chinese") {
            Picker(selection: $language) {
                Text("System").tag("")
                Text("English").tag("en")
                Text("Spanish").tag("es")
                Text("French").tag("fr")
                Text("German").tag("de")
                Text("Portuguese").tag("pt")
                Text("Hindi").tag("hi")
                Text("Japanese").tag("ja")
                Text("Korean").tag("ko")
                Text("Chinese").tag("zh-Hans")
            } label: {
                SettingsLine(glyph: .appLanguage, title: "App Language", subtitle: "Follows system unless you pick one") {
                    EmptyView()
                }
            }
        }
    }

    // MARK: - Advanced options

    func buildAdvancedRows(_ rows: inout SettingsRows) {
        rows.row("Smart Version Alignment", "version", "alignment", "waveform", "sync", "switch", "audio",
                 "video", "intro", "skit", "codec", "bitrate") {
            SettingsToggleLine(
                glyph: .align,
                title: "Smart Version Alignment",
                subtitle: "Keeps your place when switching versions",
                isOn: $smartAlign
            )
        }
    }

    // MARK: - About

    func buildAboutRows(_ rows: inout SettingsRows) {
        buildUpdateRows(&rows)
        rows.row("Open-source licenses", "open source", "licenses", "license", "acknowledgements", "third party") {
            PushLink {
                LicenseAcknowledgementsView()
            } label: {
                SettingsLine(
                    glyph: .licenses,
                    title: "Open-source licenses",
                    subtitle: "Third-party software and asset notices"
                ) {
                    EmptyView()
                }
            }
        }
    }

    private func buildUpdateRows(_ rows: inout SettingsRows) {
        rows.row("Version & Updates", "update", "newer", "release", "version", "build", "install", "ipa", "dmg", "sparkle") {
            PushLink { UpdatesSettingsPage() } label: {
                SettingsLine(glyph: .update, title: "Version & Updates", subtitle: update.currentVersion) { EmptyView() }
            }
        }
    }

    var loginSheet: some View {
        NavigationStack {
            YtMusicLoginView(
                onCaptured: { session, done in
                    auth.accept(session) { accepted in
                        if accepted { loginPresented = false }
                        done(accepted)
                    }
                },
                onDismiss: { loginPresented = false }
            )
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 640)
        #endif
    }
}
