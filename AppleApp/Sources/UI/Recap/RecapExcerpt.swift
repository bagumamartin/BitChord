import Foundation

/// A short piece of a song, cut out of YouTube's fragmented MP4 without
/// fetching the rest: the head of the file, and the fragments that cover the
/// part wanted. Pure, so scripts/check-recap.sh can drive it.
enum RecapExcerpt {
    /// How much of a song a page can need, with room for a finger held on it.
    static let seconds = 40.0

    /// The fragments that cover `seconds` from the one containing `start`.
    static func pieces(of index: VideoSegmentIndex, from start: Double) -> ArraySlice<VideoSegmentIndex.Segment> {
        let segments = index.segments
        guard !segments.isEmpty else { return [] }
        let total = segments.reduce(0) { $0 + $1.seconds }
        // Never so late that the song runs out under the page.
        let wanted = max(0, min(start, total - seconds))
        var time = 0.0, first = 0
        while first < segments.count - 1, time + segments[first].seconds <= wanted {
            time += segments[first].seconds
            first += 1
        }
        var end = first, covered = 0.0
        while end < segments.count, covered < seconds {
            covered += segments[end].seconds
            end += 1
        }
        return segments[first..<end]
    }

    /// Head and fragments as a file of their own, whose clock starts at zero:
    /// each fragment says when it plays in the whole song, and a player would
    /// otherwise sit silent until then.
    static func file(head: Data, fragments: Data) -> Data {
        var bytes = [UInt8](fragments)
        var base: UInt64?
        walk(bytes, 0..<bytes.count, into: ["moof", "traf"]) { type, body in
            guard type == "tfdt", body.count >= 8 else { return }
            let wide = bytes[body.lowerBound] == 1
            let at = body.lowerBound + 4, width = wide ? 8 : 4
            guard at + width <= body.upperBound else { return }
            let time = (at..<at + width).reduce(UInt64(0)) { $0 << 8 | UInt64(bytes[$1]) }
            if base == nil { base = time }
            let shifted = time - min(time, base ?? 0)
            for i in 0..<width { bytes[at + i] = UInt8(truncatingIfNeeded: shifted >> (8 * UInt64(width - 1 - i))) }
        }
        return head + Data(bytes)
    }

    private static func walk(_ source: [UInt8], _ range: Range<Int>, into parents: Set<String>,
                             visit: (String, Range<Int>) -> Void) {
        var at = range.lowerBound
        while at + 8 <= range.upperBound {
            let size = (at..<at + 4).reduce(0) { $0 << 8 | Int(source[$1]) }
            let type = String(decoding: source[(at + 4)..<(at + 8)], as: UTF8.self)
            guard size >= 8, at + size <= range.upperBound else { return }
            let body = (at + 8)..<(at + size)
            if parents.contains(type) { walk(source, body, into: parents, visit: visit) } else { visit(type, body) }
            at += size
        }
    }
}
