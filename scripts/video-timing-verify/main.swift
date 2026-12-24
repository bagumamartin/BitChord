import AVFoundation
import Foundation
import QuartzCore

final class PlaybackDebugLog: @unchecked Sendable {
    static let shared = PlaybackDebugLog()
    func record(_ message: String) {
        if ProcessInfo.processInfo.environment["VERBOSE"] != nil { print("   ", message) }
    }
}
@MainActor final class VideoPlayback {
    let controller = VideoSideController(clock: VideoClock(position: { 0 }, isPlaying: { false }))
}

/// The engine's clock: the transport flips at once, the sound comes later.
@MainActor final class Engine {
    private var base = 0.0
    private var from = CACurrentMediaTime()
    var playing = true
    func position() -> Double { playing ? base + max(0, CACurrentMediaTime() - from) : base }
    func pause() { base = position(); playing = false }
    func resume(soundAfter delay: Double) { playing = true; from = CACurrentMediaTime() + delay }
    func seek(to position: Double, soundAfter delay: Double) { base = position; from = CACurrentMediaTime() + delay }
}

@main struct Timing {
    @MainActor static func main() async {
        setbuf(stdout, nil)
        let engine = Engine()
        let url = CommandLine.arguments[1]
        let picture = VideoSideController(clock: VideoClock(
            position: { engine.position() }, isPlaying: { engine.playing }))
        picture.pictureSize = .full
        picture.attach(ResolvedVideoSide(
            url: url, width: 640, height: 360, itag: 134, mimeType: "video/mp4", codecs: "avc1.4d401e",
            bitrate: 600_000, headers: [:], availableVideoHeights: [360], hasNParameter: false,
            clientName: "fixture", profileId: "fixture", musicVideoType: "MUSIC_VIDEO_TYPE_OMV",
            renditions: [VideoRendition(url: url, width: 640, height: 360, itag: 134,
                                        codecs: "avc1.4d401e", bitrate: 600_000)]))
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        var added = false
        var failures = 0

        func number(_ frame: CVPixelBuffer) -> Int {
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let base = CVPixelBufferGetBaseAddress(frame)!.assumingMemoryBound(to: UInt8.self)
            let row = base + CVPixelBufferGetBytesPerRow(frame) * (CVPixelBufferGetHeight(frame) / 2)
            let width = CVPixelBufferGetWidth(frame)
            return (0..<10).reduce(0) { $0 | (row[(width * (2 * $1 + 1) / 20) * 4] > 128 ? 1 << $1 : 0) }
        }

        /// Follows for `seconds`; `ahead` is how far the picture is before the song.
        func watch(_ what: String, seconds: Double, settle: Double = 0) async {
            var ahead: [Double] = []
            let start = CACurrentMediaTime()
            while CACurrentMediaTime() - start < seconds {
                if !added, let item = picture.player.currentItem { item.add(output); added = true }
                if picture.state == .ready, CACurrentMediaTime() - start >= settle {
                    let time = output.itemTime(forHostTime: CACurrentMediaTime())
                    if output.hasNewPixelBuffer(forItemTime: time),
                       let frame = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                        // A frame stands for the thirtieth of a second it is up.
                        ahead.append(Double(number(frame)) / 30 + 1 / 60.0 - engine.position())
                    }
                }
                try? await Task.sleep(for: .milliseconds(4))
            }
            let worst = ahead.max { abs($0) < abs($1) } ?? .infinity
            let middle = ahead.isEmpty ? .infinity : ahead.sorted()[ahead.count / 2]
            let good = abs(worst) < 0.07 && abs(middle) < 0.045 && ahead.count > 5
            if !good { failures += 1 }
            print(String(format: "  %@ %@: middle %+.0f ms, worst %+.0f ms over %d frames",
                         good ? "ok  " : "FAIL", what, middle * 1000, worst * 1000, ahead.count))
        }

        await watch("steady play", seconds: 6, settle: 2.5)
        for round in 1...3 {
            engine.pause()
            picture.clockChanged()
            try? await Task.sleep(for: .milliseconds(700))
            engine.resume(soundAfter: 0.15 * Double(round))
            picture.clockChanged()
            await watch("resume \(round), sound after \(150 * round) ms", seconds: 1.5)
        }
        engine.seek(to: 21, soundAfter: 0.3)
        picture.clockChanged()
        await watch("a seek, once landed", seconds: 3, settle: 1)
        print(failures == 0 ? "\nthe picture is on the song" : "\n\(failures) checks failed")
        exit(failures == 0 ? 0 : 1)
    }
}
