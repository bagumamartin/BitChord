import SwiftUI
import BitChordShared
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A settings row: glyph, title, optional subtitle, optional badge, trailing view.
///
/// The title and subtitle are `LocalizedStringKey`, not `String`: a call site
/// passing a UI phrase as a literal should get the translation from the catalog,
/// and a plain `String` parameter would render it verbatim. The
/// `@_disfavoredOverload` initializers keep a verbatim path for runtime values
/// (a username, a version string, a server's answer) — the same pattern
/// `EmptyStateView` uses. Without `@_disfavoredOverload` a string literal would
/// resolve to the `StringProtocol` initializer (a literal's default type is
/// `String`) and every row would stop being localized.
struct SettingsLine<Trailing: View>: View {
    var glyph: SettingsGlyph.Kind
    var title: LocalizedStringKey
    var verbatimTitle: String?
    var subtitle: LocalizedStringKey?
    var verbatimSubtitle: String?
    var badge: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    init(
        glyph: SettingsGlyph.Kind,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        badge: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.glyph = glyph
        self.title = title
        self.verbatimTitle = nil
        self.subtitle = subtitle
        self.verbatimSubtitle = nil
        self.badge = badge
        self.trailing = trailing
    }

    /// Dynamic title, catalog subtitle.
    @_disfavoredOverload
    init<S: StringProtocol>(
        glyph: SettingsGlyph.Kind,
        title: S,
        subtitle: LocalizedStringKey? = nil,
        badge: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.glyph = glyph
        self.title = ""
        self.verbatimTitle = String(title)
        self.subtitle = subtitle
        self.verbatimSubtitle = nil
        self.badge = badge
        self.trailing = trailing
    }

    /// Catalog title, dynamic subtitle.
    @_disfavoredOverload
    init<S: StringProtocol>(
        glyph: SettingsGlyph.Kind,
        title: LocalizedStringKey,
        subtitle: S,
        badge: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.glyph = glyph
        self.title = title
        self.verbatimTitle = nil
        self.subtitle = nil
        self.verbatimSubtitle = String(subtitle)
        self.badge = badge
        self.trailing = trailing
    }

    /// Both dynamic.
    @_disfavoredOverload
    init<S1: StringProtocol, S2: StringProtocol>(
        glyph: SettingsGlyph.Kind,
        title: S1,
        subtitle: S2?,
        badge: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.glyph = glyph
        self.title = ""
        self.verbatimTitle = String(title)
        self.subtitle = nil
        self.verbatimSubtitle = subtitle.map { String($0) }
        self.badge = badge
        self.trailing = trailing
    }

    private var titleLabel: Text {
        verbatimTitle.map { Text(verbatim: $0) } ?? Text(title)
    }

    private var subtitleLabel: Text? {
        if let verbatimSubtitle, !verbatimSubtitle.isEmpty {
            return Text(verbatim: verbatimSubtitle)
        }
        if let subtitle {
            return Text(subtitle)
        }
        return nil
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsGlyph(kind: glyph)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    titleLabel
                    if let badge {
                        Text(badge.uppercased())
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor, in: Capsule())
                    }
                }
                if let subtitleLabel {
                    subtitleLabel
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        // One height for every row: a title-only row must not sit shorter
        // than its neighbours with subtitles, which was what made the pages
        // read as uneven.
        .padding(.vertical, 8)
        .frame(minHeight: 52)
    }
}

struct SettingsToggleLine: View {
    var glyph: SettingsGlyph.Kind
    var title: LocalizedStringKey
    var verbatimTitle: String?
    var subtitle: LocalizedStringKey?
    var verbatimSubtitle: String?
    @Binding var isOn: Bool

    init(
        glyph: SettingsGlyph.Kind,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        isOn: Binding<Bool>
    ) {
        self.glyph = glyph
        self.title = title
        self.verbatimTitle = nil
        self.subtitle = subtitle
        self.verbatimSubtitle = nil
        self._isOn = isOn
    }

    @_disfavoredOverload
    init<S: StringProtocol>(
        glyph: SettingsGlyph.Kind,
        title: S,
        subtitle: LocalizedStringKey? = nil,
        isOn: Binding<Bool>
    ) {
        self.glyph = glyph
        self.title = ""
        self.verbatimTitle = String(title)
        self.subtitle = subtitle
        self.verbatimSubtitle = nil
        self._isOn = isOn
    }

    @_disfavoredOverload
    init<S: StringProtocol>(
        glyph: SettingsGlyph.Kind,
        title: LocalizedStringKey,
        subtitle: S,
        isOn: Binding<Bool>
    ) {
        self.glyph = glyph
        self.title = title
        self.verbatimTitle = nil
        self.subtitle = nil
        self.verbatimSubtitle = String(subtitle)
        self._isOn = isOn
    }

    @_disfavoredOverload
    init<S1: StringProtocol, S2: StringProtocol>(
        glyph: SettingsGlyph.Kind,
        title: S1,
        subtitle: S2,
        isOn: Binding<Bool>
    ) {
        self.glyph = glyph
        self.title = ""
        self.verbatimTitle = String(title)
        self.subtitle = nil
        self.verbatimSubtitle = String(subtitle)
        self._isOn = isOn
    }

    /// Rebuilds the inner `SettingsLine` with the same localized/verbatim
    /// split the initializer received, so the catalog lookup survives the
    /// trip through this wrapper.
    private var line: SettingsLine<EmptyView> {
        if let verbatimTitle {
            if let verbatimSubtitle {
                return SettingsLine(glyph: glyph, title: verbatimTitle, subtitle: verbatimSubtitle) { EmptyView() }
            } else if let subtitle {
                return SettingsLine(glyph: glyph, title: verbatimTitle, subtitle: subtitle) { EmptyView() }
            } else {
                return SettingsLine(glyph: glyph, title: verbatimTitle) { EmptyView() }
            }
        } else if let verbatimSubtitle {
            return SettingsLine(glyph: glyph, title: title, subtitle: verbatimSubtitle) { EmptyView() }
        } else {
            return SettingsLine(glyph: glyph, title: title, subtitle: subtitle) { EmptyView() }
        }
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            line
        }
    }
}

struct SettingsSubToggle: View {
    var title: LocalizedStringKey
    var verbatimTitle: String?
    @Binding var isOn: Bool
    var badge: String? = nil

    init(title: LocalizedStringKey, isOn: Binding<Bool>, badge: String? = nil) {
        self.title = title
        self.verbatimTitle = nil
        self._isOn = isOn
        self.badge = badge
    }

    @_disfavoredOverload
    init<S: StringProtocol>(title: S, isOn: Binding<Bool>, badge: String? = nil) {
        self.title = ""
        self.verbatimTitle = String(title)
        self._isOn = isOn
        self.badge = badge
    }

    private var titleLabel: Text {
        verbatimTitle.map { Text(verbatim: $0) } ?? Text(title)
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 8) {
                titleLabel
                if let badge {
                    Text(badge.uppercased())
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange, in: Capsule())
                }
            }
        }
        .padding(.leading, 36)
        .padding(.vertical, 2)
    }
}

struct SettingsSliderRow: View {
    var glyph: SettingsGlyph.Kind
    var title: LocalizedStringKey
    var verbatimTitle: String?
    var subtitle: LocalizedStringKey?
    var verbatimSubtitle: String?
    var valueText: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double

    init(
        glyph: SettingsGlyph.Kind,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) {
        self.glyph = glyph
        self.title = title
        self.verbatimTitle = nil
        self.subtitle = subtitle
        self.verbatimSubtitle = nil
        self.valueText = valueText
        self._value = value
        self.range = range
        self.step = step
    }

    @_disfavoredOverload
    init<S: StringProtocol>(
        glyph: SettingsGlyph.Kind,
        title: S,
        subtitle: LocalizedStringKey? = nil,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) {
        self.glyph = glyph
        self.title = ""
        self.verbatimTitle = String(title)
        self.subtitle = subtitle
        self.verbatimSubtitle = nil
        self.valueText = valueText
        self._value = value
        self.range = range
        self.step = step
    }

    @_disfavoredOverload
    init<S: StringProtocol>(
        glyph: SettingsGlyph.Kind,
        title: LocalizedStringKey,
        subtitle: S,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) {
        self.glyph = glyph
        self.title = title
        self.verbatimTitle = nil
        self.subtitle = nil
        self.verbatimSubtitle = String(subtitle)
        self.valueText = valueText
        self._value = value
        self.range = range
        self.step = step
    }

    @_disfavoredOverload
    init<S1: StringProtocol, S2: StringProtocol>(
        glyph: SettingsGlyph.Kind,
        title: S1,
        subtitle: S2,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) {
        self.glyph = glyph
        self.title = ""
        self.verbatimTitle = String(title)
        self.subtitle = nil
        self.verbatimSubtitle = String(subtitle)
        self.valueText = valueText
        self._value = value
        self.range = range
        self.step = step
    }

    private var line: SettingsLine<Text> {
        if let verbatimTitle {
            if let verbatimSubtitle {
                return SettingsLine(glyph: glyph, title: verbatimTitle, subtitle: verbatimSubtitle) {
                    Text(valueText).foregroundStyle(.secondary).monospacedDigit()
                }
            } else if let subtitle {
                return SettingsLine(glyph: glyph, title: verbatimTitle, subtitle: subtitle) {
                    Text(valueText).foregroundStyle(.secondary).monospacedDigit()
                }
            } else {
                return SettingsLine(glyph: glyph, title: verbatimTitle) {
                    Text(valueText).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        } else if let verbatimSubtitle {
            return SettingsLine(glyph: glyph, title: title, subtitle: verbatimSubtitle) {
                Text(valueText).foregroundStyle(.secondary).monospacedDigit()
            }
        } else {
            return SettingsLine(glyph: glyph, title: title, subtitle: subtitle) {
                Text(valueText).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            line
            Slider(value: $value, in: range, step: step)
                .padding(.leading, 36)
        }
        .padding(.vertical, 2)
    }
}

/// A backdrop-free SF Symbol tinted in the app's accent color, centered in a
/// 24pt-wide leading frame. No background box, no per-category tint palette.
struct SettingsGlyph: View {
    enum Kind {
        case person, listenAs, sources, wifi, cellular, download
        case crossfade, automix, skipSilence, spatial, dolby, equalizer, nerd, video, speed
        case theme, reduceMotion, reduceBlur, fullBleed, canvas, lyrics, lyricsSources
        case storage, clearSongs, clearImages
        case swipe, dontRepeat, hideVolume
        case discord, listenBrainz, lastFm
        case replay, genres, export, importData, listenTogether
        case update
        case precision, loudness, sharedFolder, cpu, musicOnly, models
        case performance, refreshRate, folder, localMusic, filter
        case songStatus, align, mesh
        // One row, one shape: added while auditing every page so that no two
        // rows on the same screen share a glyph, and each glyph names what its
        // setting does rather than the section it happens to sit in.
        case singleClick, smartSequence, mixOnSkip, loopMix, bestPart
        case videoKeep
        case artistSignature, lyricsPlayer, lyricsPreview, wordSynced
        case lyricsBlur, translationLanguage, totalDuration
        case hideStatusBar, queueHistory, stopBackgrounded, stopOnClose
        case appLanguage, licenses
        case forgetFolder, showCached
        case matchSourceRate, bitPerfect, usbDac
        case scrobbleMinDuration, scrobbleAfter, scrobbleDelayCap, primaryArtist
    }

    var kind: Kind

    var body: some View {
        Image(systemName: symbol)
            .scaledFont(size: 18, weight: .medium)
            .foregroundStyle(Color.accentColor)
            .frame(width: 24, height: 24)
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch kind {
        case .person: "person.fill"
        case .listenAs: "person.2.fill"
        case .sources: "square.stack.3d.up.fill"
        case .wifi: "wifi"
        case .cellular: "antenna.radiowaves.left.and.right"
        case .download: "arrow.down.circle.fill"
        case .crossfade: "waveform"
        case .speed: "gauge.with.dots.needle.67percent"
        case .automix: "sparkles"
        case .skipSilence: "speaker.slash.fill"
        case .dolby: "hifispeaker.2.fill"
        case .spatial: "headphones"
        case .equalizer: "slider.vertical.3"
        case .nerd: "chart.bar.fill"
        case .video: "play.rectangle.fill"
        case .theme: "circle.lefthalf.filled"
        case .reduceMotion: "figure.walk.motion"
        case .reduceBlur: "circle.hexagongrid.fill"
        case .fullBleed: "arrow.up.left.and.arrow.down.right"
        case .canvas: "livephoto"
        case .lyrics: "text.alignleft"
        case .lyricsSources: "globe"
        case .storage: "internaldrive.fill"
        case .clearSongs: "trash.fill"
        case .clearImages: "photo.on.rectangle.angled"
        case .swipe: "text.line.first.and.arrowtriangle.forward"
        case .dontRepeat: "arrow.uturn.backward"
        case .hideVolume: "speaker.wave.2.fill"
        case .discord: "bubble.left.and.bubble.right.fill"
        case .listenBrainz: "cloud.fill"
        case .lastFm: "clock.arrow.circlepath"
        case .replay: "trophy"
        case .genres: "tag.fill"
        case .export: "square.and.arrow.up.fill"
        case .importData: "square.and.arrow.down.fill"
        // Two people and a sound wave, because the alternative — a single person —
        // reads as a profile picture and this row is not about a profile.
        case .listenTogether: "person.2.wave.2.fill"
        // An arrow down into a tray, which is what "a newer build is here" looks like
        // and is not the gear everybody expects an update row to be.
        case .update: "arrow.down.app.fill"
        case .precision: "waveform.path.ecg"
        case .loudness: "speaker.wave.3.fill"
        case .sharedFolder: "folder.fill.badge.plus"
        case .cpu: "cpu.fill"
        // A brain rather than a chip: this row is about what the analysis knows,
        // not about the hardware that runs it — `cpu` already sits one row above.
        case .models: "brain"
        case .musicOnly: "music.note"
        case .performance: "gauge.with.dots.needle.100percent"
        case .refreshRate: "display"
        case .folder: "folder.fill"
        case .localMusic: "music.note.list"
        case .filter: "line.3.horizontal.decrease.circle.fill"
        case .songStatus: "eye.slash.fill"
        case .align: "arrow.left.and.right"
        case .mesh: "paintbrush.pointed.fill"
        case .singleClick: "hand.tap"
        case .smartSequence: "shuffle"
        case .mixOnSkip: "forward.fill"
        case .loopMix: "repeat"
        case .bestPart: "star.fill"
        case .videoKeep: "film.stack"
        case .artistSignature: "signature"
        case .lyricsPlayer: "text.bubble"
        case .lyricsPreview: "eye.slash"
        case .wordSynced: "character.textbox"
        case .lyricsBlur: "aqi.medium"
        case .translationLanguage: "character.bubble"
        case .totalDuration: "clock"
        case .hideStatusBar: "rectangle.bottomthird.inset.filled"
        case .queueHistory: "clock.arrow.circlepath"
        case .stopBackgrounded: "pause.circle"
        case .stopOnClose: "power"
        case .appLanguage: "globe"
        case .licenses: "doc.text"
        case .forgetFolder: "folder.badge.minus"
        case .showCached: "music.note.list"
        case .matchSourceRate: "waveform"
        case .bitPerfect: "checkmark.seal.fill"
        case .usbDac: "cable.connector"
        case .scrobbleMinDuration: "timer"
        case .scrobbleAfter: "percent"
        case .scrobbleDelayCap: "hourglass"
        case .primaryArtist: "person.text.rectangle"
        }
    }
}
