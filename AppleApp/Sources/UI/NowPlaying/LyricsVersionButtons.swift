import SwiftUI
import BitChordShared

/// Romanize and translate, at the two foot corners of the lyrics.
///
/// The first tap fetches a version and shows it under the original words; the
/// next hides it. Holding the translate button picks the language.
struct LyricsVersionButtons: View {
    let translator: LyricsTranslator
    let trackId: String
    /// Empty while there is nothing to translate.
    let lines: [LyricLineDto]
    @State private var choosingLanguage = false

    var body: some View {
        HStack {
            button(.romanize, symbol: "globe", label: String(localized: "Romanize Lyrics"))
            Spacer()
            button(.translate, symbol: "translate", label: String(localized: "Translate Lyrics"))
                .contextMenu {
                    Button("Choose Language…", systemImage: "character.bubble") { choosingLanguage = true }
                }
                .accessibilityAction(named: "Choose Language") { choosingLanguage = true }
        }
        .padding(.horizontal, 6)
        .disabled(lines.isEmpty)
        .sheet(isPresented: $choosingLanguage) {
            LyricsLanguageSheet(translator: translator) {
                translator.languageChanged(trackId: trackId, lines: lines)
            }
        }
    }

    private func button(_ mode: LyricsTranslator.Mode, symbol: String, label: String) -> some View {
        let version = translator.version(mode)
        let on = translator.shown == mode
        var working = false, spent = lines.isEmpty
        switch version {
        case .working: working = true
        case .same: spent = true
        case .idle, .ready, .failed: break
        }
        return Button {
            Haptics.play(.tap)
            translator.toggle(mode, trackId: trackId, lines: lines)
        } label: {
            ZStack {
                if working {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: symbol)
                        .scaledFont(size: 16, weight: .semibold)
                        .foregroundStyle(on ? .black.opacity(0.85) : .white.opacity(spent ? 0.42 : 0.9))
                }
            }
            .frame(width: 36, height: 36)
            .background(.white.opacity(on ? 0.85 : 0), in: Circle())
            .chromeGlass(in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.2), value: on)
        .accessibilityLabel(on ? (mode == .translate ? String(localized: "Hide Translation") : String(localized: "Hide Romanization")) : label)
        .accessibilityAddTraits(on ? .isSelected : [])
        .help(label)
    }
}

/// The page the lyrics are about to fill, while they are looked up: bars where
/// the words will land and one band of light crossing them all together.
struct LyricsSkeleton: View {
    let fontSize: CGFloat
    /// Nothing sits under the page, so the bars run off the foot of the screen.
    var reachesBottom = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A line of the song per entry, a wrapped row per fraction of the width.
    private static let verses: [[CGFloat]] = [
        [0.86, 0.48], [0.94], [0.78, 0.9, 0.36], [0.62], [0.9, 0.55], [0.82, 0.44], [0.7],
    ]
    private static let period = 1.6

    var body: some View {
        // Enough bars for any height, cut where the page ends.
        GeometryReader { page in
            let bars = bars(filling: page.size.height)
            Color.clear
                .overlay(alignment: .top) {
                    bars.foregroundStyle(.white.opacity(0.12))
                        .overlay {
                            if !reduceMotion { sweep.mask(alignment: .top) { bars } }
                        }
                        .padding(.top, 20)
                        .padding(.horizontal, 2 + LyricStyle.rowInset)
                }
                .mask { LyricsEdgeFade(foot: reachesBottom ? 0 : 44) }
        }
        .ignoresSafeArea(.container, edges: reachesBottom ? .bottom : [])
        .accessibilityElement()
        .accessibilityLabel("Looking for lyrics")
    }

    private func bars(filling height: CGFloat) -> some View {
        let rows = CGFloat(Self.verses.joined().count), verses = CGFloat(Self.verses.count)
        let song = fontSize * (rows * 0.8 + (rows - verses) * 0.36 + verses * 0.75)
        let count = Self.verses.count * max(1, Int((height / max(song, 1)).rounded(.up)))
        return VStack(alignment: .leading, spacing: fontSize * 0.75) {
            ForEach(0..<count, id: \.self) { index in
                let verse = Self.verses[index % Self.verses.count]
                VStack(alignment: .leading, spacing: fontSize * 0.36) {
                    ForEach(verse.indices, id: \.self) { row in
                        GeometryReader { geometry in
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .frame(width: geometry.size.width * verse[row])
                        }
                        .frame(height: fontSize * 0.8)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sweep: some View {
        GeometryReader { geometry in
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let phase = time.truncatingRemainder(dividingBy: Self.period) / Self.period
                let band = geometry.size.width * 0.5
                LinearGradient(colors: [.clear, .white.opacity(0.2), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: band)
                    .offset(x: -band + (geometry.size.width + band) * phase)
            }
        }
    }
}

/// Lets the words fade out at the top and foot of the page, where a hard edge
/// used to cut through a line.
struct LyricsEdgeFade: View {
    var foot: CGFloat = 44

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 20)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: foot)
        }
    }
}
