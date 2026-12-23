import Foundation

/// The letters the acoustic model knows, as its output columns.
///
/// A lyric is typed the way people type: without accents, in either case, in
/// full-width forms. The model writes what it learned. So each letter listens
/// to every column that is the same letter, "e" to "e", "E", "é" and "ẹ".
struct LyricAlphabet: Sendable {
    static let silence = 0
    let gap: [Int]
    private let exact: [Unicode.Scalar: Int]
    private let family: [Unicode.Scalar: [Int]]

    /// `tokens` in column order, as shipped with the model.
    init(tokens: [String]) {
        var exact: [Unicode.Scalar: Int] = [:]
        var family: [Unicode.Scalar: [Int]] = [:]
        var gap: [Int] = []
        for (column, token) in tokens.enumerated() {
            if token == " " || token == "▁" { gap.append(column); continue }
            guard token.unicodeScalars.count == 1, let scalar = token.unicodeScalars.first,
                  Self.isLetter(scalar) else { continue }
            exact[scalar] = column
            family[Self.base(scalar), default: []].append(column)
        }
        self.gap = gap
        self.exact = exact
        self.family = family
    }

    /// The columns that stand for each letter of `text`; empty when it has none.
    func letters(of text: String) -> [[Int]] {
        let known = text.precomposedStringWithCompatibilityMapping.unicodeScalars.compactMap(columns(for:))
        if !known.isEmpty { return known }
        // A script the model has no letters for is spelled out in Latin.
        guard text.unicodeScalars.contains(where: Self.isLetter),
              let latin = text.applyingTransform(.toLatin, reverse: false) else { return [] }
        return latin.unicodeScalars.compactMap(columns(for:))
    }

    private func columns(for scalar: Unicode.Scalar) -> [Int]? {
        guard Self.isLetter(scalar) else { return nil }
        if let same = family[Self.base(scalar)] { return same }
        return exact[scalar].map { [$0] }
    }

    /// Letters and the vowel signs that are letters in Indic scripts; not
    /// digits, which are sung as words, and not punctuation.
    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .spacingMark, .nonspacingMark: true
        default: false
        }
    }

    /// Case and, where they are only spelling, accents removed. Japanese voicing
    /// marks and Indic signs are different sounds, so those scripts keep them.
    private static func base(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let lower = scalar.properties.lowercaseMapping.unicodeScalars.first ?? scalar
        switch lower.value {
        case 0x41...0x24F, 0x1E00...0x1EFF, 0x370...0x3FF, 0x1F00...0x1FFF:
            return String(lower).decomposedStringWithCanonicalMapping.unicodeScalars.first ?? lower
        case 0xAC00...0xD7A3:
            // A Korean syllable's last consonant is sung into the next one as
            // often as not, so it is the opening and the vowel that are matched.
            return Unicode.Scalar(lower.value - (lower.value - 0xAC00) % 28) ?? lower
        default:
            return lower
        }
    }
}

/// A lyric as the aligner takes it: its words in singing order, and the letters
/// each is made of.
struct LyricLetters: Sendable {
    /// A run of words sung as one line: a line of the lyric, or the second
    /// voice under it.
    struct Line: Sendable {
        let index: Int
        let background: Bool
        let startMs: Int64
        let words: [String]
    }

    private(set) var lines: [Line] = []
    /// The model's columns behind each column handed to the aligner; the first
    /// is silence and the second the gap between words.
    private(set) var columns: [[Int]]
    private(set) var letters: [UInt32] = []
    private(set) var letterWords: [UInt32] = []
    private(set) var wordLines: [UInt32] = []

    init(lines source: [Line], alphabet: LyricAlphabet) {
        columns = [[LyricAlphabet.silence], alphabet.gap]
        var known: [[Int]: UInt32] = [:]
        for line in source where !line.words.isEmpty {
            for word in line.words {
                for letter in alphabet.letters(of: word) {
                    let column = known[letter] ?? {
                        columns.append(letter)
                        known[letter] = UInt32(columns.count - 1)
                        return UInt32(columns.count - 1)
                    }()
                    letters.append(column)
                    letterWords.append(UInt32(wordLines.count))
                }
                wordLines.append(UInt32(lines.count))
            }
            lines.append(line)
        }
    }

    /// Some of the lines alone, over the same columns.
    func only(_ range: Range<Int>) -> LyricLetters {
        var part = self
        part.lines = Array(lines[range])
        let words = wordLines.indices.filter { range.contains(Int(wordLines[$0])) }
        let first = words.first ?? 0, last = first + words.count
        part.wordLines = words.map { wordLines[$0] - UInt32(range.lowerBound) }
        let kept = letters.indices.filter { letterWords[$0] >= first && letterWords[$0] < last }
        part.letters = kept.map { letters[$0] }
        part.letterWords = kept.map { letterWords[$0] - UInt32(first) }
        return part
    }

    /// The words of a line as they are shown and lit. Chinese and Japanese are
    /// written without spaces, so there each character is one. Thai, Lao, Khmer
    /// and Burmese are too, but their characters only read in groups, so those
    /// are cut into words with the system's dictionary.
    static func words(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).flatMap { word -> [String] in
            guard word.unicodeScalars.contains(where: isUnspaced) else { return [String(word)] }
            if word.unicodeScalars.contains(where: isGrouped) { return dictionaryWords(String(word)) }
            var out: [String] = []
            var open = false
            for character in word {
                let leads = character.unicodeScalars.first.map { isUnspaced($0) && !isTrailing($0) } ?? false
                let trails = character.unicodeScalars.first.map(isTrailing) ?? false
                if trails, !out.isEmpty {
                    out[out.count - 1].append(character)
                } else if leads {
                    out.append(String(character))
                    open = false
                } else if out.isEmpty || (isLatinStart(character) && !open) {
                    out.append(String(character))
                    open = true
                } else {
                    out[out.count - 1].append(character)
                }
            }
            return out
        }
    }

    /// Whether two neighbouring words are written with no space between them.
    static func joined(_ left: String, _ right: String) -> Bool {
        guard let last = left.unicodeScalars.last(where: { $0.properties.isAlphabetic }),
              let first = right.unicodeScalars.first(where: { $0.properties.isAlphabetic }) else { return false }
        return isUnspaced(last) && isUnspaced(first)
    }

    /// The words of a line as they are written.
    static func text(_ words: [String]) -> String {
        words.enumerated().reduce(into: "") { line, word in
            if word.offset > 0, !joined(words[word.offset - 1], word.element) { line += " " }
            line += word.element
        }
    }

    static func isUnspaced(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F,
             0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF: true
        default: false
        }
    }

    static func isSyllable(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7A3, 0xF900...0xFAFF: true
        default: false
        }
    }

    private static func isGrouped(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF: true
        default: false
        }
    }

    /// Every character is kept: what the dictionary leaves out, such as
    /// punctuation, stays with the word before it.
    private static func dictionaryWords(_ text: String) -> [String] {
        var starts: [String.Index] = []
        text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            starts.append(range.lowerBound)
        }
        guard !starts.isEmpty else { return [text] }
        starts[0] = text.startIndex
        return starts.indices.map {
            String(text[starts[$0]..<($0 + 1 < starts.count ? starts[$0 + 1] : text.endIndex)])
        }
    }

    /// Small kana and the long-vowel mark belong to the character before them.
    private static func isTrailing(_ scalar: Unicode.Scalar) -> Bool {
        "ぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮー々".unicodeScalars.contains(scalar)
    }

    private static func isLatinStart(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }
}
