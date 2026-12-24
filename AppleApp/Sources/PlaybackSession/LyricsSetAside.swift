import BitChordShared
import Foundation

/// Lyrics that turned out to be another song's.
///
/// Most sources find a lyric by the song's name, and names are shared. Once the
/// song has been heard and hardly a word of the lyric is in it, that source is
/// left out of this song's search and the next one is asked.
@MainActor
enum LyricsSetAside {
    private static let key = "lyrics_set_aside"
    private static let limit = 400
    /// What was set aside since launch, by song and source: the listener can
    /// still choose it.
    private static var lyrics: [String: [String: [LyricLineDto]]] = [:]

    /// The sources left out of a song's search.
    static func sources(for id: String) -> [String] {
        entries.filter { $0.first == id }.compactMap(\.last)
    }

    static func lines(for id: String, source: String) -> [LyricLineDto]? { lyrics[id]?[source] }

    /// Whether to look for another lyric than this one. Not when the listener
    /// chose it, when it was found by the video itself, or when a second source
    /// has the same words: then it is likelier the singing that is hard to hear.
    static func add(_ lines: [LyricLineDto], label: String?, for id: String) -> Bool {
        guard let label, let source = LyricsBridge.shared.titleMatchedSource(label: label),
              PlaybackController.storedProviderChoice(for: id) != source else { return false }
        if let others = lyrics[id], others.contains(where: {
            $0.key != source && LyricsBridge.shared.sameWords(one: $0.value, other: lines)
        }) {
            forget(id)
            return false
        }
        lyrics[id, default: [:]][source] = lines
        entries = Array((entries.filter { $0 != [id, source] } + [[id, source]]).suffix(limit))
        return true
    }

    static func forget(_ id: String) {
        lyrics[id] = nil
        if entries.contains(where: { $0.first == id }) { entries.removeAll { $0.first == id } }
    }

    private static var entries: [[String]] {
        get { UserDefaults.standard.array(forKey: key) as? [[String]] ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}
