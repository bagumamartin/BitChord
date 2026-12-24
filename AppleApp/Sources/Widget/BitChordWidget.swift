import Foundation
import SwiftUI
import WidgetKit
import AppIntents
import ImageIO

// The §9 widget, snapshot-driven per the parity contract: ready-to-play
// state with no position, prev/next availability dimmed not removed, a plain
// dark placeholder when there is no art, single-entry timeline pushed by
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

/// The cover on a colour taken from it, with the words and buttons over that.
struct MediaWidgetView: View {
    var entry: MediaWidgetEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if !entry.hasSession {
                empty
            } else if family == .systemSmall {
                small
            } else {
                medium
            }
        }
        .widgetURL(URL(string: "bitchord://open-player"))
        .containerBackground(for: .widget) {
            let tone = CoverTone(entry.hasSession ? entry.artwork : nil)
            LinearGradient(colors: [tone.top, tone.bottom], startPoint: .top, endPoint: .bottom)
        }
        // The background is dark whatever the system is set to.
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                cover(radius: 10)
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 0) {
                    mark(18)
                    Spacer(minLength: 0)
                    Button(intent: WidgetTransportIntent(command: "toggle")) {
                        playGlyph
                            .font(.system(size: 14, weight: .bold))
                            .frame(width: 34, height: 34)
                            .background(.white.opacity(0.2), in: .circle)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(entry.playing ? "Pause" : "Play")
                }
            }
            Spacer(minLength: 10)
            names(title: .system(size: 14, weight: .semibold), artist: .system(size: 12))
        }
    }

    private var medium: some View {
        HStack(spacing: 16) {
            cover(radius: 12)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 8) {
                    names(title: .system(size: 16, weight: .semibold), artist: .system(size: 14), lines: 2)
                    Spacer(minLength: 0)
                    mark(18)
                }
                Spacer(minLength: 8)
                HStack(spacing: 0) {
                    skip("previous", "backward.fill", enabled: entry.canPrevious)
                        .accessibilityLabel("Previous")
                    Button(intent: WidgetTransportIntent(command: "toggle")) {
                        playGlyph
                            .font(.system(size: 32))
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(entry.playing ? "Pause" : "Play")
                    skip("next", "forward.fill", enabled: entry.canNext)
                        .accessibilityLabel("Next")
                }
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            mark(34)
            Text("Nothing queued")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func names(title: Font, artist: Font, lines: Int = 1) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.title)
                .font(title)
                .lineLimit(lines)
                .widgetAccentable()
            Text(entry.artist)
                .font(artist)
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(entry.playing ? Text("Playing") : Text("Ready to play"))
    }

    private var playGlyph: some View {
        Image(systemName: entry.playing ? "pause.fill" : "play.fill")
            .contentTransition(.symbolEffect(.replace))
    }

    /// Dimmed, not removed, when there is nowhere to go.
    private func skip(_ command: String, _ symbol: String, enabled: Bool) -> some View {
        Button(intent: WidgetTransportIntent(command: command)) {
            Image(systemName: symbol)
                .font(.system(size: 21))
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.35)
        .disabled(!enabled)
    }

    private func mark(_ width: CGFloat) -> some View {
        Image("widget-mark")
            .resizable()
            .scaledToFit()
            .frame(width: width)
            .foregroundStyle(.white.opacity(0.85))
            .accessibilityHidden(true)
    }

    private func cover(radius: CGFloat) -> some View {
        Color.white.opacity(0.1)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let data = entry.artwork, let image = platformImage(data) {
                    Image(platform: image)
                        .resizable()
                        .widgetAccentedRenderingMode(.fullColor)
                        .scaledToFill()
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
            .clipShape(.rect(cornerRadius: radius, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 5, y: 2)
            .accessibilityHidden(true)
    }
}

/// The colour a cover gives the widget, dark enough for white words on it.
struct CoverTone {
    var top = Color(red: 0.20, green: 0.19, blue: 0.23)
    var bottom = Color(red: 0.09, green: 0.09, blue: 0.11)

    init(_ cover: Data?) {
        guard let cover, let source = CGImageSourceCreateWithData(cover as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return }
        // A plain average of a colourful cover is mud: vivid pixels count for more.
        var sum = SIMD3<Double>.zero, weights = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let color = SIMD3(Double(pixels[i]), Double(pixels[i + 1]), Double(pixels[i + 2])) / 255
            let high = color.max(), low = color.min()
            let weight = 0.05 + (high - low) * high
            sum += color * weight
            weights += weight
        }
        let color = sum / weights
        let light = (color * SIMD3(0.2126, 0.7152, 0.0722)).sum()
        // Held between too dark to be a colour and too light to read on.
        let shade = min(max(light, 0.18), 0.34) / max(light, 0.02)
        let vivid = SIMD3(repeating: light) + (color - light) * 1.35
        let base = (vivid * shade).clamped(lowerBound: .zero, upperBound: .one)
        top = Color(red: base.x, green: base.y, blue: base.z)
        let deep = base * 0.55
        bottom = Color(red: deep.x, green: deep.y, blue: deep.z)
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
