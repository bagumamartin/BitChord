import Foundation

@main
enum LyricLettersTests {
    static func main() {
        func expect(_ got: [String], _ want: [String]) {
            guard got == want else { print("got \(got), wanted \(want)"); exit(1) }
        }
        // Words are what is lit, so each has to be a piece of the line as written.
        expect(LyricLetters.words(in: "Nzena nzena, nze"), ["Nzena", "nzena,", "nze"])
        expect(LyricLetters.words(in: "きっと flavorがした"), ["きっ", "と", "flavor", "が", "し", "た"])
        expect(LyricLetters.words(in: "是不是我?"), ["是", "不", "是", "我?"])
        expect(LyricLetters.words(in: "떠나가 하루"), ["떠나가", "하루"])
        let thai = LyricLetters.words(in: "ลมอ่อนพัดโชยมา")
        guard thai.count > 2, thai.joined() == "ลมอ่อนพัดโชยมา" else { print("thai \(thai)"); exit(1) }
        for line in ["是不是我?", "ลมอ่อนพัดโชยมา", "Je veux d'l'amour", "想你 baby 想你"] {
            let text = LyricLetters.text(LyricLetters.words(in: line))
            guard text.filter({ $0 != " " }) == line.filter({ $0 != " " }) else { print("\(line) -> \(text)"); exit(1) }
        }
        guard LyricLetters.text(LyricLetters.words(in: "想你 baby")) == "想你 baby" else { print("spacing"); exit(1) }

        // One letter listens to every way the model writes it.
        let alphabet = LyricAlphabet(tokens: ["<s>", "<pad>", " ", "e", "E", "é", "k", "я", "か", "が", "ا"])
        guard alphabet.gap == [2], alphabet.letters(of: "É!") == [[3, 4, 5]], alphabet.letters(of: "2").isEmpty,
              alphabet.letters(of: "か") == [[8]], alphabet.letters(of: "が") == [[9]] else { print("alphabet"); exit(1) }
        // A script the model does not know is spelled in Latin.
        guard !alphabet.letters(of: "κε").isEmpty else { print("latin"); exit(1) }

        let lyric = LyricLetters(lines: [
            .init(index: 0, background: false, startMs: 0, words: ["ek", "2"]),
            .init(index: 1, background: true, startMs: 900, words: ["ke"]),
        ], alphabet: alphabet)
        guard lyric.columns == [[0], [2], [3, 4, 5], [6]], lyric.letters == [2, 3, 3, 2],
              lyric.letterWords == [0, 0, 2, 2], lyric.wordLines == [0, 0, 1] else { print("lyric \(lyric)"); exit(1) }
        print("lyric letters checks passed")
    }
}
