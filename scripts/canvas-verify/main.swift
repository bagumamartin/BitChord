import AVFoundation
import CoreGraphics
import Foundation
import BitChordShared

// The canvas cache's logging dependency; errors are printed with host/status only.
final class PlaybackDebugLog: @unchecked Sendable {
    static let shared = PlaybackDebugLog()
    func record(_ value: String) { print(value) }
}

private final class CanvasResult: CanvasBridgeCanvasCallback {
    let callback: (String?) -> Void
    init(_ callback: @escaping (String?) -> Void) { self.callback = callback }
    func onResult(json: String?) { callback(json) }
}

@main struct CanvasVerification {
    @MainActor static func main() async throws {
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            print("\(condition ? "PASS" : "FAIL"): \(name)")
            if !condition { failures.append(name) }
        }

        // Pure HLS parser & variant selection checks.
        let sampleBase = URL(string: "https://mvod.itunes.apple.com/assets/master.m3u8")!
        let sampleMaster = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=400000,RESOLUTION=1080x1440,URI="iframes.m3u8"
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1500000,BANDWIDTH=1800000,VIDEO-RANGE=SDR,CODECS="avc1.64001f,mp4a.40.2",RESOLUTION=664x886
        low.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=3830607,BANDWIDTH=4623624,VIDEO-RANGE=SDR,CODECS="avc1.640028",RESOLUTION=1078x1438
        mid.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=24521632,BANDWIDTH=35449400,VIDEO-RANGE=SDR,CODECS="hvc1.2.20000000.H150.B0",RESOLUTION=2048x2732
        huge.m3u8
        """
        let parsedVariants = CanvasHLSResolver.parseMaster(sampleMaster, baseURL: sampleBase)
        check(parsedVariants.count == 3, "HLS master parser extracts all stream variants and skips iframes")
        let picked = CanvasHLSResolver.selectVariant(
            from: parsedVariants, targetAspectRatio: 3.0 / 4.0, requestedSize: CGSize(width: 1290, height: 1719)
        )
        check(picked?.url.lastPathComponent == "mid.m3u8", "HLS selector picks ~1080p SDR H.264 variant instead of 60MB 4K")
        let sampleMedia = """
        #EXTM3U
        #EXT-X-MAP:URI="clip-.mp4",BYTERANGE="899@0"
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:200000@899
        clip-.mp4
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:200000@200899
        clip-.mp4
        #EXT-X-ENDLIST
        """
        let parsedMedia = CanvasHLSResolver.parseMedia(sampleMedia, baseURL: URL(string: "https://mvod.itunes.apple.com/assets/mid.m3u8")!)
        check(parsedMedia == .singleFile(URL(string: "https://mvod.itunes.apple.com/assets/clip-.mp4")!),
              "HLS media parser recognizes single-file fMP4 Apple playlists")

        // Pure aspect-fill geometry checks: transformed source bounds must
        // completely cover target bounds (zero letterboxing or pillarboxing).
        func coversTarget(natural: CGSize, preferred: CGAffineTransform, target: CGSize) -> Bool {
            let t = CanvasRenditionGeometry.aspectFillTransform(
                naturalSize: natural, preferredTransform: preferred, targetSize: target
            )
            let covered = CGRect(origin: .zero, size: natural).applying(t)
            return covered.minX <= 0.5 && covered.minY <= 0.5
                && covered.maxX >= target.width - 0.5 && covered.maxY >= target.height - 0.5
        }
        check(coversTarget(natural: CGSize(width: 1080, height: 1080), preferred: .identity, target: CGSize(width: 810, height: 1080)),
              "aspect-fill covers 3:4 target from 1:1 square source")
        check(coversTarget(natural: CGSize(width: 1080, height: 1080), preferred: .identity, target: CGSize(width: 1290, height: 1718)),
              "aspect-fill covers upscaled 3:4 target with zero black bars")
        check(coversTarget(natural: CGSize(width: 720, height: 1280), preferred: .identity, target: CGSize(width: 720, height: 960)),
              "aspect-fill covers 3:4 target from 9:16 Spotify Canvas source")
        check(coversTarget(natural: CGSize(width: 1280, height: 720), preferred: CGAffineTransform(rotationAngle: .pi / 2), target: CGSize(width: 720, height: 960)),
              "aspect-fill handles 90-degree rotated source tracks")

        // Pure preview center-crop check.
        if let ctx = CGContext(
            data: nil, width: 1000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let squareImage = ctx.makeImage() {
            let cropped = CanvasPreviewImage.centerCropped(squareImage, aspectRatio: 3.0 / 4.0)
            check(cropped.width == 750 && cropped.height == 1000,
                  "preview crop converts 1:1 cover to exact 3:4 tall image")
        } else {
            check(false, "preview crop converts 1:1 cover to exact 3:4 tall image")
        }

        var clips: [URL] = []
        for (title, artist, album) in [
            ("Starboy", "The Weeknd, Daft Punk", "Starboy"),
            ("Starboy (feat. Daft Punk)", "The Weeknd", "Starboy"),
            ("Blinding Lights", "The Weeknd", "After Hours"),
        ] {
            let json: String? = await withCheckedContinuation { continuation in
                CanvasBridge.shared.lookup(title: title, artist: artist, album: album,
                    callback: CanvasResult { continuation.resume(returning: $0) })
            }
            let payload = json.flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let url = (payload?["url"] as? String).flatMap(URL.init(string:))
            check(url != nil, "live lookup: \(title) / \(artist)")
            if let url {
                print("  provider=\(payload?["source"] ?? "unknown") host=\(url.host ?? "local")")
                clips.append(url)
            }
        }
        guard let starboy = clips.first else { exit(1) }
        check(CanvasMediaRequest.download(starboy).value(forHTTPHeaderField: "User-Agent") == CanvasMediaRequest.userAgent
            && !CanvasMediaRequest.download(starboy).httpShouldHandleCookies, "public media request uses browser identity without account cookies")
        // The community host ignores Range. Confirm this limitation so cache
        // recovery cannot depend on streaming the same MP4 directly.
        let remote = CanvasMediaRequest.asset(starboy)
        do {
            let remoteTracks = try await remote.loadTracks(withMediaType: .video)
            check(!remoteTracks.isEmpty, "Starboy remote server supports video range requests")
        } catch {
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            check(underlying?.code == -12939, "Starboy host requires a complete cached movie because it ignores ranges")
        }
        async let first = CanvasFileCache.shared.cachedFile(for: starboy)
        async let duplicate = CanvasFileCache.shared.cachedFile(for: starboy)
        let (local, second) = await (first, duplicate)
        check(local.isFileURL && local == second, "duplicate clip requests share a playable disk file")
        let asset = CanvasMediaRequest.asset(local)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let playable = try await asset.load(.isPlayable)
        check(!tracks.isEmpty && playable, "cached Starboy movie decodes as video")
        if let starboyTall = await CanvasFileCache.shared.cachedLockScreenVideo(
            for: starboy, aspectRatio: 3.0 / 4.0, requestedSize: CGSize(width: 1290, height: 1719)
        ) {
            let tallAsset = AVURLAsset(url: starboyTall)
            let tallTracks = try await tallAsset.loadTracks(withMediaType: .video)
            let tallPlayable = try await tallAsset.load(.isPlayable)
            if let tallTrack = tallTracks.first {
                let nat = try await tallTrack.load(.naturalSize)
                let pref = try await tallTrack.load(.preferredTransform)
                let rect = CGRect(origin: .zero, size: nat).applying(pref)
                let ratio = abs(rect.width) / abs(rect.height)
                check(starboyTall.isFileURL && tallPlayable && abs(ratio - 0.75) <= 0.05,
                      "Lock Screen exports local 3:4 Starboy MP4 from square source")
                let duplicateTall = await CanvasFileCache.shared.cachedLockScreenVideo(
                    for: starboy, aspectRatio: 3.0 / 4.0
                )
                check(duplicateTall == starboyTall, "duplicate Lock Screen rendition requests share cached export")
                let firstFrame = await CanvasPreviewImage.firstFrame(of: starboyTall, aspectRatio: 3.0 / 4.0)
                let frameRatio = firstFrame.map { CGFloat($0.width) / CGFloat($0.height) } ?? 0
                check(abs(frameRatio - 0.75) <= 0.05, "Lock Screen preview extracts 3:4 first frame from Starboy rendition")
            } else {
                check(false, "Lock Screen exports local 3:4 Starboy MP4 from square source")
            }
        } else {
            check(false, "Lock Screen exports local 3:4 Starboy MP4 from square source")
        }
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.isMuted = true
        player.volume = 0
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        player.currentItem!.add(output)
        player.play()
        var rendered = false
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            if output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil) != nil {
                rendered = true
                break
            }
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        check(rendered, "muted native player produces an actual Starboy video frame")
        for clip in clips where ["m3u", "m3u8"].contains(clip.pathExtension.lowercased()) {
            let cached = await CanvasFileCache.shared.cachedFile(for: clip)
            check(cached == clip && !cached.isFileURL, "HLS remains a network playlist")
            if let hlsLocal = await CanvasFileCache.shared.cachedLockScreenVideo(
                for: clip, aspectRatio: 3.0 / 4.0, requestedSize: CGSize(width: 1290, height: 1719)
            ) {
                let localAsset = AVURLAsset(url: hlsLocal)
                let localTracks = try await localAsset.loadTracks(withMediaType: .video)
                let localPlayable = try await localAsset.load(.isPlayable)
                if let localTrack = localTracks.first {
                    let nat = try await localTrack.load(.naturalSize)
                    let pref = try await localTrack.load(.preferredTransform)
                    let rect = CGRect(origin: .zero, size: nat).applying(pref)
                    let ratio = abs(rect.width) / abs(rect.height)
                    print("  Apple HLS local MP4: \(Int(abs(rect.width)))x\(Int(abs(rect.height))) file=\(hlsLocal.lastPathComponent)")
                    check(hlsLocal.isFileURL && localPlayable && abs(ratio - 0.75) <= 0.05,
                          "Apple HLS resolves directly to a local 3:4 Lock Screen MP4")
                    let present = await CanvasFileCache.shared.cachedLockScreenVideoIfPresent(
                        for: clip, aspectRatio: 3.0 / 4.0
                    )
                    check(present == hlsLocal, "warmed Apple HLS Lock Screen MP4 is immediately available for preview")
                    let frame = await CanvasPreviewImage.firstFrame(of: hlsLocal, aspectRatio: 3.0 / 4.0)
                    let frameRatio = frame.map { CGFloat($0.width) / CGFloat($0.height) } ?? 0
                    check(abs(frameRatio - 0.75) <= 0.05, "Lock Screen preview extracts 3:4 first frame from Apple HLS MP4")
                } else {
                    check(false, "Apple HLS resolves directly to a local 3:4 Lock Screen MP4")
                }
            } else {
                check(false, "Apple HLS resolves directly to a local 3:4 Lock Screen MP4")
            }
            // HLS tracks are populated as the player reads media segments;
            // loading the master playlist alone can report an empty track list.
            let item = AVPlayerItem(asset: CanvasMediaRequest.asset(clip))
            let hlsPlayer = AVPlayer(playerItem: item)
            hlsPlayer.isMuted = true
            hlsPlayer.volume = 0
            let frames = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            item.add(frames)
            hlsPlayer.play()
            var hlsFrame = false
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(100))
                if frames.copyPixelBuffer(forItemTime: hlsPlayer.currentTime(), itemTimeForDisplay: nil) != nil {
                    hlsFrame = true
                    break
                }
                if item.status == .failed { break }
            }
            if let error = item.error { print("  HLS player error: \(error.localizedDescription)") }
            hlsPlayer.pause()
            hlsPlayer.replaceCurrentItem(with: nil)
            check(hlsFrame, "Apple motion HLS produces an actual video frame through the same media policy")
        }
        await CanvasFileCache.shared.invalidate(starboy)
        check(!FileManager.default.fileExists(atPath: local.path), "failed cached clips can be invalidated for a fresh download")
        print("Canvas verification: \(failures.isEmpty ? "passed" : "failed")")
        if !failures.isEmpty { exit(1) }
    }
}
