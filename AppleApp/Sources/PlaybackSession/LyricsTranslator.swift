import Foundation
import BitChordShared

/// Translation and romanisation of the lyric on screen.
///
/// Two separate actions, and the distinction is the whole point: a Japanese lyric
/// asked for *in English* is a translation, and the same lyric asked for *as
/// romaji* is a pronunciation. Offering one control for both produced requests
/// that could not be answered — a translation endpoint asked for a romanisation
/// returns a translation, which is the wrong answer presented confidently.
@MainActor
@Observable
final class LyricsTranslator {
    enum Mode: CaseIterable { case translate, romanize }

    struct Language: Identifiable, Hashable, Decodable {
        var code: String
        var name: String
        var romanizable: Bool
        var id: String { code }
    }

    enum Version {
        case idle
        case working
        case ready([LyricLineDto])
        /// Already in the target language, or already in Latin script.
        case same
        /// A failure or a language the endpoint lacks. Another tap asks again.
        case failed
    }

    private(set) var translation: Version = .idle
    private(set) var romanization: Version = .idle
    /// The version drawn under the original words, if any.
    private(set) var shown: Mode?
    /// What was last asked for, which is what the status line talks about.
    private(set) var asked: Mode?
    /// The name of the language last translated into.
    private(set) var targetName = ""

    /// Answers for a lyric that is no longer on screen are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var translated: [Language] = []

    func version(_ mode: Mode) -> Version { mode == .translate ? translation : romanization }

    /// The chosen version, line for line with the original.
    var translatedLines: [LyricLineDto]? {
        guard let shown, case .ready(let lines) = version(shown) else { return nil }
        return lines
    }

    /// Languages lyrics can be translated into, in the platform's own names.
    var languages: [Language] {
        loadLanguages()
        return translated.map {
            Language(
                code: $0.code,
                name: Locale.current.localizedString(forIdentifier: $0.code) ?? $0.name,
                romanizable: $0.romanizable
            )
        }
    }

    /// The language for a stored preference; blank follows the app's.
    func target(preferred: String) -> Language? {
        let app = UserDefaults.standard.string(forKey: "app_language") ?? ""
        let code = [preferred, app].first { !$0.isEmpty } ?? Locale.current.identifier
        let base = { (tag: String) in tag.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased() }
        let languages = languages
        return languages.first { $0.code.caseInsensitiveCompare(code) == .orderedSame }
            ?? languages.first { base($0.code) == base(code) }
            ?? languages.first { base($0.code) == "en" }
    }

    /// Whether any of the words are in a script that has a romanisation.
    func canRomanize(lines: [LyricLineDto]) -> Bool {
        lines.contains { line in
            line.text.unicodeScalars.contains { CharacterSet.letters.contains($0) && !isLatin($0) }
        }
    }

    /// Shows a version, hides it again, or fetches it the first time.
    func toggle(_ mode: Mode, trackId: String, lines: [LyricLineDto]) {
        asked = mode
        switch version(mode) {
        case .ready:
            shown = shown == mode ? nil : mode
        case .working, .same:
            break
        case .idle, .failed:
            if mode == .romanize, !canRomanize(lines: lines) { return set(mode, .same) }
            let preferred = UserDefaults.standard.string(forKey: "translation_language") ?? ""
            guard !lines.isEmpty, let target = target(preferred: preferred), let document = encode(lines) else {
                return set(mode, .failed)
            }
            if mode == .translate { targetName = target.name }
            set(mode, .working)
            let generation = generation
            let count = lines.count
            let callback = TranslationAdapter { status, body in
                Task { @MainActor in
                    guard self.generation == generation else { return }
                    switch status {
                    case "translated":
                        guard let decoded = self.decode(body), decoded.count == count else {
                            return self.set(mode, .failed)
                        }
                        self.set(mode, .ready(decoded))
                        // The last button pressed wins when both are out.
                        if self.asked == mode { self.shown = mode }
                    case "same": self.set(mode, .same)
                    default: self.set(mode, .failed)
                    }
                }
            }
            if mode == .translate {
                LyricsBridge.shared.translate(
                    trackId: trackId, linesJson: document, targetLanguageTag: target.code, callback: callback
                )
            } else {
                LyricsBridge.shared.romanize(
                    trackId: trackId, linesJson: document, targetLanguageTag: target.code, callback: callback
                )
            }
        }
    }

    /// Translates again, into the language just chosen.
    func languageChanged(trackId: String, lines: [LyricLineDto]) {
        reset()
        toggle(.translate, trackId: trackId, lines: lines)
    }

    private func set(_ mode: Mode, _ version: Version) {
        if mode == .translate { translation = version } else { romanization = version }
    }

    /// What the last button did, or nil when there is nothing to say.
    var status: String? {
        guard let asked else { return nil }
        let translating = asked == .translate
        switch version(asked) {
        case .idle: return nil
        case .working: return translating ? String(localized: "Translating to \(targetName)…") : String(localized: "Romanizing…")
        case .ready:
            guard shown == asked else { return nil }
            return translating ? String(localized: "Translated to \(targetName)") : String(localized: "Romanized")
        case .same: return translating ? String(localized: "Already in \(targetName)") : String(localized: "Already in Latin script")
        case .failed: return translating ? String(localized: "Couldn't translate these lyrics") : String(localized: "Couldn't romanize these lyrics")
        }
    }

    /// Back to the lyric as fetched.
    func reset() {
        generation += 1
        translation = .idle
        romanization = .idle
        shown = nil
        asked = nil
    }

    // MARK: - Plumbing

    private func loadLanguages() {
        guard translated.isEmpty,
              let data = LyricsBridge.shared.languagesJson().data(using: .utf8),
              let listing = try? JSONDecoder().decode(LanguageListing.self, from: data)
        else { return }
        translated = listing.translate
    }

    private struct LanguageListing: Decodable {
        let translate: [Language]
    }

    private func encode(_ lines: [LyricLineDto]) -> String? {
        let document = LineList(lines: lines.map { Line(from: $0) })
        guard let data = try? JSONEncoder().encode(document) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func decode(_ document: String) -> [LyricLineDto]? {
        guard let data = document.data(using: .utf8),
              let list = try? JSONDecoder().decode(LineList.self, from: data)
        else { return nil }
        return list.lines.map { $0.toModel() }
    }

    // MARK: - Wire shape

    /**
     * The lyric as it crosses the bridge.
     *
     * A mirror rather than making [LyricLineDto] itself `Codable`: that type is a
     * Kotlin class, and its properties are not Swift `Codable` — a synthesised
     * conformance would not compile, and a hand-written one on an imported type is
     * not possible. So the shape is restated here, in the two directions, and the
     * two can be compared at a glance.
     */
    private struct LineList: Codable {
        let lines: [Line]
    }

    private final class Line: Codable {
        var timeMs: Int64
        var text: String
        /// Absent, not empty, when a line has no word timings.
        var words: [Word]?
        var sungUntilMs: Int64?
        var background: Line?

        struct Word: Codable {
            var startMs: Int64
            var endMs: Int64
            var text: String
        }

        // A class rather than a struct because the nesting is genuinely recursive
        // — a few provider formats put a background vocal inside a background
        // vocal — and a Swift value type cannot contain itself, not even through
        // another struct. Bounding it at one level instead would have meant picking
        // a depth nobody agreed to.

        init(from line: LyricLineDto) {
            timeMs = line.timeMs
            text = line.text
            words = line.words.map {
                Word(startMs: $0.startMs, endMs: $0.endMs, text: $0.text)
            }
            sungUntilMs = line.sungUntilMs?.int64Value
            background = line.background.map { Line(from: $0) }
        }

        func toModel() -> LyricLineDto {
            LyricLineDto(
                timeMs: timeMs,
                text: text,
                words: (words ?? []).map {
                    LyricWordDto(startMs: $0.startMs, endMs: $0.endMs, text: $0.text)
                },
                sungUntilMs: sungUntilMs.map { KotlinLong(value: $0) },
                background: background?.toModel(),
                // Left on the default side deliberately. A translation is drawn
                // under its original and is looked up by index, so the side comes
                // from the original at display time — see `translatedLines`. It is
                // a property of who was singing, and only the original knows.
                alignment: LyricAlignment.start
            )
        }
    }

    /// Whether a scalar is a letter outside the Latin blocks.
    private func isLatin(_ scalar: Unicode.Scalar) -> Bool {
        (0x0041...0x007A).contains(scalar.value)
            || (0x00C0...0x00FF).contains(scalar.value)
            || (0x0100...0x024F).contains(scalar.value)
            || (0x1E00...0x1EFF).contains(scalar.value)
    }
}

private final class TranslationAdapter: TranslationCallback {
    private let handler: @Sendable (String, String) -> Void
    init(_ handler: @escaping @Sendable (String, String) -> Void) {
        self.handler = handler
    }
    func onResult(status: String, document: String, sourceLanguage: String, fromCache: Bool) {
        handler(status, document)
    }
}
