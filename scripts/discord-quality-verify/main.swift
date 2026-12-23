import Foundation

// The Discord audio-quality line, asked directly against every case in
// upstream's DiscordAudioQualityTest.kt. A bug here is invisible until
// somebody looks at their Discord profile and sees "Lossless" over a lossy
// fallback — so the line is compiled from the app's own source and asked
// here, the same way scripts/check-transport.sh asks the load gate.

var failures = 0
var checks = 0

func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    checks += 1
    if ok {
        print("  ok   \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    } else {
        failures += 1
        print("  FAIL \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

func expectLine(_ label: String, codec: String?, kbps: UInt, rate: UInt, channels: UInt, depth: UInt, _ want: String?) {
    let got = DiscordAudioQuality.line(codec: codec, bitrateKbps: kbps, sampleRateHz: rate, channels: channels, bitDepth: depth)
    check(label, got == want, got == want ? "" : "got \(got ?? "nil"), want \(want ?? "nil")")
}

print("discord audio quality: the presence card's third line")

// ---- hi-res lossless: measured specs separated by center dots -----------------

expectLine(
    "hi-res FLAC names every measured spec",
    codec: "audio/flac", kbps: 4608, rate: 96000, channels: 2, depth: 24,
    "Hi-Res Lossless · FLAC · 4608 kbps · 24-bit · 96 kHz · Stereo"
)

// ---- CD-quality lossless keeps known specs only -------------------------------

expectLine(
    "CD-quality ALAC omits unknown channels",
    codec: "audio/alac", kbps: 1411, rate: 44100, channels: 0, depth: 16,
    "Lossless · ALAC · 1411 kbps · 16-bit · 44.1 kHz"
)

// ---- Dolby Atmos includes immersive codec and channels -------------------------

expectLine(
    "Dolby Atmos names the immersive codec and channel count",
    codec: "audio/eac3-joc", kbps: 768, rate: 48000, channels: 6, depth: 0,
    "◗◖ Dolby Atmos · E-AC-3 JOC · 768 kbps · 48 kHz · 6 ch"
)

// ---- ordinary lossy audio has no quality line ----------------------------------

expectLine(
    "ordinary Opus has no line",
    codec: "audio/opus", kbps: 160, rate: 48000, channels: 2, depth: 0,
    nil
)
expectLine(
    "no codec at all has no line",
    codec: nil, kbps: 0, rate: 0, channels: 0, depth: 0,
    nil
)

// ---- DSD names the rate in megahertz -------------------------------------------

expectLine(
    "DSD64 names its rate in MHz",
    codec: "audio/dsd64", kbps: 5644, rate: 2_822_400, channels: 2, depth: 0,
    "Hi-Res Lossless · DSD64 · 5644 kbps · 2.8224 MHz · Stereo"
)

// ---- megahertzLabel -------------------------------------------------------------

check(
    "megahertzLabel: 45158400 Hz → 45.1584 MHz",
    DiscordAudioQuality.megahertzLabel(45_158_400) == "45.1584 MHz",
    DiscordAudioQuality.megahertzLabel(45_158_400) ?? "nil"
)
check(
    "megahertzLabel: below 1 MHz → nil",
    DiscordAudioQuality.megahertzLabel(192_000) == nil
)
check(
    "megahertzLabel: exactly 1 MHz → 1 MHz",
    DiscordAudioQuality.megahertzLabel(1_000_000) == "1 MHz",
    DiscordAudioQuality.megahertzLabel(1_000_000) ?? "nil"
)

// ---- codecLabel -----------------------------------------------------------------

check("codecLabel: flac → FLAC", DiscordAudioQuality.codecLabel("audio/flac") == "FLAC")
check("codecLabel: eac3-joc → E-AC-3 JOC", DiscordAudioQuality.codecLabel("audio/eac3-joc") == "E-AC-3 JOC")
check("codecLabel: dsd64 → DSD64", DiscordAudioQuality.codecLabel("audio/dsd64") == "DSD64")
check("codecLabel: alac → ALAC", DiscordAudioQuality.codecLabel("audio/alac") == "ALAC")
check("codecLabel: nil → nil", DiscordAudioQuality.codecLabel(nil) == nil)

// ---- isLosslessMime / isDolbyAtmosMime ------------------------------------------

check("isLosslessMime: flac", DiscordAudioQuality.isLosslessMime("audio/flac"))
check("isLosslessMime: alac", DiscordAudioQuality.isLosslessMime("audio/alac"))
check("isLosslessMime: dsd", DiscordAudioQuality.isLosslessMime("audio/dsd64"))
check("isLosslessMime: opus is not", !DiscordAudioQuality.isLosslessMime("audio/opus"))
check("isLosslessMime: nil is not", !DiscordAudioQuality.isLosslessMime(nil))
check("isDolbyAtmosMime: eac3-joc", DiscordAudioQuality.isDolbyAtmosMime("audio/eac3-joc"))
check("isDolbyAtmosMime: plain E-AC-3 is not", !DiscordAudioQuality.isDolbyAtmosMime("EAC3"))
check("isDolbyAtmosMime: flac is not", !DiscordAudioQuality.isDolbyAtmosMime("audio/flac"))

// ---- the names our own engine reports -----------------------------------------
// `codec_label` in native-core, the DSD reader's, and AppleDolbyRenderer's.

expectLine("engine: FLAC", codec: "FLAC", kbps: 900, rate: 44100, channels: 2, depth: 16,
           "Lossless · FLAC · 900 kbps · 16-bit · 44.1 kHz · Stereo")
expectLine("engine: a WAV file is PCM", codec: "PCM", kbps: 1411, rate: 44100, channels: 2, depth: 16,
           "Lossless · PCM · 1411 kbps · 16-bit · 44.1 kHz · Stereo")
expectLine("engine: DSD64", codec: "DSD64", kbps: 5645, rate: 2822400, channels: 2, depth: 1,
           "Hi-Res Lossless · DSD64 · 5645 kbps · 1-bit · 2.8224 MHz · Stereo")
expectLine("engine: Atmos", codec: "EAC3-JOC", kbps: 768, rate: 48000, channels: 6, depth: 0,
           "◗◖ Dolby Atmos · E-AC-3 JOC · 768 kbps · 48 kHz · 6 ch")
for lossy in ["Opus", "AAC", "MP3", "Vorbis", "EAC3", "AC3", "G.711 A-law", "Live HLS", "Unknown"] {
    expectLine("engine: \(lossy) has no line", codec: lossy, kbps: 256, rate: 48000, channels: 2, depth: 0, nil)
}

// ---- isHiRes ---------------------------------------------------------------------

check("isHiRes: 24-bit/96kHz", DiscordAudioQuality.isHiRes(bitDepth: 24, sampleRateHz: 96000))
check("isHiRes: 16-bit/44.1kHz is not", !DiscordAudioQuality.isHiRes(bitDepth: 16, sampleRateHz: 44100))
check("isHiRes: 16-bit/48kHz is not", !DiscordAudioQuality.isHiRes(bitDepth: 16, sampleRateHz: 48000))
check("isHiRes: 24-bit/44.1kHz", DiscordAudioQuality.isHiRes(bitDepth: 24, sampleRateHz: 44100))

// ---- 128-character cap ------------------------------------------------------------

// A line that would exceed Discord's 128-character text limit is trimmed.
let longLine = DiscordAudioQuality.line(
    codec: "audio/flac", bitrateKbps: 999999, sampleRateHz: 384000, channels: 8, bitDepth: 32
)
check(
    "line respects the 128-character Discord limit",
    longLine.map { $0.count <= 128 } ?? false,
    longLine.map { "\($0.count) chars" } ?? "nil"
)

print("")
if failures > 0 {
    print("\(failures) of \(checks) checks FAILED")
    exit(1)
}
print("all \(checks) checks passed")
