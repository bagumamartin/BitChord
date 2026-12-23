import Foundation

func badge(_ codec: String, _ kbps: Int = 0, depth: Int = 16, rate: Int = 48000,
           lossless: Bool = false, racing: Bool = false) -> String? {
    PlaybackQualityBadge.resolve(codec: codec, kbps: kbps, depth: depth, rate: rate,
        source: "YouTube", dsd: nil, lossless: lossless, searching: racing)?.title
}
precondition(badge("Opus", 255, racing: true) == "YouTube · Opus")
precondition(badge("AAC", 256, racing: true) == "High quality")
precondition(badge("FLAC", 900, lossless: true, racing: true) == "Lossless")
precondition(badge("ALAC", depth: 24, lossless: true) == "Hi-Res Lossless")
precondition(badge("FLAC", rate: 96000, lossless: true) == "Hi-Res Lossless")
precondition(badge("Live HLS", racing: true) == "Live HLS")
precondition(badge("E-AC-3 JOC", 768) == "Dolby Atmos")
precondition(badge("E-AC-3", 768) != "Dolby Atmos")
precondition(badge("", racing: true) == "Upgrading Quality")
func state(_ codec: String, lossless: Bool = false, racing: Bool = false, upgraded: Bool = false) -> PlaybackQualityBadge? {
    PlaybackQualityBadge.resolve(codec: codec, kbps: 128, depth: 16, rate: 44100, source: "YouTube",
        dsd: nil, lossless: lossless, searching: racing, upgraded: upgraded)
}
// A search is shown beside the measured format, never in place of it.
precondition(state("AAC", racing: true)?.title == "YouTube · AAC")
precondition(state("AAC", racing: true)?.activity == "Finding better quality")
precondition(state("AAC")?.activity == nil)
precondition(state("FLAC", lossless: true, racing: true)?.activity == nil)
precondition(state("Live HLS", racing: true)?.activity == nil)
precondition(state("FLAC", lossless: true, upgraded: true)?.activity == "Upgraded")
precondition(state("", racing: true)?.activity == nil)
print("Quality badge checks passed")
