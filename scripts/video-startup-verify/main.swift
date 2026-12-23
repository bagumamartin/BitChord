import Foundation
import AVFoundation
import QuartzCore

// Only logging and the unrelated app-wide owner are stubbed. The controller,
// resource loader, network delivery, segment parser and AVPlayer are production.
final class PlaybackDebugLog: @unchecked Sendable {
    static let shared = PlaybackDebugLog()
    private let lock = NSLock()
    private var lines: [String] = []
    private var t0: CFTimeInterval?
    func record(_ message: String) {
        lock.lock()
        if t0 == nil { t0 = CACurrentMediaTime() }
        let ms = (CACurrentMediaTime() - (t0 ?? 0)) * 1000
        lines.append(message)
        lock.unlock()
        print(String(format: "[+%7.1f ms] %@", ms, message))
    }
    func contains(_ substring: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return lines.contains { $0.contains(substring) }
    }
}
@MainActor final class VideoPlayback {
    let controller = VideoSideController(clock: VideoClock(position: { 0 }, isPlaying: { false }))
}

/// A controllable engine clock: the parked near/far cases set the position
/// the tap finds, without waiting in real time.
@MainActor final class FakeEngine {
    private var base: Double
    private var resumedAt: CFTimeInterval
    var playing = true
    init(_ position: Double) { base = position; resumedAt = CACurrentMediaTime() }
    func position() -> Double { playing ? base + (CACurrentMediaTime() - resumedAt) : base }
    func seek(to p: Double) { base = p; resumedAt = CACurrentMediaTime() }
    func pause() { base = position(); playing = false }
}

@main struct VideoStartupVerification {
    @MainActor static func main() async throws {
        setbuf(stdout, nil)
        let source = CommandLine.arguments[1]
        let variant = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "current"
        let env = ProcessInfo.processInfo.environment
        func envDouble(_ key: String, _ fallback: Double) -> Double {
            env[key].flatMap(Double.init) ?? fallback
        }
        // The fixture's length and the parked tap positions are adjustable so
        // the parked-far case can run at real song distances (park at 6 s, tap
        // at 120 s) on a long fixture, and scaled down on the default short one.
        let duration = envDouble("VIDEO_STARTUP_DURATION", 4)
        let parkAt = envDouble("VIDEO_STARTUP_PARK_AT", min(0.5, duration / 8))
        let nearTapAt = envDouble("VIDEO_STARTUP_TAP_NEAR_AT", parkAt + min(0.75, duration / 8))
        let farTapAt = envDouble("VIDEO_STARTUP_TAP_FAR_AT", duration - 1.5)

        // Two renditions over the same fixture bytes: the master playlist
        // offers both, and the cap test tells them apart by variant count.
        let lowURL = source.replacingOccurrences(of: ".mp4", with: "-low.mp4")
        let renditions = [
            VideoRendition(url: source, width: 1920, height: 1080, itag: 137,
                           codecs: "avc1.640028", bitrate: 2_800_000),
            VideoRendition(url: lowURL, width: 854, height: 480, itag: 135,
                           codecs: "avc1.4d401f", bitrate: 1_200_000),
        ]
        func side(_ url: String = source, withRenditions: Bool = true) -> ResolvedVideoSide {
            ResolvedVideoSide(url: url, width: 1920, height: 1080, itag: 137, mimeType: "video/mp4",
                codecs: "avc1.640028", bitrate: 2_800_000, headers: [:],
                availableVideoHeights: [1080, 480], hasNParameter: false,
                clientName: "fixture", profileId: "fixture", musicVideoType: "MUSIC_VIDEO_TYPE_OMV",
                renditions: withRenditions ? renditions : [])
        }

        // Waits for a decoded frame on the controller's current item.
        func firstFrame(_ controller: VideoSideController, since start: CFTimeInterval,
                        label: String, timeout: Double = 12) async -> Bool {
            var observed: AVPlayerItem?
            var output: AVPlayerItemVideoOutput?
            while CACurrentMediaTime() - start < timeout {
                if controller.state == .failed { return false }
                if let item = controller.player.currentItem, item !== observed {
                    observed = item
                    let fresh = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
                    item.add(fresh); output = fresh
                }
                if let output, let frame = output.copyPixelBuffer(
                    forItemTime: controller.player.currentTime(), itemTimeForDisplay: nil) {
                    guard CVPixelBufferGetWidth(frame) == 1920 && CVPixelBufferGetHeight(frame) == 1080
                    else { fatalError("unexpected video frame") }
                    print(String(format: "FIRST_FRAME %@ %@ %.1f ms 1920x1080",
                                 variant, label, (CACurrentMediaTime() - start) * 1000))
                    return true
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }

        func waitReady(_ controller: VideoSideController, timeout: Double = 10) async -> Bool {
            let start = CACurrentMediaTime()
            while controller.state != .ready && controller.state != .failed
                    && CACurrentMediaTime() - start < timeout {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return controller.state == .ready
        }

        if variant == "current" {
            // --- The master playlist itself ---
            let master = ChunkedVideoLoader.masterPlaylist(renditions: renditions, maxHeight: nil)
            guard master.contains("BANDWIDTH=2800000"), master.contains("RESOLUTION=1920x1080"),
                  master.contains("CODECS=\"avc1.640028\""),
                  master.contains("BANDWIDTH=1200000"), master.contains("RESOLUTION=854x480") else {
                fatalError("master playlist lacks bandwidth/resolution/codecs:\n\(master)")
            }
            let lines = master.split(separator: "\n").map(String.init)
            guard let firstVariant = lines.firstIndex(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }),
                  lines[firstVariant + 1] == "variant-480.m3u8" else {
                fatalError("the variant closest to 480p is not first:\n\(master)")
            }
            let capped = ChunkedVideoLoader.masterPlaylist(renditions: renditions, maxHeight: 480)
            guard capped.contains("variant-480.m3u8"), !capped.contains("variant-1080.m3u8") else {
                fatalError("the 480p cap does not filter the master playlist:\n\(capped)")
            }
            // A height the listener chose leads; the 480p-first order is only
            // for Automatic.
            let held = ChunkedVideoLoader.masterPlaylist(renditions: renditions, maxHeight: nil, heldHeight: 1080)
            let heldLines = held.split(separator: "\n").map(String.init)
            guard let heldFirst = heldLines.firstIndex(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }),
                  heldLines[heldFirst + 1] == "variant-1080.m3u8",
                  held.contains("variant-480.m3u8") else {
                fatalError("the held height does not lead the master playlist:\n\(held)")
            }
            print("PASS master playlist: two renditions, 480p first in Automatic, held 1080p first when chosen, cap filters")
        }

        // --- First frame through the master playlist ---
        let cases = ["cold", "warm"] + (variant == "current" ? ["prepared-next"] : [])
        for temperature in cases {
            let picture = temperature == "prepared-next" ? side(source + "?prepared=1") : side()
            if temperature == "prepared-next" {
                _ = try await VideoIndexCache.shared.index(source: URL(string: picture.url!)!, headers: [:])
            }
            let start = CACurrentMediaTime()
            let controller = VideoSideController(clock: VideoClock(
                position: { CACurrentMediaTime() - start }, isPlaying: { true }))
            controller.attach(picture)
            guard await firstFrame(controller, since: start, label: temperature) else {
                fatalError("no decoded \(temperature) frame from local H.264 fixture")
            }
            controller.detach()
        }

        guard variant == "current" else { return }

        // --- Parked start, near: the tap finds the parked position still buffered ---
        do {
            let engine = FakeEngine(parkAt)
            let controller = VideoSideController(clock: VideoClock(
                position: { engine.position() }, isPlaying: { engine.playing }))
            controller.park(side(), timeMap: nil)
            let parkDeadline = CACurrentMediaTime() + 10
            while !controller.parkedReady && CACurrentMediaTime() < parkDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard controller.parkedReady else { fatalError("parked item never became ready") }
            // The tap path detaches before publishing: the parked item must
            // survive that detach so the un-park can promote it.
            controller.detach()
            guard controller.parkedReady, controller.player.currentItem != nil else {
                fatalError("detach destroyed the parked item")
            }
            engine.seek(to: nearTapAt)
            let tappedAt = CACurrentMediaTime()
            guard controller.unpark(as: side(), timeMap: nil) else {
                fatalError("un-park refused a ready parked item")
            }
            // Seek first, then show: the state stays .loading until the seek
            // to the current position lands.
            guard controller.state == .loading else {
                fatalError("un-park shows the old frame before its seek lands: \(controller.state)")
            }
            guard await firstFrame(controller, since: tappedAt, label: "parked-near", timeout: 8) else {
                fatalError("no decoded frame after un-parking near")
            }
            let settle = CACurrentMediaTime() + 4
            var converged = false
            while CACurrentMediaTime() < settle {
                if abs(controller.player.currentTime().seconds - engine.position()) <= 1.0 {
                    converged = true; break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard converged else {
                fatalError("un-parked picture did not seek to the engine: \(controller.player.currentTime().seconds) vs \(engine.position())")
            }
            controller.detach()
            controller.releasePark()
            print("PASS parked near: held at loading until the seek lands, frame decodes, converges")
        }

        // --- Parked start, far: the tap is past the parked buffer, so the
        // seek fetches fresh segments. Positions come from the environment;
        // with VIDEO_STARTUP_DURATION=130 VIDEO_STARTUP_PARK_AT=6
        // VIDEO_STARTUP_TAP_FAR_AT=120 this is the real 6 s / 120 s case. ---
        do {
            let engine = FakeEngine(parkAt)
            let controller = VideoSideController(clock: VideoClock(
                position: { engine.position() }, isPlaying: { engine.playing }))
            controller.park(side(), timeMap: nil)
            let parkDeadline = CACurrentMediaTime() + 10
            while !controller.parkedReady && CACurrentMediaTime() < parkDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard controller.parkedReady else { fatalError("parked item never became ready") }
            controller.detach()
            engine.seek(to: farTapAt)
            let tappedAt = CACurrentMediaTime()
            guard controller.unpark(as: side(), timeMap: nil) else {
                fatalError("un-park refused a ready parked item (far)")
            }
            guard controller.state == .loading else {
                fatalError("un-park far shows the old frame before its seek lands: \(controller.state)")
            }
            guard await firstFrame(controller, since: tappedAt, label: "parked-far", timeout: 12) else {
                fatalError("no decoded frame after un-parking far")
            }
            let settle = CACurrentMediaTime() + 6
            var converged = false
            while CACurrentMediaTime() < settle {
                if abs(controller.player.currentTime().seconds - engine.position()) <= 1.0 {
                    converged = true; break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard converged else {
                fatalError("un-parked far picture did not seek to the engine: \(controller.player.currentTime().seconds) vs \(engine.position())")
            }
            controller.detach()
            controller.releasePark()
            print("PASS parked far: seek to a fresh segment first, then the frame decodes")
        }

        // --- Un-park while the parked item is still loading: the item is
        // adopted (observers attached, first frame when ready), not thrown away. ---
        do {
            let engine = FakeEngine(parkAt)
            let controller = VideoSideController(clock: VideoClock(
                position: { engine.position() }, isPlaying: { engine.playing }))
            controller.park(side(), timeMap: nil)
            controller.detach()
            engine.seek(to: nearTapAt)
            guard controller.unpark(as: side(), timeMap: nil) else {
                fatalError("un-park refused a still-loading parked item")
            }
            guard controller.state == .loading else {
                fatalError("un-park of a loading item is not loading: \(controller.state)")
            }
            // Nothing draws this picture yet, so its seek never lands by itself.
            guard await waitReady(controller, timeout: 12) else {
                fatalError("the adopted loading item never became ready")
            }
            // The wait may have run past the end of a short fixture.
            engine.seek(to: nearTapAt)
            guard await firstFrame(controller, since: CACurrentMediaTime(), label: "parked-loading", timeout: 8) else {
                fatalError("no decoded frame from the adopted loading item")
            }
            controller.detach()
            controller.releasePark()
            print("PASS un-park while loading: item adopted, ready handler seeks, frame decodes")
        }

        // --- Un-park map precedence: the newer map (the argument) wins. ---
        do {
            let engine = FakeEngine(parkAt)
            engine.pause()
            let controller = VideoSideController(clock: VideoClock(
                position: { engine.position() }, isPlaying: { engine.playing }))
            let mapA = VideoVersionAlignment.Map(
                segments: [.init(songStart: 0, songEnd: 30, offset: 0.5)],
                confident: true, minimumWindowSimilarity: 1)
            let mapB = VideoVersionAlignment.Map(
                segments: [.init(songStart: 0, songEnd: 30, offset: 2.5)],
                confident: true, minimumWindowSimilarity: 1)
            controller.park(side(), timeMap: mapA)
            let parkDeadline = CACurrentMediaTime() + 10
            while !controller.parkedReady && CACurrentMediaTime() < parkDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard controller.parkedReady else { fatalError("parked item never became ready (map)") }
            controller.detach()
            // Parked at 0.5 s through mapA (target 1.0); the tap brings mapB
            // (target 3.0). The un-park seek must aim at mapB's target.
            guard controller.unpark(as: side(), timeMap: mapB) else {
                fatalError("un-park refused a ready parked item (map precedence)")
            }
            let expected = parkAt + 2.5
            let seen = controller.lastSeekTarget.map { String($0) } ?? "nil"
            guard let target = controller.lastSeekTarget, abs(target - expected) < 0.05 else {
                fatalError("un-park did not prefer the newer map: seek target \(seen), expected \(expected)")
            }
            guard await waitReady(controller, timeout: 8) else {
                fatalError("un-park with the newer map never became ready")
            }
            controller.detach()
            controller.releasePark()
            print("PASS un-park map precedence: the newer map wins (seek target \(expected))")
        }

        // --- A map that lands while the item is still loading: the ready
        // handler's seek must use the new map, not the provisional one. ---
        do {
            let engine = FakeEngine(parkAt)
            engine.pause()
            let controller = VideoSideController(clock: VideoClock(
                position: { engine.position() }, isPlaying: { engine.playing }))
            controller.attach(side(), timeMap: nil) // provisional: offset 0
            let mapB = VideoVersionAlignment.Map(
                segments: [.init(songStart: 0, songEnd: 30, offset: 2.5)],
                confident: true, minimumWindowSimilarity: 1)
            controller.attach(side(), timeMap: mapB) // lands while loading
            guard controller.state == .loading else {
                fatalError("expected the item to still be loading: \(controller.state)")
            }
            guard await waitReady(controller, timeout: 10) else {
                fatalError("the picture never became ready (map while loading)")
            }
            // The ready handler sets .ready and issues its seek in one pass,
            // so the target is readable as soon as the state is ready.
            let expected = parkAt + 2.5
            let seen = controller.lastSeekTarget.map { String($0) } ?? "nil"
            guard let target = controller.lastSeekTarget, abs(target - expected) < 0.05 else {
                fatalError("the ready seek did not use the map that landed while loading: target \(seen), expected \(expected)")
            }
            controller.detach()
            print("PASS map landing while loading: the ready seek uses the new map (target \(expected))")
        }

        // --- Held quality: the chosen height leads the master playlist. ---
        do {
            let start = CACurrentMediaTime()
            let controller = VideoSideController(clock: VideoClock(
                position: { CACurrentMediaTime() - start }, isPlaying: { true }))
            controller.heldHeight = 1080
            controller.attach(side())
            guard await firstFrame(controller, since: start, label: "held-1080") else {
                fatalError("no decoded frame with the held height")
            }
            guard PlaybackDebugLog.shared.contains("master playlist with 2 variants, first 1080p") else {
                fatalError("the held height does not lead the served master playlist")
            }
            controller.detach()
            print("PASS held quality: 1080p leads the served master playlist, frame decodes")
        }

        // --- Provisional map, then the real map lands (one seek) ---
        do {
            let start = CACurrentMediaTime()
            let controller = VideoSideController(clock: VideoClock(
                position: { CACurrentMediaTime() - start }, isPlaying: { true }))
            controller.attach(side(), timeMap: nil) // provisional: offset 0
            guard await waitReady(controller) else { fatalError("provisional picture never became ready") }
            guard await firstFrame(controller, since: start, label: "provisional") else {
                fatalError("no decoded frame on the provisional map")
            }
            let map = VideoVersionAlignment.Map(
                segments: [.init(songStart: 0, songEnd: 30, offset: 1.5)],
                confident: true, minimumWindowSimilarity: 1)
            controller.attach(side(), timeMap: map) // the measured map lands
            let deadline = CACurrentMediaTime() + 6
            var converged = false
            while CACurrentMediaTime() < deadline {
                let engine = (CACurrentMediaTime() - start) + 1.5
                if abs(controller.player.currentTime().seconds - engine) <= 0.8 { converged = true; break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard converged else {
                fatalError("the measured map was not applied with one seek: \(controller.player.currentTime().seconds)")
            }
            controller.detach()
            print("PASS provisional map then real map: one seek converges")
        }

        // --- A paused picture adopts a new alignment without restarting ---
        do {
            let controller = VideoSideController(clock: VideoClock(position: { 0 }, isPlaying: { false }))
            controller.attach(side())
            guard await waitReady(controller) else { fatalError("paused fixture never became ready") }
            let map = VideoVersionAlignment.Map(
                segments: [.init(songStart: 0, songEnd: 3, offset: 1)],
                confident: true, minimumWindowSimilarity: 1)
            controller.attach(side(), timeMap: map)
            let deadline = CACurrentMediaTime() + 8
            while abs(controller.player.currentTime().seconds - 1) > 0.12 && CACurrentMediaTime() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard abs(controller.player.currentTime().seconds - 1) <= 0.12, controller.player.rate == 0 else {
                fatalError("paused picture did not adopt its new alignment without a timer or transport event")
            }
            controller.detach()
            print("PASS paused video adopts a new alignment without restarting playback")
        }

        // --- Quality switch: capped now, at the current position ---
        do {
            let start = CACurrentMediaTime()
            let controller = VideoSideController(clock: VideoClock(
                position: { CACurrentMediaTime() - start }, isPlaying: { true }))
            controller.attach(side())
            guard await waitReady(controller) else { fatalError("uncapped picture never became ready") }
            guard await firstFrame(controller, since: start, label: "uncapped") else {
                fatalError("no decoded frame before the quality switch")
            }
            guard PlaybackDebugLog.shared.contains("master playlist with 2 variants") else {
                fatalError("the uncapped load did not serve both variants")
            }
            controller.heightCap = 480
            controller.reload()
            guard await waitReady(controller) else { fatalError("capped picture never became ready") }
            guard PlaybackDebugLog.shared.contains("master playlist with 1 variants") else {
                fatalError("the capped load did not serve one variant")
            }
            // The switch keeps the position: the ready seek lands on the engine.
            let deadline = CACurrentMediaTime() + 6
            var converged = false
            while CACurrentMediaTime() < deadline {
                let engine = CACurrentMediaTime() - start
                if abs(controller.player.currentTime().seconds - engine) <= 1.0 { converged = true; break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard converged else {
                fatalError("the quality switch lost the position: \(controller.player.currentTime().seconds)")
            }
            guard controller.playingHeight == 1080 else {
                fatalError("playingHeight did not follow the presentation size: \(controller.playingHeight.map(String.init) ?? "nil")")
            }
            controller.detach()
            print("PASS quality switch: cap applies now, position kept, playingHeight read")
        }
    }
}
