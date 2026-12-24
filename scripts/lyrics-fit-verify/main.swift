import Foundation

// Runs the app's own lyric listening code over WAV files and writes what the
// native aligner takes, so word times can be scored against songs whose word
// times are known. See run.sh beside this file.

enum LyricsAudioAligner {
    struct Region: Sendable { var samples: [Float]; var sampleRate: Double; var startSeconds: Double }
    typealias Decode = @Sendable (_ startSeconds: Double, _ durationSeconds: Double) -> Region?
}
enum MusicUnderstandingAnalyzer { static let isBackgrounded = false }
actor AnalysisTurns {
    static let shared = AnalysisTurns()
    func hurry(_ id: UUID) {}
    static func take<T: Sendable>(id: UUID, _ job: @Sendable () async -> T) async -> T { await job() }
}
final class PlaybackDebugLog: Sendable {
    static let shared = PlaybackDebugLog()
    func record(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
}
enum AutomixModelStore { enum ModelSpec { static let lyricsCompiledName = "LyricTiming.mlmodelc" } }

struct Line: Decodable { var t: Int64; var words: [String]?; var text: String? }

@main
enum Verify {
    /// Arguments: <output folder> then pairs of <wav> <lines.json>.
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let out = URL(fileURLWithPath: arguments[0])
        UserDefaults.standard.register(defaults: [LyricModelFile.switchKey: true])
        guard let alphabet = await LyricListener.shared.letters() else { print("no model"); exit(1) }
        for pair in stride(from: 1, to: arguments.count - 1, by: 2) {
            let wav = URL(fileURLWithPath: arguments[pair])
            let raw = try Data(contentsOf: wav)
            // afconvert pads its header to 4096 bytes: find the data chunk.
            let start = raw.range(of: Data("data".utf8))!.upperBound + 4
            let samples = raw[start...].withUnsafeBytes { bytes in
                (0..<bytes.count / 2).map {
                    Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768
                }
            }
            let source = try JSONDecoder().decode([Line].self, from: Data(contentsOf: URL(fileURLWithPath: arguments[pair + 1])))
            let lyric = LyricLetters(lines: source.enumerated().map { index, line in
                .init(index: index, background: false, startMs: line.t,
                      words: line.words ?? LyricLetters.words(in: line.text ?? ""))
            }, alphabet: alphabet)
            let began = Date()
            let hearing = await LyricListener.shared.hear(
                lyric.columns, durationSeconds: Double(samples.count) / 16000, soon: true, decode: { from, length in
                let first = min(samples.count, Int(from * 16000))
                return .init(samples: Array(samples[first..<min(samples.count, first + Int(length * 16000))]),
                             sampleRate: 16000, startSeconds: from)
            })
            guard let hearing else { print("\(wav.lastPathComponent): not heard"); continue }
            let name = wav.deletingPathExtension().lastPathComponent
            try hearing.values.write(to: out.appendingPathComponent(name + ".bin"))
            func row(_ values: [some CustomStringConvertible]) -> String { values.map(\.description).joined(separator: " ") }
            let text = [String(hearing.columns), row(lyric.letters), row(lyric.letterWords), row(lyric.wordLines),
                        row(lyric.lines.map(\.startMs)), lyric.lines.flatMap(\.words).joined(separator: " ")]
            try (text.joined(separator: "\n") + "\n").write(
                to: out.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
            print(String(format: "%@: %.0f s of song in %.1f s", name, Double(samples.count) / 16000, Date().timeIntervalSince(began)))
        }
    }
}
