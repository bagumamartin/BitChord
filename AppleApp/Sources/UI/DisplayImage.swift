import CoreGraphics
import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A decoded picture in the exact form the compositor draws from.
///
/// Anything else costs the picture twice: Core Animation renders its own
/// converted copy and keeps it beside the decoded one for as long as the
/// picture is on screen. A Home full of covers held over 100 MB that way.
/// Done once, off the main thread, right after decoding.
enum DisplayImage {
    static func make(_ image: CGImage) -> PlatformImage {
        #if os(iOS)
        let plain = UIImage(cgImage: image)
        return plain.preparingForDisplay() ?? plain
        #else
        let ready = converted(image) ?? image
        return NSImage(cgImage: ready, size: NSSize(width: ready.width, height: ready.height))
        #endif
    }

    #if os(macOS)
    /// The display's own colour space and byte order. A window on another
    /// display still draws correctly; the system converts it there.
    private static func converted(_ image: CGImage) -> CGImage? {
        let opaque: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: opaque = true
        default: opaque = false
        }
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipFirst : .premultipliedFirst
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: (image.width * 4 + 63) / 64 * 64,
            space: CGDisplayCopyColorSpace(CGMainDisplayID()),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | alpha.rawValue
        ) else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
    #endif
}
