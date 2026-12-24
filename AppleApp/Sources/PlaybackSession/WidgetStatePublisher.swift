import Foundation
import ImageIO
import UniformTypeIdentifiers
import WidgetKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Keeps the widget and Control Center showing what the player is doing. The
/// system redraws them only when told to.
@MainActor
final class WidgetStatePublisher {
    private let writer = Writer()
    private var ending: NSObjectProtocol?

    init() {
        #if os(iOS)
        let name = UIApplication.willTerminateNotification
        #else
        let name = NSApplication.willTerminateNotification
        #endif
        // Nothing plays once the app is gone, and nobody else would say so.
        ending = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [writer] _ in
            writer.stop()
        }
    }

    deinit { if let ending { NotificationCenter.default.removeObserver(ending) } }

    func publish(entry: QueueEntry?, isPlaying: Bool, canNext: Bool, canPrevious: Bool) {
        guard let entry else { return }
        writer.show(
            WidgetSnapshot(
                title: entry.title, artist: entry.artist, playing: isPlaying,
                canNext: canNext, canPrevious: canPrevious, explicit: entry.isExplicit ?? false
            ),
            cover: entry.artworkData
        )
    }

    /// Off the main thread, one at a time and in order.
    private final class Writer: @unchecked Sendable {
        private let queue = DispatchQueue(label: "bitchord.widget", qos: .utility)
        // Touched on `queue` only.
        private var wanted: (snapshot: WidgetSnapshot, cover: Data?)?
        private lazy var shown = WidgetSnapshot.read()
        private var cover: Data?
        private var small: Data?
        private var waiting = false

        func show(_ snapshot: WidgetSnapshot, cover: Data?) {
            queue.async { [self] in
                wanted = (snapshot, cover)
                guard !waiting else { return }
                waiting = true
                // Changing song says several things within a moment; the last
                // of them is the one worth drawing.
                queue.asyncAfter(deadline: .now() + 0.3) { [self] in
                    waiting = false
                    write()
                }
            }
        }

        func stop() {
            queue.sync {
                if wanted == nil, let shown { wanted = (shown, cover) }
                wanted?.snapshot.playing = false
                write()
            }
        }

        private func write() {
            guard let wanted else { return }
            self.wanted = nil
            if wanted.cover != cover {
                cover = wanted.cover
                small = wanted.cover.flatMap(Self.shrunk)
            }
            var next = wanted.snapshot
            next.artwork = small
            // The song is known before its cover is, above all when the app opens.
            if small == nil, let shown, shown.title == next.title, shown.artist == next.artist {
                next.artwork = shown.artwork
            }
            guard next != shown else { return }
            do { try next.write() } catch { return }
            shown = next
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.kind)
            #if os(iOS)
            ControlCenter.shared.reloadControls(ofKind: "BitChordPlaybackControl")
            ControlCenter.shared.reloadControls(ofKind: "BitChordNextControl")
            #endif
        }

        /// The cover at the size the widget draws it, three pixels to a point.
        private static func shrunk(_ data: Data) -> Data? {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 180,
                  ] as CFDictionary) else { return nil }
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            return CGImageDestinationFinalize(destination) ? out as Data : nil
        }
    }
}
