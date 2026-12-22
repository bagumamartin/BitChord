import Foundation

struct PlaybackQualityBadge: Equatable {
    let title: String
    let symbol: String
    var premium = false
    var searching = false
    /// This copy replaced a lesser one moments ago.
    var upgraded = false

    /// What is happening to the quality, apart from what is playing. The title
    /// stays the measured format throughout: a search is not a result.
    var activity: String? {
        if upgraded { return String(localized: "Upgraded") }
        // Nothing is measured yet, so the title already says it.
        return searching && title != Self.unmeasured ? String(localized: "Finding better quality") : nil
    }

    private static let unmeasured = String(localized: "Upgrading Quality")

    /// The measured badge, with the state of the search for a better copy.
    static func resolve(codec: String, kbps: Int, depth: Int, rate: Int, source: String?,
                        dsd: String?, lossless: Bool, searching: Bool, upgraded: Bool) -> Self? {
        var badge = resolve(codec: codec, kbps: kbps, depth: depth, rate: rate, source: source,
                            dsd: dsd, lossless: lossless, searching: searching)
        // A premium copy or a live broadcast has nothing better to wait for.
        if badge?.premium == false, codec.lowercased() != "live hls" { badge?.searching = searching }
        badge?.upgraded = upgraded
        return badge
    }

    static func resolve(codec: String, kbps: Int, depth: Int, rate: Int, source: String?,
                        dsd: String?, lossless: Bool, searching: Bool) -> Self? {
        if let dsd { return Self(title: dsd, symbol: "waveform", premium: true) }
        let name = codec.lowercased()
        if name.contains("atmos") || name.contains("joc") {
            return Self(title: "Dolby Atmos", symbol: "spatialaudio", premium: true)
        }
        if lossless {
            let high = depth > 16 || rate > 48_000
            return Self(title: high ? String(localized: "Hi-Res Lossless") : String(localized: "Lossless"), symbol: "waveform", premium: true)
        }
        if name == "live hls" { return Self(title: "Live HLS", symbol: "antenna.radiowaves.left.and.right") }
        if kbps >= 256 { return Self(title: String(localized: "High quality"), symbol: "headphones") }
        if codec.isEmpty && searching { return Self(title: unmeasured, symbol: "waveform", searching: true) }
        let title = [source, codec].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return title.isEmpty ? nil : Self(title: title, symbol: "headphones")
    }
}
