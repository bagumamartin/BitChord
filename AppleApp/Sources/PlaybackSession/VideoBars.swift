import AVFoundation
import CoreVideo
import ImageIO
import QuartzCore

/// Finds the black bars many music videos carry inside their picture, so a
/// surface can fit the picture itself rather than its frame.
///
/// YouTube keeps three stills of every video, so the shape is usually known
/// before the video is shown and its place never changes size. Without them a
/// handful of tiny frames while it plays, once a second, are enough. The answer
/// is kept per video, and nothing runs once it is known.
@MainActor
final class VideoBarFinder {
    /// The part of the frame's height that is picture, by YouTube id.
    private static var known: [String: Double] =
        (RuntimeDefaults.store.dictionary(forKey: storeKey) as? [String: Double])
        ?? (UserDefaults.standard.dictionary(forKey: storeKey) as? [String: Double])
        ?? [:]
    private static let storeKey = "VideoPictureShares"
    private static var asking: [String: Task<Double?, Never>] = [:]

    static func share(of videoId: String) -> Double? { known[videoId] }

    /// Looks at the video's stills. Nil when they do not agree or cannot be had.
    /// - Parameter aspect: the shape of the video's frame.
    @discardableResult
    static func look(at videoId: String, aspect: Double) async -> Double? {
        if let share = known[videoId] { return share }
        if let running = asking[videoId] { return await running.value }
        let task = Task<Double?, Never>.detached(priority: .userInitiated) {
            var bars = VideoBars()
            await withTaskGroup(of: CGImage?.self) { group in
                for still in 1...3 {
                    group.addTask { await Self.still(videoId, still) }
                }
                for await image in group {
                    if let image { bars.add(image) }
                }
            }
            return bars.agreed.map { VideoBars.shareOfFrame($0, aspect: aspect) }
        }
        asking[videoId] = task
        let share = await task.value
        asking[videoId] = nil
        if let share { remember(share, for: videoId) }
        return share
    }

    /// Medium-quality 16:9 stills (320×180, ~8 KB) exist for every video on
    /// the first request (avoiding 404 round-trips on `maxres1..3.jpg`) and
    /// `VideoBars.add` downscales to 160 px wide anyway.
    private nonisolated static func still(_ videoId: String, _ number: Int) async -> CGImage? {
        guard let url = URL(string: "https://i.ytimg.com/vi/\(videoId)/mq\(number).jpg") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        guard let data = try? await GuardedHTTP.shared.data(for: request),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return image
    }

    private var task: Task<Void, Never>?
    private weak var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?

    /// - Parameter found: called with the picture's share of the frame's
    ///   height (1 when there are no bars), and again if a later scene shows
    ///   that the picture reaches further.
    func start(item: AVPlayerItem, player: AVPlayer, key: String, found: @escaping (Double) -> Void) {
        stop()
        if let share = Self.known[key] { found(share); return }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160,
            kCVPixelBufferHeightKey as String: 360,
        ])
        item.add(output)
        self.item = item
        self.output = output
        task = Task { [weak self, weak player] in
            var bars = VideoBars()
            var told = 1.0
            // About a second apart until the bars are certain, then a few far
            // apart: a film's first shots can be darker than its bars.
            for look in 0..<40 {
                try? await Task.sleep(for: .seconds(look < 14 ? 0.7 : 4))
                guard !Task.isCancelled, let self, let player else { return }
                guard player.rate > 0 else { continue }
                let time = output.itemTime(forHostTime: CACurrentMediaTime())
                guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { continue }
                bars.add(buffer)
                guard let share = bars.share else { continue }
                if abs(share - told) > 0.004 { told = share; found(share) }
                // No bars at all is certain at once; bars want more scenes.
                if share == 1 || bars.scenes >= 14 {
                    Self.remember(share, for: key)
                    self.stop()
                    return
                }
            }
            self?.stop()
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if let output { item?.remove(output) }
        output = nil
        item = nil
    }

    private static func remember(_ share: Double, for key: String) {
        if known.count > 400 { known.removeAll() }
        known[key] = share
        RuntimeDefaults.store.set(known, forKey: storeKey)
    }
}

/// The arithmetic behind [VideoBarFinder]: the smallest bar several frames
/// with something in them agree on.
struct VideoBars {
    /// The bar each such frame showed, as a share of its height.
    private var bars: [Double] = []
    /// Frames with a picture in them.
    var scenes: Int { bars.count }

    /// Two frames this close show the same bar.
    private static let same = 0.006

    /// The picture's share of the height, once enough scenes agree.
    var share: Double? { scenes >= 4 ? share(backedBy: 2) : nil }
    /// The same from a few stills chosen across the video.
    var agreed: Double? { share(backedBy: 1) }

    /// Bars are even at the top and bottom, and between a sliver and a third of
    /// the frame. One frame alone proves nothing: a caption, a flash or a fade
    /// reaches into the bars, and a dark scene makes them look taller.
    private func share(backedBy others: Int) -> Double? {
        let sorted = bars.sorted()
        guard let bar = sorted.indices.first(where: { index in
            index + others < sorted.count && sorted[index + others] - sorted[index] <= Self.same
        }).map({ sorted[$0 + others] }) else { return nil }
        guard bar >= 0.015 else { return 1 }
        // The picture's edge row is mixed with the bar's black; leave it out.
        return bar <= 0.24 ? 1 - 2 * (bar + 0.003) : nil
    }

    /// Stills are 16:9 whatever the video is, with bars of their own around a
    /// wider one: those are not in the video's frame.
    static func shareOfFrame(_ share: Double, aspect: Double) -> Double {
        let widened = max(1, aspect / (16.0 / 9.0))
        let own = share * widened
        return own > 0.97 ? 1 : own
    }

    mutating func add(_ buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        add(pixels: base.assumingMemoryBound(to: UInt8.self), width: CVPixelBufferGetWidth(buffer),
            height: CVPixelBufferGetHeight(buffer), stride: CVPixelBufferGetBytesPerRow(buffer))
    }

    mutating func add(_ image: CGImage) {
        let width = 160, height = image.height
        guard height > 0, height <= 2160, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return }
        add(pixels: data.assumingMemoryBound(to: UInt8.self), width: width, height: height, stride: width * 4)
    }

    private mutating func add(pixels bytes: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) {
        add(rows: (0..<height).map { row in
            var values: [Int] = []
            values.reserveCapacity(width / 2)
            for column in Swift.stride(from: 2, to: width - 2, by: 2) {
                let at = row * stride + column * 4
                values.append(max(Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2])))
            }
            // A stray bright speck in a bar is compression, not picture.
            values.sort()
            return values[max(0, values.count - 1 - values.count / 25)]
        })
    }

    /// - Parameter rows: how bright (0...255) the brightest part of each row is, top down.
    mutating func add(rows: [Int]) {
        guard rows.count > 20 else { return }
        // Compression leaves black slightly off zero.
        let lit = rows.map { $0 > 26 }
        guard let top = lit.firstIndex(of: true), let last = lit.lastIndex(of: true) else { return }
        // A dark scene says nothing about where the picture ends.
        guard (rows.max() ?? 0) > 70, Double(lit.count(where: { $0 })) > Double(rows.count) * 0.4 else { return }
        let bottom = rows.count - 1 - last
        // One dark edge is a scene, two even ones are bars.
        bars.append(Double(min(top, bottom)) / Double(rows.count))
    }
}
