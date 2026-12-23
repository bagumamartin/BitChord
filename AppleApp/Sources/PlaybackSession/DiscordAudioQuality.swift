import Foundation

/// The optional audio line shown on BitChord's Discord activity card.
///
/// Port of upstream `data/discord/DiscordAudioQuality.kt`. Only premium
/// formats earn a line. The values are the decoder's measured figures from
/// the engine's nerd stats, never the quality a source merely advertised, so
/// a lossy fallback cannot continue calling itself Lossless on Discord.
enum DiscordAudioQuality {
    /// Discord caps each activity text field at 128 characters.
    private static let textLimit = 128

    /// The quality line for the currently playing stream, or nil when the
    /// stream is ordinary lossy audio or nothing is known about it.
    static func line(codec: String?, bitrateKbps: UInt, sampleRateHz: UInt, channels: UInt, bitDepth: UInt) -> String? {
        guard let codec, !codec.isEmpty else { return nil }

        let quality: String
        if isDolbyAtmosMime(codec) {
            quality = "◗◖ Dolby Atmos"
        } else if isLosslessMime(codec) {
            quality = isHiRes(bitDepth: bitDepth, sampleRateHz: sampleRateHz) ? "Hi-Res Lossless" : "Lossless"
        } else {
            return nil
        }

        var parts: [String] = [quality]
        if let label = codecLabel(codec) { parts.append(label) }
        if bitrateKbps > 0 { parts.append("\(bitrateKbps) kbps") }
        if bitDepth > 0 { parts.append("\(bitDepth)-bit") }
        if sampleRateHz > 0 {
            if let mhz = megahertzLabel(sampleRateHz) {
                parts.append(mhz)
            } else {
                let khz = String(format: "%.1f", Double(sampleRateHz) / 1000.0)
                parts.append("\(khz.hasSuffix(".0") ? String(khz.dropLast(2)) : khz) kHz")
            }
        }
        if channels > 0 {
            switch channels {
            case 1: parts.append("Mono")
            case 2: parts.append("Stereo")
            default: parts.append("\(channels) ch")
            }
        }

        let joined = parts.joined(separator: " · ")
        return String(joined.prefix(textLimit)).trimmingCharacters(in: .whitespaces)
    }

    /// Whether the mime type names a bit-exact codec.
    static func isLosslessMime(_ mimeType: String?) -> Bool {
        guard let mimeType else { return false }
        let lower = mimeType.lowercased()
        // Both a MIME type and the engine's own names: "FLAC", "PCM", "DSD64".
        return lower.hasSuffix("flac") || lower.hasSuffix("alac") || lower.hasSuffix("raw")
            || lower == "pcm" || lower == "pcm float" || isDSD(lower)
    }

    private static func isDSD(_ lower: String) -> Bool {
        lower.hasPrefix("dsd") || lower.hasPrefix("audio/dsd")
    }

    /// Dolby Atmos, which the player reports only as E-AC-3 JOC. Plain E-AC-3 is
    /// Dolby Digital Plus and is not called Atmos here or on the player's badge.
    /// Deliberately distinct from lossless.
    static func isDolbyAtmosMime(_ mimeType: String?) -> Bool {
        guard let mimeType else { return false }
        let lower = mimeType.lowercased()
        return lower.hasSuffix("eac3-joc")
    }

    /// Whether this is better than CD quality — past 16-bit or past 48kHz.
    static func isHiRes(bitDepth: UInt, sampleRateHz: UInt) -> Bool {
        bitDepth > 16 || sampleRateHz > 48_000
    }

    /// A rate of a megahertz or more, as DSD's are named: 2822400 -> "2.8224 MHz".
    /// Nil below that, where each caller keeps its own kHz wording.
    static func megahertzLabel(_ hz: UInt) -> String? {
        guard hz >= 1_000_000 else { return nil }
        let mhz = Decimal(hz) / Decimal(1_000_000)
        let ns = mhz as NSDecimalNumber
        // Strip trailing zeros the way Kotlin's stripTrailingZeros does.
        var s = ns.stringValue
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return "\(s) MHz"
    }

    /// The short codec name Discord shows, e.g. "FLAC", "E-AC-3 JOC", "DSD64".
    static func codecLabel(_ mimeType: String?) -> String? {
        guard let mimeType else { return nil }
        let lower = mimeType.lowercased()
        if lower.hasSuffix("flac") { return "FLAC" }
        if lower.hasSuffix("opus") { return "Opus" }
        if lower.hasSuffix("mp4a-latm") || lower.hasSuffix("aac") { return "AAC" }
        if lower.hasSuffix("mpeg") || lower.hasSuffix("mp3") { return "MP3" }
        if lower.hasSuffix("alac") { return "ALAC" }
        if lower.hasSuffix("raw") { return "PCM" }
        if isDSD(lower) {
            return mimeType.split(separator: "/").last.map { $0.uppercased() }
        }
        if lower.hasSuffix("vorbis") { return "Vorbis" }
        if lower.hasSuffix("eac3-joc") { return "E-AC-3 JOC" }
        if lower.hasSuffix("eac3") { return "E-AC-3" }
        if lower.hasSuffix("ac4") { return "AC-4" }
        if mimeType.contains("/") {
            return mimeType.split(separator: "/").last.map { $0.uppercased() }
        }
        return mimeType.uppercased()
    }
}
