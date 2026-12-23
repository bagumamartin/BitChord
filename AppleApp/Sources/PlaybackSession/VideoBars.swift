import AVFoundation
import CoreVideo
import QuartzCore

/// Finds the black bars many music videos carry inside their picture, so a
/// surface can fit the picture itself rather than its frame.
///
/// A handful of tiny frames, once a second, are enough: a bar is black in all
/// of them. The answer is kept per video, and nothing runs once it is known.
@MainActor
final class VideoBarFinder {
    /// The part of the frame's height that is picture, by video.
    private static var known: [String: Double] = [:]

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
            kCVPixelBufferHeightKey as String: 180,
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
        if known.count > 60 { known.removeAll() }
        known[key] = share
    }
}

/// The arithmetic behind [VideoBarFinder]: the smallest bar seen on any frame
/// that had something in it.
struct VideoBars {
    /// Frames with a picture in them.
    private(set) var scenes = 0
    private var bar = 0.5

    /// The picture's share of the height, once enough scenes agree. Bars are
    /// even at the top and bottom, and between a sliver and a third of the frame.
    var share: Double? {
        guard scenes >= 4 else { return nil }
        guard bar >= 0.02 else { return 1 }
        return bar <= 0.24 ? 1 - 2 * bar : nil
    }

    mutating func add(_ buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        add(rows: (0..<height).map { row in
            var brightest = 0
            for column in Swift.stride(from: 2, to: width - 2, by: 2) {
                let at = row * stride + column * 4
                brightest = max(brightest, Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]))
            }
            return brightest
        })
    }

    /// - Parameter rows: the brightest value (0...255) in each row, top down.
    mutating func add(rows: [Int]) {
        guard rows.count > 20 else { return }
        // Compression leaves black slightly off zero.
        let lit = rows.map { $0 > 26 }
        guard let top = lit.firstIndex(of: true), let last = lit.lastIndex(of: true) else { return }
        // A dark scene says nothing about where the picture ends.
        guard (rows.max() ?? 0) > 70, Double(lit.count(where: { $0 })) > Double(rows.count) * 0.4 else { return }
        let bottom = rows.count - 1 - last
        scenes += 1
        // One dark edge is a scene, two even ones are bars.
        bar = min(bar, Double(min(top, bottom)) / Double(rows.count))
    }
}
