import Foundation
import SwiftUI
import WidgetKit
import AppIntents

// The §9 widget, snapshot-driven per the parity contract: ready-to-play
// state with no position, prev/next availability dimmed not removed, dark
// gradient placeholder when there is no art, single-entry timeline pushed by
// WidgetStatePublisher. The extension never links native-core and never
// touches the network. Tapping opens the player (deep link §9).

struct MediaWidgetEntry: TimelineEntry {
    let date: Date
    let title: String
    let artist: String
    let playing: Bool
    let canNext: Bool
    let canPrevious: Bool
    let artwork: Data?
    let hasSession: Bool

    /// Upstream's last-played fallback: the widget is never blank after a
    /// first play, so an empty snapshot renders the placeholder, not nothing.
    static let empty = MediaWidgetEntry(
        date: .now, title: "BitChord", artist: String(localized: "Nothing queued"),
        playing: false, canNext: false, canPrevious: false,
        artwork: nil, hasSession: false
    )
}

struct MediaWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MediaWidgetEntry { snapshot() }

    func getSnapshot(in context: Context, completion: @escaping (MediaWidgetEntry) -> Void) {
        completion(snapshot())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MediaWidgetEntry>) -> Void) {
        // Single entry: freshness is push-driven by WidgetStatePublisher's
        // reloadTimelines, never polled (spec §9).
        completion(Timeline(entries: [snapshot()], policy: .never))
    }

    private func snapshot() -> MediaWidgetEntry {
        guard let state = WidgetSnapshot.read() else { return .empty }
        return MediaWidgetEntry(
            date: .now, title: state.title, artist: state.artist, playing: state.playing,
            canNext: state.canNext, canPrevious: state.canPrevious, artwork: state.artwork,
            hasSession: true
        )
    }
}

struct MediaWidgetView: View {
    var entry: MediaWidgetEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .widgetURL(URL(string: "bitchord://open-player"))
            .containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder
    private var content: some View {
        if entry.hasSession {
            Group {
                if family == .systemSmall { small } else { medium }
            }
            .padding(4)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "music.note")
                    .foregroundStyle(.secondary)
                Text("BitChord")
                    .font(.callout.weight(.semibold))
            }
        }
    }

    /// Too narrow for the words beside the cover: they go under it.
    private var small: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                cover(48)
                Spacer(minLength: 0)
                stateIcon
                    .accessibilityLabel(entry.playing ? "Playing" : "Ready to play")
            }
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 3) { names }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var medium: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                cover(56)
                VStack(alignment: .leading, spacing: 3) {
                    names
                    HStack(spacing: 6) {
                        stateIcon
                        Text(entry.playing ? "Playing" : "Ready to play")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(entry.playing ? Color.accentColor : .secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 16) {
                Button(intent: WidgetTransportIntent(command: "previous")) {
                    Image(systemName: "backward.fill")
                }
                .accessibilityLabel("Previous")
                .disabled(!entry.canPrevious)
                Button(intent: WidgetTransportIntent(command: "toggle")) {
                    Image(systemName: entry.playing ? "pause.fill" : "play.fill")
                }
                .accessibilityLabel(entry.playing ? "Pause" : "Play")
                Button(intent: WidgetTransportIntent(command: "next")) {
                    Image(systemName: "forward.fill")
                }
                .accessibilityLabel("Next")
                .disabled(!entry.canNext)
                Spacer(minLength: 0)
            }
            .font(.title3)
            .tint(.primary)
        }
    }

    @ViewBuilder
    private var names: some View {
        Text(entry.title)
            .font(.callout.weight(.semibold))
            .lineLimit(1)
        Text(entry.artist)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var stateIcon: some View {
        Image(systemName: entry.playing ? "pause.fill" : "play.fill")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(entry.playing ? Color.accentColor : .secondary)
    }

    private func cover(_ side: CGFloat) -> some View {
        artwork
            .frame(width: side, height: side)
            .clipShape(.rect(cornerRadius: 9, style: .continuous))
    }

    @ViewBuilder
    private var artwork: some View {
        if let data = entry.artwork, let image = platformImage(data) {
            Image(platform: image)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.12, green: 0.10, blue: 0.16),
                             Color(red: 0.05, green: 0.05, blue: 0.08)],
                    startPoint: .top, endPoint: .bottom
                )
                Image(systemName: "music.note")
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }
}

#if os(macOS)
private func platformImage(_ data: Data) -> NSImage? { NSImage(data: data) }
private extension Image {
    init(platform image: NSImage) { self.init(nsImage: image) }
}
#else
private func platformImage(_ data: Data) -> UIImage? { UIImage(data: data) }
private extension Image {
    init(platform image: UIImage) { self.init(uiImage: image) }
}
#endif

struct BitChordMediaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.kind, provider: MediaWidgetProvider()) { entry in
            MediaWidgetView(entry: entry)
        }
        .configurationDisplayName("BitChord")
        .description("Now-playing state, transport controls, and a tap back into the player.")
        // systemSmall ~= upstream square, systemMedium ~= upstream wide (spec §9).
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct BitChordWidgetBundle: WidgetBundle {
    var body: some Widget {
        BitChordMediaWidget()
        #if os(iOS)
        BitChordPlaybackControl()
        BitChordNextControl()
        #endif
    }
}

#if os(iOS)
// MARK: - Control Center controls (iOS 18+; macOS needs 26, so iOS only)

/// The playback state a Control Center control reads, from the same snapshot
/// the home-screen widget reads. The app publishes here on
/// every state change; the system asks again when reloadControls fires.
struct PlaybackControlValue {
    let isPlaying: Bool
    let canNext: Bool
    let hasSession: Bool
}

struct PlaybackControlProvider: ControlValueProvider {
    var previewValue: PlaybackControlValue {
        PlaybackControlValue(isPlaying: false, canNext: false, hasSession: false)
    }

    func currentValue() async throws -> PlaybackControlValue {
        let state = WidgetSnapshot.read()
        return PlaybackControlValue(
            isPlaying: state?.playing ?? false, canNext: state?.canNext ?? false, hasSession: state != nil
        )
    }
}

struct BitChordPlaybackControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "BitChordPlaybackControl", provider: PlaybackControlProvider()) { value in
            ControlWidgetToggle(
                isOn: value.isPlaying,
                action: PlayPauseControlIntent()
            ) {
                Label(value.isPlaying ? "Pause" : "Play", systemImage: value.isPlaying ? "pause.fill" : "play.fill")
            }
            .tint(value.isPlaying ? Color.accentColor : nil)
            .disabled(!value.hasSession)
        }
        .displayName("Play or Pause")
        .description("Play or pause what BitChord is playing.")
    }
}

struct BitChordNextControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "BitChordNextControl", provider: PlaybackControlProvider()) { value in
            ControlWidgetButton(action: NextTrackControlIntent()) {
                Label("Next", systemImage: "forward.fill")
            }
            .disabled(!value.canNext || !value.hasSession)
        }
        .displayName("Next Track")
        .description("Skip to the next song in BitChord.")
    }
}
#endif
