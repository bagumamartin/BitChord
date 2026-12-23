import Foundation
import Metal
import CoreVideo
import CoreGraphics
import AVFoundation
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A source of pictures for the visual mix: a still cover or a video player.
///
/// The renderer asks each source for a texture at the current time. Sources
/// that have no new frame (a paused video, a still image) return their last
/// good one, so the mix never shows a gap.
@MainActor
protocol VisualMixSource: AnyObject {
    /// The mix is over: give back whatever was borrowed.
    func finish()
    /// The picture's aspect ratio (width / height). 1 for a square cover,
    /// 16/9 for a video.
    var aspect: Double { get }
    /// Whether this is a music video, which has its own place on the stage.
    var isVideo: Bool { get }
    /// The texture for this frame, or nil when no frame is ready yet. The
    /// renderer falls back to the ordinary dissolve when either side is nil.
    func texture(for time: CFTimeInterval, renderer: VisualMixRenderer) -> MTLTexture?
    /// The same picture without the GPU, for Picture in Picture in the
    /// background on iOS.
    func image(for time: CFTimeInterval) -> CGImage?
}

extension VisualMixSource {
    func finish() {}
    func image(for time: CFTimeInterval) -> CGImage? { nil }
}

/// A still cover as a mix source, its texture made up front so the first frame
/// of a blend never waits for a decode. Always square, cropped at the sides the
/// way [ArtworkView] draws it.
final class StillCoverSource: VisualMixSource, @unchecked Sendable {
    let aspect: Double = 1
    let isVideo = false
    private let texture: MTLTexture
    private let still: CGImage

    nonisolated init?(image: CGImage, renderer: VisualMixRenderer) {
        let side = min(image.width, image.height)
        let square = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        guard side > 0, let cropped = image.cropping(to: square),
              let texture = renderer.texture(from: cropped) else { return nil }
        self.texture = texture
        still = cropped
    }

    func texture(for time: CFTimeInterval, renderer: VisualMixRenderer) -> MTLTexture? { texture }
    func image(for time: CFTimeInterval) -> CGImage? { still }
}

/// A playing video as a mix source. Its frames are taken from the decoder that
/// already runs, without a copy, and only while the mix lasts.
final class VideoPlayerSource: VisualMixSource {
    let aspect: Double
    let isVideo = true
    private let item: AVPlayerItem
    private let output: AVPlayerItemVideoOutput
    private var last: MTLTexture?
    private var buffer: CVPixelBuffer?, drawn: CVPixelBuffer?
    private var copied: (of: CVPixelBuffer, image: CGImage)?
    /// Reused for every frame that has bars to lose.
    private var trimmed: MTLTexture?
    /// How much of the frame's height is picture; the bars around it are cut
    /// off, as they are on the card.
    private let share: Double

    init(item: AVPlayerItem, aspect: Double, share: Double) {
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        self.item = item
        self.share = share
        self.aspect = aspect / share
        item.add(output)
    }

    func texture(for time: CFTimeInterval, renderer: VisualMixRenderer) -> MTLTexture? {
        advance(to: time)
        if let fresh = buffer, fresh !== drawn, let frame = renderer.texture(from: fresh) {
            drawn = fresh
            last = share < 1 ? renderer.trim(frame, share: share, into: &trimmed) : frame
        }
        return last
    }

    private func advance(to time: CFTimeInterval) {
        let at = output.itemTime(forHostTime: time)
        guard at.isValid, output.hasNewPixelBuffer(forItemTime: at),
              let fresh = output.copyPixelBuffer(forItemTime: at, itemTimeForDisplay: nil) else { return }
        buffer = fresh
    }

    func image(for time: CFTimeInterval) -> CGImage? {
        advance(to: time)
        guard let buffer else { return nil }
        if let copied, copied.of === buffer { return copied.image }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let row = CVPixelBufferGetBytesPerRow(buffer), kept = max(2, Int(Double(height) * share))
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.advanced(by: (height - kept) / 2 * row),
              let provider = CGDataProvider(data: Data(bytes: base, count: row * kept) as CFData),
              let image = CGImage(
                width: width, height: kept, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        copied = (buffer, image)
        return image
    }

    func finish() {
        item.remove(output)
        last = nil
        trimmed = nil
        buffer = nil
        drawn = nil
        copied = nil
    }
}

/// The side coming in while the picture is switched on: the next track's video
/// if it turns up in time, its cover if there is none.
final class IncomingPicture: VisualMixSource {
    /// Asked for when needed: it may still be on its way as the mix begins.
    private let cover: () -> StillCoverSource?
    private var video: VideoPlayerSource?
    private var chosen: VisualMixSource?
    /// How long a video that is loading is waited for, and how long one that
    /// has not even been found. Past that the cover comes in, with most of the
    /// blend left to do it in.
    private let deadline: CFTimeInterval, searchDeadline: CFTimeInterval

    init(cover: @escaping () -> StillCoverSource?, fade: Double) {
        self.cover = cover
        let now = CACurrentMediaTime()
        deadline = now + fade * 0.65
        searchDeadline = now + min(2, fade * 0.25)
    }

    var aspect: Double { chosen?.aspect ?? 1 }
    var isVideo: Bool { chosen?.isVideo ?? false }

    func texture(for time: CFTimeInterval, renderer: VisualMixRenderer) -> MTLTexture? {
        if let chosen { return chosen.texture(for: time, renderer: renderer) }
        let playback = VideoPlayback.shared
        if playback.showsVideo, let item = playback.controller.player.currentItem {
            let video = self.video ?? VideoPlayerSource(
                item: item, aspect: playback.side?.aspectRatio ?? 16.0 / 9.0, share: playback.pictureShare
            )
            self.video = video
            if let texture = video.texture(for: time, renderer: renderer) {
                chosen = video
                return texture
            }
        }
        let late = time > (playback.side == nil ? searchDeadline : deadline)
        if late || !playback.expectsPicture, let cover = cover() {
            chosen = cover
            playback.settleOnCover()
        }
        return chosen?.texture(for: time, renderer: renderer)
    }

    func finish() { video?.finish() }
}

/// Draws one frame of a visual mix from two source textures into a
/// transparent, premultiplied stage.
///
/// The renderer owns the Metal device, the pipeline state (built once, off
/// the main thread, and warmed when a plan is armed) and the texture cache
/// that wraps CGImages and CVPixelBuffers. It is used from the stage's display
/// link and from the offline check tool; it is not tied to any view.
final class VisualMixRenderer {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    /// The shared renderer for all visual mix stages. Built once; the
    /// pipeline is warmed in the background when a plan is armed.
    static let shared: VisualMixRenderer? = {
        guard let r = VisualMixRenderer() else { return nil }
        r.warm()
        return r
    }()

    /// The pixel format the stage renders in: BGRA, sRGB, premultiplied.
    static let pixelFormat: MTLPixelFormat = .bgra8Unorm_srgb

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else { return nil }
        self.device = device
        self.commandQueue = queue
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache
    }

    /// Builds the pipeline state. Call off the main thread when a plan is
    /// armed; the first frame after that finds it ready.
    func warm() {
        guard pipelineState == nil else { return }
        do {
            let library = try device.makeDefaultLibrary(bundle: .main)
            let vertex = library.makeFunction(name: "visualMixVertex")
            let fragment = library.makeFunction(name: "visualMixFragment")
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
            descriptor.colorAttachments[0].isBlendingEnabled = true
            descriptor.colorAttachments[0].rgbBlendOperation = .add
            descriptor.colorAttachments[0].alphaBlendOperation = .add
            descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
            descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            // Metal unavailable or the library missing: the stage falls back
            // to the ordinary dissolve.
            pipelineState = nil
        }
    }

    /// Whether the renderer is ready to draw.
    var isReady: Bool { pipelineState != nil }

    /// Wraps a CGImage in a Metal texture.
    func texture(from image: CGImage) -> MTLTexture? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: width, height: height, mipmapped: false
        )
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: &pixels, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: colorSpace, bitmapInfo: info
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0, withBytes: &pixels, bytesPerRow: bytesPerRow
        )
        return texture
    }

    /// Wraps a CVPixelBuffer (BGRA or NV12) in a Metal texture via the cache.
    func texture(from pixelBuffer: CVPixelBuffer) -> MTLTexture? {
        guard let cache = textureCache else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        var textureRef: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil,
            .bgra8Unorm_srgb, width, height, 0, &textureRef
        )
        guard status == kCVReturnSuccess, let textureRef else { return nil }
        return CVMetalTextureGetTexture(textureRef)
    }

    /// The middle `share` of a frame's height, without the bars above and below.
    func trim(_ whole: MTLTexture, share: Double, into kept: inout MTLTexture?) -> MTLTexture {
        let height = max(2, Int(Double(whole.height) * share))
        if kept?.width != whole.width || kept?.height != height { kept = nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: whole.pixelFormat, width: whole.width, height: height, mipmapped: false
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .private
        guard let picture = kept ?? device.makeTexture(descriptor: descriptor),
              let commands = commandQueue.makeCommandBuffer(),
              let copy = commands.makeBlitCommandEncoder() else { return whole }
        copy.copy(
            from: whole, sourceSlice: 0, sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: (whole.height - height) / 2, z: 0),
            sourceSize: MTLSize(width: whole.width, height: height, depth: 1),
            to: picture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin()
        )
        copy.endEncoding()
        commands.commit()
        kept = picture
        return picture
    }

    /// Renders one frame into `destination` and presents `drawable` when one
    /// is given.
    ///
    /// - Parameters:
    ///   - outgoing: the outgoing source's texture.
    ///   - incoming: the incoming source's texture.
    ///   - uniforms: the style, progress and geometry for this frame.
    ///   - destination: the texture to render into.
    ///   - over: draws onto what `destination` already holds.
    ///   - completed: called when the GPU is done, with whether it managed.
    ///   - drawable: the CAMetalDrawable to present after rendering, when
    ///     rendering to a layer's drawable.
    /// - Returns: true when the frame was encoded; false when the pipeline is
    ///   not ready (the caller falls back to the ordinary dissolve).
    func render(outgoing: MTLTexture, incoming: MTLTexture,
                uniforms: VisualMixUniforms,
                into destination: MTLTexture,
                present drawable: CAMetalDrawable? = nil,
                over: Bool = false, completed: (@Sendable (Bool) -> Void)? = nil) -> Bool {
        guard let pipelineState else { return false }
        let passDescriptor = MTLRenderPassDescriptor()
        passDescriptor.colorAttachments[0].texture = destination
        passDescriptor.colorAttachments[0].loadAction = over ? .load : .clear
        passDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        passDescriptor.colorAttachments[0].storeAction = .store
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
        else { return false }
        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentTexture(outgoing, index: 0)
        encoder.setFragmentTexture(incoming, index: 1)
        var u = uniforms
        encoder.setFragmentBytes(&u, length: MemoryLayout<VisualMixUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        if let drawable {
            commandBuffer.present(drawable)
        }
        if let completed {
            commandBuffer.addCompletedHandler { completed($0.status == .completed) }
        }
        commandBuffer.commit()
        return true
    }
}
