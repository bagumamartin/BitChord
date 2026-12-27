import Foundation

// The O9 picture gate, with fake surfaces and scene values.
//
// Two rules are easy to get wrong and both were: a surface leaving is not the
// scene going inactive, and a surface appearing on a track without a videoId
// must clear the previous one. This pins both, plus the switch and the last
// surface leaving.
//
// Run: scripts/check-video-gating.sh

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

func videoSide(kbpsPerMegapixel: Double, musicVideoType: String?, renditions: [VideoRendition] = []) -> ResolvedVideoSide {
    let width = 1920
    let height = 1080
    let bitrate = Int((kbpsPerMegapixel * 1000 * Double(width * height) / 1_000_000).rounded())
    return ResolvedVideoSide(
        url: "https://example.invalid/video",
        width: width,
        height: height,
        itag: 137,
        mimeType: "video/mp4",
        codecs: "avc1.640028",
        bitrate: bitrate,
        headers: [:],
        availableVideoHeights: [1080],
        hasNParameter: false,
        clientName: "test",
        profileId: "test",
        musicVideoType: musicVideoType,
        renditions: renditions
    )
}

let lowMotionOMV = videoSide(kbpsPerMegapixel: 120, musicVideoType: "MUSIC_VIDEO_TYPE_OMV")
check("a low-bitrate OMV qualifies for search", lowMotionOMV.qualifiesAsSearchVideo(isOfficialMusicVideo: true),
      "\(Int(lowMotionOMV.kbpsPerMegapixel ?? 0)) kbps/MP")

let lowBitrateNonOMV = videoSide(kbpsPerMegapixel: 120, musicVideoType: nil)
check("a low-bitrate non-OMV does not qualify for search",
      !lowBitrateNonOMV.qualifiesAsSearchVideo(isOfficialMusicVideo: false),
      "\(Int(lowBitrateNonOMV.kbpsPerMegapixel ?? 0)) kbps/MP")

let unknownTypeOMV = videoSide(kbpsPerMegapixel: 120, musicVideoType: nil)
check("a low-bitrate side qualifies when the search row identifies its OMV type",
      unknownTypeOMV.qualifiesAsSearchVideo(isOfficialMusicVideo: true),
      "\(Int(unknownTypeOMV.kbpsPerMegapixel ?? 0)) kbps/MP")

let staticOMV = videoSide(kbpsPerMegapixel: 30, musicVideoType: "MUSIC_VIDEO_TYPE_OMV")
check("a static OMV qualifies for neither search nor counterpart",
      !staticOMV.qualifiesAsSearchVideo(isOfficialMusicVideo: true) && !staticOMV.qualifiesAsCounterpartVideo(),
      "\(Int(staticOMV.kbpsPerMegapixel ?? 0)) kbps/MP")

var gate = VideoSurfaceState()
gate.setEnabled(true)

gate.surfaceAppeared(videoId: "A")
gate.surfaceAppeared(videoId: "A")
check("two surfaces on a video track allow a request", gate.canRequest && gate.surfaces == 2)

gate.surfaceDisappeared()
check("closing one surface keeps the other's picture", gate.canRequest, "surfaces \(gate.surfaces)")
check("a surface leaving does not change the scene state", gate.active)

gate.setActive(false)
check("a backgrounded app stops requests", !gate.canRequest)
gate.surfaceDisappeared()
check("the last surface leaving does not re-activate the scene", !gate.active && !gate.canRequest)
gate.setActive(true)
check("returning to the foreground with no surface still stops", !gate.canRequest)

gate.surfaceAppeared(videoId: "A")
// A second surface joining mid-transition passes nil: it must not clobber
// the id and make the gate stop or re-resolve.
gate.surfaceAppeared(videoId: nil)
check("a second surface passing nil does not clobber the track",
      gate.trackId == "A" && gate.canRequest, "track \(gate.trackId ?? "nil")")
gate.surfaceDisappeared()
gate.surfaceDisappeared()
// The first surface appearing on a file still clears the previous video id.
gate.surfaceAppeared(videoId: nil)
check("a surface appearing on a file clears the previous video id",
      gate.trackId == nil && !gate.canRequest, "track \(gate.trackId ?? "nil")")

gate.setTrack("B")
check("a video track set explicitly allows a request", gate.canRequest)
gate.setEnabled(false)
check("the switch off stops requests", !gate.canRequest)
gate.setEnabled(true)
check("the switch on allows a request again", gate.canRequest)

gate.setTrack("")
check("an empty video id is not a request", !gate.canRequest)

// --- One-shot auto video from a dedicated VIDEO shelf tap ---

var auto = VideoSurfaceState()
auto.surfaceAppeared(videoId: nil)
check("a fresh gate with no switch and no request stops", !auto.canRequest)

// Tapping a VIDEO shelf card sets the one-shot before the track arrives.
auto.requestAutoVideo("V1")
check("a one-shot alone does not open the gate (no track yet)", !auto.canRequest)

// The surface mounts before the load finishes: nil must not clear the request.
auto.surfaceAppeared(videoId: nil)
check("a surface mounting on nil keeps the one-shot", auto.autoVideoId == "V1")

// The track arrives: the one-shot matches and opens the gate with the switch off.
auto.setTrack("V1")
check("the one-shot track opens the gate with the switch off", auto.canRequest)

// A different track clears the one-shot and closes the gate.
auto.setTrack("V2")
check("the next song clears the one-shot", auto.autoVideoId == nil && !auto.canRequest)

// The switch off also clears a pending one-shot.
auto.requestAutoVideo("V3")
auto.setTrack("V3")
check("a one-shot opens the gate for its track", auto.canRequest)
auto.setEnabled(true)
auto.setEnabled(false)
check("turning the switch off clears the one-shot", auto.autoVideoId == nil && !auto.canRequest)

// A surface appearing on a different track clears the one-shot — but only
// the first surface: a second one joining must not clobber the gate.
auto.requestAutoVideo("V4")
auto.surfaceAppeared(videoId: "V5")
check("a second surface on a different track does not clear the one-shot", auto.autoVideoId == "V4")
auto.surfaceDisappeared()
auto.surfaceDisappeared()
auto.surfaceDisappeared()
auto.requestAutoVideo("V4")
auto.surfaceAppeared(videoId: "V5")
check("the first surface on a different track clears the one-shot", auto.autoVideoId == nil)

auto.requestAutoVideo("local-transition")
auto.setTrack("local-transition")
auto.setTrack(nil)
check("a local track ends an active shelf video", auto.autoVideoId == nil)

// With the switch on, the one-shot is irrelevant — the gate stays open.
auto.setEnabled(true)
auto.requestAutoVideo("V6")
auto.setTrack("V6")
check("the switch on keeps the gate open regardless of the one-shot", auto.canRequest)
auto.setTrack("V7")
check("the switch on keeps the gate open after the one-shot track ends", auto.canRequest)

var station = VideoSurfaceState()
station.requestAutoVideo("live")
station.resolvingId = "live"
station.surfaceAppeared(videoId: "live")
check("station awaits source even with a visible picture request", station.awaitingSource && station.canRequest)
station.setTrack("other")
check("an abandoned resolution cannot hold another track", !station.awaitingSource)
station.setTrack("live")
station.resolvingId = nil
check("resolved playback releases the video gate", !station.awaitingSource)

// --- Renditions: the adaptive ladder and the quality choice ---

func rendition(_ height: Int, bitrate: Int) -> VideoRendition {
    VideoRendition(url: "https://example.invalid/\(height)", width: height * 16 / 9, height: height,
                   itag: 100 + height, codecs: "avc1.4d401f", bitrate: bitrate)
}

let ladder = [rendition(1080, bitrate: 2_800_000), rendition(480, bitrate: 1_200_000), rendition(360, bitrate: 700_000)]
let ladderSide = videoSide(kbpsPerMegapixel: 120, musicVideoType: "MUSIC_VIDEO_TYPE_OMV", renditions: ladder)

check("qualities are the rendition heights, tallest first",
      ladderSide.qualityHeights == [1080, 480, 360], "\(ladderSide.qualityHeights)")
check("a side with one rendition offers no quality choice",
      videoSide(kbpsPerMegapixel: 120, musicVideoType: nil, renditions: [rendition(1080, bitrate: 1)]).qualityHeights.isEmpty)
check("a side with no renditions offers no quality choice",
      videoSide(kbpsPerMegapixel: 120, musicVideoType: nil).qualityHeights.isEmpty)

check("the start variant is the one closest to 480p",
      ladderSide.startRendition(maxHeight: nil)?.height == 480)
check("the start variant respects the cap",
      ladderSide.startRendition(maxHeight: 360)?.height == 360)
check("the start variant falls back to the smallest when none fits the cap",
      ladderSide.startRendition(maxHeight: 200)?.height == 360)
check("the best single rendition is the highest bitrate within the cap",
      ladderSide.bestRendition(maxHeight: 480)?.height == 480)
check("the best single rendition is uncapped without a cap",
      ladderSide.bestRendition(maxHeight: nil)?.height == 1080)

// --- Automatic opens at what the place it is drawn in needs and the line carries ---
do {
    let full = [(1080, 4_000_000), (720, 2_200_000), (480, 1_100_000), (360, 600_000), (240, 250_000), (144, 100_000)]
        .map { rendition($0.0, bitrate: $0.1) }
    func plan(_ pixels: Int, _ mbps: Double, cap: Int? = nil, held: Int? = nil) -> VideoQualityPlan? {
        VideoQualityPlan.make(full, maxHeight: cap, heldHeight: held, pixels: pixels, bitsPerSecond: mbps * 1_000_000)
    }
    func heights(_ plan: VideoQualityPlan?) -> [Int] { plan?.renditions.map(\.height) ?? [] }
    check("a Mac window on a fast line opens at 1080p and stays there",
          plan(1100, 40)?.startHeight == 1080 && heights(plan(1100, 40)) == [1080])
    check("a phone's card opens at 720p and can grow for full screen",
          plan(658, 40)?.startHeight == 720 && heights(plan(658, 40)) == [720, 1080])
    check("nothing measured yet opens at 720p with one step down",
          plan(1100, 0)?.startHeight == 720 && heights(plan(1100, 0)) == [480, 720, 1080])
    check("a slow line opens lower", plan(1100, 3)?.startHeight == 480)
    check("a line too slow for anything keeps every size",
          plan(1100, 0.1)?.startHeight == 144 && heights(plan(1100, 0.1)).count == 6)
    check("a metered cap holds", heights(plan(1100, 40, cap: 480)).max() == 480)
    check("a height picked by hand opens at it on any line",
          plan(300, 1, held: 1080)?.startHeight == 1080)
    let measured = VideoThroughput()
    measured.record(bytes: 1000, seconds: 0.001)
    check("a tiny file says nothing about the line", measured.bitsPerSecond == 0)
    measured.record(bytes: 5_000_000, seconds: 1)
    check("a real one does", measured.bitsPerSecond == 40_000_000)
    measured.ranDry(at: 2_000_000)
    check("running dry lowers it", measured.bitsPerSecond == 2_000_000)
}

// --- A held quality leads the ladder; the 480p-first order is only Automatic ---

check("a held height leads the ordered variants",
      ResolvedVideoSide.orderedVariants(ladder, maxHeight: nil, heldHeight: 1080).map { $0.height } == [1080, 480, 360])
check("lower variants follow the held one as fallback",
      ResolvedVideoSide.orderedVariants(ladder, maxHeight: nil, heldHeight: 1080).dropFirst().allSatisfy { $0.height < 1080 })
check("a held height within the cap leads and the cap still filters",
      ResolvedVideoSide.orderedVariants(ladder, maxHeight: 480, heldHeight: 480).map { $0.height } == [480, 360])
check("Automatic still starts near 480p",
      ResolvedVideoSide.orderedVariants(ladder, maxHeight: nil, heldHeight: nil).first?.height == 480)
check("the start rendition takes the held height",
      ladderSide.startRendition(maxHeight: nil, heldHeight: 1080)?.height == 1080)
check("the start rendition without a held height stays near 480p",
      ladderSide.startRendition(maxHeight: nil)?.height == 480)
check("the first variant takes the held height",
      ladderSide.firstVariant(maxHeight: nil, heldHeight: 1080)?.height == 1080)

// --- The remembered no: a completed empty search answers a later tap at once ---
// (A failed request is never remembered — that distinction lives in
// VideoPlayback's pick, which this script does not compile.)

var negative = VideoNegativeCache()
let t0 = Date()
negative.remember("A", at: t0)
check("a remembered no answers the track", negative.contains("A", at: t0))
check("an unknown track has no remembered no", !negative.contains("B", at: t0))
check("a remembered no is still fresh after 19 minutes",
      negative.contains("A", at: t0.addingTimeInterval(19 * 60)))
check("a remembered no expires after 20 minutes",
      !negative.contains("A", at: t0.addingTimeInterval(20 * 60 + 1)))
negative.remember("A", at: t0.addingTimeInterval(30 * 60))
check("remembering again refreshes the answer",
      negative.contains("A", at: t0.addingTimeInterval(30 * 60 + 60)))

var evict = VideoNegativeCache()
for i in 0..<33 { evict.remember("T\(i)", at: t0.addingTimeInterval(Double(i))) }
check("the cache evicts the oldest beyond its capacity",
      !evict.contains("T0", at: t0.addingTimeInterval(100)) && evict.contains("T32", at: t0.addingTimeInterval(100)))

// --- Warming gate: requires explicit video intent, open player, active scene, track with videoId ---

var warm = VideoSurfaceState()
check("no surface means no warming", !warm.canWarm)
warm.setEnabled(false)
warm.surfaceAppeared(videoId: "A")
check("a thumbnail alone never warms", !warm.canWarm)
warm.playerOpened()
check("an open player never warms when video switch is off", !warm.canWarm && !warm.canRequest)
warm.setEnabled(true)
check("an open player on a track warms when video switch is on", warm.canWarm && warm.canRequest)
warm.setActive(false)
check("an inactive scene stops warming", !warm.canWarm)
warm.setActive(true)
warm.surfaceDisappeared()
check("the last surface leaving stops warming", !warm.canWarm)
warm.surfaceAppeared(videoId: "A")
warm.playerClosed()
check("closing the player stops warming", !warm.canWarm)
warm.playerOpened()
warm.surfaceDisappeared()
warm.surfaceAppeared(videoId: nil)
check("a track without a videoId does not warm", !warm.canWarm)

print(failures == 0 ? "\nall \(checks) checks passed" : "\n\(failures) of \(checks) checks FAILED")
exit(failures == 0 ? 0 : 1)
