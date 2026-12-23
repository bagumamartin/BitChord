import Foundation
import Metal
import CoreGraphics
import CoreVideo
import AppKit

// Rigorous offline check for the visual mix styles. Renders each style at
// 121 progress values with a black outgoing and a white incoming (and again
// swapped), with the forced exact ends disabled, and asserts:
//   - mean incoming share <= 0.03 at p=0.01 and >= 0.97 at p=0.99
//   - the share never falls by more than 0.02 between neighbours
//   - no step above 0.06 between neighbours (styles 4,5,13 allowed 0.2;
//     style 13 allowed exactly one step)
// With real pictures, asserts the mean absolute difference between p=0.001
// and the outgoing, and p=0.999 and the incoming, is below 0.02.
// Tests both square->square and square->16:9.
//
// Usage: visual-mix-verify <output-directory> <metallib-path>

let outputDir = CommandLine.arguments[1]
let metallibPath = CommandLine.arguments[2]

var failures = 0

func check(_ condition: Bool, _ name: String) {
    if condition {
        print("ok   \(name)")
    } else {
        print("FAIL \(name)")
        failures += 1
    }
}

// MARK: - Solid-colour test images

func makeSolidImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let info = CGImageAlphaInfo.premultipliedLast.rawValue
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for i in 0..<(width * height) {
        pixels[i*4] = b; pixels[i*4+1] = g; pixels[i*4+2] = r; pixels[i*4+3] = 255
    }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: width * 4, space: colorSpace,
                   bitmapInfo: CGBitmapInfo(rawValue: info),
                   provider: provider, decode: nil, shouldInterpolate: true,
                   intent: .defaultIntent)!
}

// MARK: - Real test images (for the end-match assertion)

func makeSquareTestImageA(size: Int) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let info = CGImageAlphaInfo.premultipliedLast.rawValue
    var pixels = [UInt8](repeating: 0, count: size * size * 4)
    for y in 0..<size {
        let fy = Float(y) / Float(size)
        let inDarkBand = fy > 0.65 && fy < 0.8
        for x in 0..<size {
            let fx = Float(x) / Float(size)
            let i = (y * size + x) * 4
            let rF = (fx * 0.8 + 0.2) * 255
            let gF = (fy * 0.6 + 0.1) * 255
            let bF = ((1 - fx) * 0.5 + 0.3) * 255
            var r = UInt8(clamping: Int(rF))
            var g = UInt8(clamping: Int(gF))
            var b = UInt8(clamping: Int(bF))
            let dx = fx - 0.7, dy = fy - 0.3
            if dx * dx + dy * dy < 0.04 { r = 255; g = 220; b = 120 }
            if inDarkBand { r /= 3; g /= 3; b /= 3 }
            pixels[i] = b; pixels[i+1] = g; pixels[i+2] = r; pixels[i+3] = 255
        }
    }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: size * 4, space: colorSpace,
                   bitmapInfo: CGBitmapInfo(rawValue: info),
                   provider: provider, decode: nil, shouldInterpolate: true,
                   intent: .defaultIntent)!
}

func makeSquareTestImageB(size: Int) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let info = CGImageAlphaInfo.premultipliedLast.rawValue
    var pixels = [UInt8](repeating: 0, count: size * size * 4)
    for y in 0..<size {
        let fy = Float(y) / Float(size)
        for x in 0..<size {
            let fx = Float(x) / Float(size)
            let i = (y * size + x) * 4
            let rF = ((1 - fx) * 0.2 + 0.05) * 255
            let gF = (fy * 0.7 + 0.25) * 255
            let bF = ((fx + fy) * 0.3 + 0.2) * 255
            var r = UInt8(clamping: Int(rF))
            var g = UInt8(clamping: Int(gF))
            var b = UInt8(clamping: Int(bF))
            let dx = abs(fx - 0.5), dy = abs(fy - 0.5)
            if dx + dy < 0.2 { r /= 4; g /= 4; b /= 4 }
            if fx < 0.15 && fy > 0.85 { r = 230; g = 40; b = 200 }
            pixels[i] = b; pixels[i+1] = g; pixels[i+2] = r; pixels[i+3] = 255
        }
    }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: size * 4, space: colorSpace,
                   bitmapInfo: CGBitmapInfo(rawValue: info),
                   provider: provider, decode: nil, shouldInterpolate: true,
                   intent: .defaultIntent)!
}

func makeWideTestImage(width: Int, height: Int) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let info = CGImageAlphaInfo.premultipliedLast.rawValue
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        let fy = Float(y) / Float(height)
        let band: Float = Int(fy * 8) % 2 == 0 ? 1.0 : 0.7
        let isHorizon = abs(fy - 0.5) < 0.02
        for x in 0..<width {
            let fx = Float(x) / Float(width)
            let i = (y * width + x) * 4
            let rF = (0.1 + fx * 0.3) * 255 * band
            let gF = (0.3 + fy * 0.4) * 255 * band
            let bF = (0.6 + (1 - fx) * 0.3) * 255 * band
            var r = UInt8(clamping: Int(rF))
            var g = UInt8(clamping: Int(gF))
            var b = UInt8(clamping: Int(bF))
            if isHorizon { r = 200; g = 230; b = 255 }
            pixels[i] = b; pixels[i+1] = g; pixels[i+2] = r; pixels[i+3] = 255
        }
    }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: width * 4, space: colorSpace,
                   bitmapInfo: CGBitmapInfo(rawValue: info),
                   provider: provider, decode: nil, shouldInterpolate: true,
                   intent: .defaultIntent)!
}

// MARK: - Metal setup

guard let device = MTLCreateSystemDefaultDevice() else {
    print("FAIL no Metal device"); exit(1)
}
guard let queue = device.makeCommandQueue() else {
    print("FAIL no command queue"); exit(1)
}
guard let library = try? device.makeLibrary(URL: URL(fileURLWithPath: metallibPath)) else {
    print("FAIL cannot load metallib"); exit(1)
}
guard let vertexFn = library.makeFunction(name: "visualMixVertex"),
      let fragmentFn = library.makeFunction(name: "visualMixFragment") else {
    print("FAIL cannot find shader functions"); exit(1)
}

let pipelineDescriptor = MTLRenderPipelineDescriptor()
pipelineDescriptor.vertexFunction = vertexFn
pipelineDescriptor.fragmentFunction = fragmentFn
pipelineDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
pipelineDescriptor.colorAttachments[0].isBlendingEnabled = false
guard let pipelineState = try? device.makeRenderPipelineState(descriptor: pipelineDescriptor) else {
    print("FAIL cannot create pipeline state"); exit(1)
}

// MARK: - Uniforms

struct Uniforms {
    var style: UInt32 = 1
    var progress: Float = 0
    var outgoingInset: Float = 0
    var incomingInset: Float = 0
    var seed: UInt32 = 12345
    var bassSwap: Float = 0.5
    var outgoingAspect: Float = 1
    var incomingAspect: Float = 1
    var outgoingRadius: Float = 8.0
    var stageWidth: Float = 1
    var stageHeight: Float = 1
    var incomingRadius: Float = 8.0
    var time: Float = 0
    var disableExactEnds: UInt32 = 0
}

// MARK: - Texture creation

func makeTexture(from image: CGImage) -> MTLTexture? {
    let width = image.width
    let height = image.height
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let ctx = CGContext(data: &pixels, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: bytesPerRow,
        space: colorSpace, bitmapInfo: info) else { return nil }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    texture.replace(region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0, withBytes: &pixels, bytesPerRow: bytesPerRow)
    return texture
}

// MARK: - Rendering

let stageSize = 128

/// Renders one frame and returns the pixel bytes.
func render(style: UInt32, progress: Float, outgoing: MTLTexture, incoming: MTLTexture,
            outgoingAspect: Float, incomingAspect: Float,
            disableExactEnds: Bool, size: Int = stageSize) -> [UInt8]? {
    autoreleasepool {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: size, height: size, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let destination = device.makeTexture(descriptor: descriptor) else { return nil }

        let passDescriptor = MTLRenderPassDescriptor()
        passDescriptor.colorAttachments[0].texture = destination
        passDescriptor.colorAttachments[0].loadAction = .clear
        passDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        passDescriptor.colorAttachments[0].storeAction = .store

        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            return nil
        }
        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentTexture(outgoing, index: 0)
        encoder.setFragmentTexture(incoming, index: 1)
        var u = Uniforms()
        u.style = style
        u.progress = progress
        u.outgoingAspect = outgoingAspect
        u.incomingAspect = incomingAspect
        u.stageWidth = Float(size)
        u.stageHeight = Float(size)
        u.disableExactEnds = disableExactEnds ? 1 : 0
        encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        destination.getBytes(&pixels, bytesPerRow: size * 4,
                             from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        return pixels
    }
}

// MARK: - Analysis

/// Mean luma of the output, weighted by alpha, over the card area only.
func meanLuma(_ pixels: [UInt8], size: Int) -> Float {
    var total: Float = 0
    var weight: Float = 0
    let margin = size / 8
    for y in margin..<(size - margin) {
        for x in margin..<(size - margin) {
            let idx = (y * size + x) * 4
            let a = Float(pixels[idx+3]) / 255.0
            if a > 0.01 {
                let r = Float(pixels[idx+2]) / 255.0
                let g = Float(pixels[idx+1]) / 255.0
                let b = Float(pixels[idx]) / 255.0
                total += (0.2126 * r + 0.7152 * g + 0.0722 * b) * a
                weight += a
            }
        }
    }
    return weight > 0 ? total / weight : 0
}

/// Mean absolute difference between two frames, over the card area.
func meanAbsDiff(_ a: [UInt8], _ b: [UInt8], size: Int) -> Float {
    var total: Float = 0
    var count = 0
    let margin = size / 8
    for y in margin..<(size - margin) {
        for x in margin..<(size - margin) {
            let idx = (y * size + x) * 4
            for c in 0..<3 {
                total += abs(Float(a[idx+c]) - Float(b[idx+c])) / 255.0
            }
            count += 3
        }
    }
    return count > 0 ? total / Float(count) : 0
}

// MARK: - Run

print("=== Visual mix rigorous check ===")
print("Stage: \(stageSize)x\(stageSize), 121 progress values")
print("")

autoreleasepool {
    // Solid black and white for the monotonicity test.
    let black = makeSolidImage(width: 256, height: 256, r: 0, g: 0, b: 0)
    let white = makeSolidImage(width: 256, height: 256, r: 255, g: 255, b: 255)
    let blackWide = makeSolidImage(width: 456, height: 256, r: 0, g: 0, b: 0)
    let whiteWide = makeSolidImage(width: 456, height: 256, r: 255, g: 255, b: 255)

    // Real pictures for the end-match test.
    let realA = makeSquareTestImageA(size: 512)
    let realB = makeSquareTestImageB(size: 512)
    let realWide = makeWideTestImage(width: 910, height: 512)

    guard let texBlack = makeTexture(from: black),
          let texWhite = makeTexture(from: white),
          let texBlackWide = makeTexture(from: blackWide),
          let texWhiteWide = makeTexture(from: whiteWide),
          let texRealA = makeTexture(from: realA),
          let texRealB = makeTexture(from: realB),
          let texRealWide = makeTexture(from: realWide) else {
        print("FAIL cannot create textures"); exit(1)
    }

    let styleNames: [UInt32: String] = [
        1: "luma-dissolve", 2: "light-wipe", 3: "defocus-rack",
        4: "beat-strips", 5: "beat-tiles", 6: "diagonal-split",
        7: "push", 8: "zoom-through", 9: "echo-trails",
        10: "loop-stutter", 11: "mirror-fold", 12: "ripple-bloom",
        13: "hard-cut", 14: "grain-halftone", 15: "tape-stop",
        16: "glitch-blocks", 17: "colour-sweep",
    ]

    // Styles allowed larger steps between neighbours.
    let steppedStyles: Set<UInt32> = [4, 5, 13]
    let steppedMaxStep: Float = 0.2
    let normalMaxStep: Float = 0.06

    let progressCount = 121

    // Test both aspect pairs.
    let aspectPairs: [(String, Float, Float, MTLTexture, MTLTexture, MTLTexture, MTLTexture)] = [
        ("sq-sq", 1.0, 1.0, texBlack, texWhite, texWhite, texBlack),
        ("sq-wide", 1.0, 16.0/9.0, texBlack, texWhiteWide, texWhite, texBlackWide),
    ]

    for (pairName, outAspect, inAspect, outBlack, inWhite, outWhite, inBlack) in aspectPairs {
        print("--- Pair: \(pairName) (out \(outAspect), in \(inAspect)) ---")
        for (styleRaw, styleName) in styleNames.sorted(by: { $0.key < $1.key }) {
            let maxStepLimit = steppedStyles.contains(styleRaw) ? steppedMaxStep : normalMaxStep

            // Test both directions: black->white and white->black.
            for (direction, outTex, inTex, invert) in [
                ("b->w", outBlack, inWhite, false),
                ("w->b", outWhite, inBlack, true),
            ] as [(String, MTLTexture, MTLTexture, Bool)] {
                var shares: [Float] = []
                for i in 0..<progressCount {
                    let p = Float(i) / Float(progressCount - 1)
                    guard let pixels = render(style: styleRaw, progress: p,
                                               outgoing: outTex, incoming: inTex,
                                               outgoingAspect: outAspect, incomingAspect: inAspect,
                                               disableExactEnds: true) else {
                        print("FAIL \(pairName)/\(styleName)/\(direction) p=\(p): render failed")
                        failures += 1
                        continue
                    }
                    let luma = meanLuma(pixels, size: stageSize)
                    // With black outgoing and white incoming, luma IS the
                    // incoming share. With white outgoing and black incoming,
                    // 1-luma is the incoming share.
                    let share = invert ? 1.0 - luma : luma
                    shares.append(share)
                }

                guard shares.count == progressCount else { continue }

                let tag = "\(pairName)/\(styleName)/\(direction)"

                // End assertions.
                let shareAt001 = shares[1]  // p = 1/120 ≈ 0.0083
                let shareAt099 = shares[progressCount - 2]  // p = 119/120 ≈ 0.9917
                check(shareAt001 <= 0.03, "\(tag): share at p≈0.01 is \(String(format: "%.3f", shareAt001)) (<= 0.03)")
                check(shareAt099 >= 0.97, "\(tag): share at p≈0.99 is \(String(format: "%.3f", shareAt099)) (>= 0.97)")

                // Monotonicity: share never falls by more than 0.02.
                var maxFall: Float = 0
                var measuredMaxStep: Float = 0
                for i in 1..<shares.count {
                    let delta = shares[i] - shares[i-1]
                    if delta < 0 { maxFall = max(maxFall, -delta) }
                    let absDelta = abs(delta)
                    if absDelta > measuredMaxStep { measuredMaxStep = absDelta }
                }
                check(maxFall <= 0.02, "\(tag): max fall \(String(format: "%.3f", maxFall)) (<= 0.02)")

                // Step size: no step above the limit.
                if styleRaw == 13 {
                    // Hard cut: exactly one big step allowed.
                    var bigSteps = 0
                    for i in 1..<shares.count {
                        if abs(shares[i] - shares[i-1]) > normalMaxStep { bigSteps += 1 }
                    }
                    check(bigSteps <= 1, "\(tag): \(bigSteps) big steps (<= 1 for hard cut)")
                } else {
                    check(measuredMaxStep <= maxStepLimit, "\(tag): max step \(String(format: "%.3f", measuredMaxStep)) (<= \(maxStepLimit))")
                }
            }
        }
        print("")
    }

    // End-match test with real pictures.
    print("--- End match with real pictures ---")
    let realPairs: [(String, MTLTexture, MTLTexture, Float, Float)] = [
        ("sq-sq", texRealA, texRealB, 1.0, 1.0),
        ("sq-wide", texRealA, texRealWide, 1.0, 16.0/9.0),
    ]

    for (pairName, outTex, inTex, outAspect, inAspect) in realPairs {
        for (styleRaw, styleName) in styleNames.sorted(by: { $0.key < $1.key }) {
            // Render the outgoing alone (style 1 at p=0 with exact ends) as reference.
            guard let outRef = render(style: 1, progress: 0, outgoing: outTex, incoming: outTex,
                                       outgoingAspect: outAspect, incomingAspect: outAspect,
                                       disableExactEnds: false) else { continue }
            guard let inRef = render(style: 1, progress: 1, outgoing: inTex, incoming: inTex,
                                      outgoingAspect: inAspect, incomingAspect: inAspect,
                                      disableExactEnds: false) else { continue }

            guard let at0001 = render(style: styleRaw, progress: 0.001,
                                       outgoing: outTex, incoming: inTex,
                                       outgoingAspect: outAspect, incomingAspect: inAspect,
                                       disableExactEnds: true) else { continue }
            guard let at0999 = render(style: styleRaw, progress: 0.999,
                                       outgoing: outTex, incoming: inTex,
                                       outgoingAspect: outAspect, incomingAspect: inAspect,
                                       disableExactEnds: true) else { continue }

            let diffStart = meanAbsDiff(at0001, outRef, size: stageSize)
            let diffEnd = meanAbsDiff(at0999, inRef, size: stageSize)
            let tag = "\(pairName)/\(styleName)"
            check(diffStart < 0.02, "\(tag): diff at p=0.001 vs outgoing \(String(format: "%.4f", diffStart)) (< 0.02)")
            check(diffEnd < 0.02, "\(tag): diff at p=0.999 vs incoming \(String(format: "%.4f", diffEnd)) (< 0.02)")
        }
    }
}

// MARK: - Which style, and when

do {
    var director = VisualMixDirector()
    func pick(_ technique: VisualMixTechnique, _ a: String, _ b: String, loop: Bool = false, fade: Double = 12,
              same: Bool = false, gapless: Bool = false, dim: Bool = false) -> VisualMixStyle? {
        director.choose(technique: technique, isLoopMix: loop, fadeSeconds: fade, outgoingID: a, incomingID: b,
                        sameCover: same, isGapless: gapless, reduceMotion: false, dimFlashingLights: dim)
    }
    check(pick(.djBlend, "a", "b", same: true) == nil, "same cover: no visual mix")
    check(pick(.gapless, "c", "d", gapless: true) == nil, "gapless: no visual mix")
    var repeats = 0, flashes = 0, last: VisualMixStyle?
    var seen = Set<VisualMixStyle>()
    director.mode = .shuffle
    for i in 0..<400 {
        let style = pick(.djBlend, "s\(i)", "s\(i + 1)", dim: i >= 200)
        if style == last { repeats += 1 }
        if i >= 200, style?.isFlashing == true { flashes += 1 }
        if let style { seen.insert(style) }
        last = style
    }
    check(repeats == 0, "the same style never runs twice in a row")
    check(flashes == 0, "dimmed flashing lights: no flashing style")
    check(seen.count == VisualMixStyle.allCases.count, "shuffle reaches every style (\(seen.count))")
    check(VisualMixDirector.hash("a") == 0xE40C292C, "the seed is FNV-1a")

    // Every tempo, beat position and swap: rises, starts at 0, ends at 1, and
    // half way is the bass swap.
    for style in [VisualMixStyle.lumaDissolve, .beatStrips, .push, .hardCut] {
        var falls = 0, badEnds = 0, worstStep = 0.0
        for beat in [0.33, 0.5, 0.71] {
            for lead in stride(from: 0.0, to: 1.0, by: 0.13) {
                for swap in [nil, 0.3, 0.7] as [Double?] {
                    let timing = VisualMixTiming(bassSwapFraction: swap), fade = 9.4
                    var before = 0.0
                    for i in 0...2000 {
                        let raw = Double(i) / 2000
                        let since = (raw * fade + lead * beat).truncatingRemainder(dividingBy: beat)
                        let now = timing.map(raw, style: style, fadeSeconds: fade, beatSeconds: beat, sinceBeat: since)
                        if i == 0, abs(now) > 0.02 { badEnds += 1 }
                        if i == 2000, abs(now - 1) > 1e-6 { badEnds += 1 }
                        if now < before - 1e-6 { falls += 1 }
                        if i > 0 { worstStep = max(worstStep, now - before) }
                        before = now
                    }
                }
            }
        }
        check(falls == 0, "timing \(style): never runs backwards (\(falls))")
        check(badEnds == 0, "timing \(style): starts at 0 and ends at 1 (\(badEnds))")
        check(worstStep < 0.02, "timing \(style): no jump (\(String(format: "%.4f", worstStep)))")
    }
    let swapped = VisualMixTiming(bassSwapFraction: 0.3)
    check(abs(swapped.map(0.3, style: .lumaDissolve, fadeSeconds: 8, beatSeconds: nil, sinceBeat: 0) - 0.5) < 1e-9,
          "half way lands on the bass swap")
}

// MARK: - Contact sheets

/// Nine frames per style, 3 by 3, for a person to look at: the numbers above
/// cannot tell whether a style looks like anything.
func writeSheet(style: UInt32, name: String, outgoing: MTLTexture, incoming: MTLTexture,
                outgoingAspect: Float, incomingAspect: Float) {
    let cell = 256
    let steps: [Float] = [0, 0.12, 0.25, 0.38, 0.5, 0.62, 0.75, 0.88, 1]
    var sheet = [UInt8](repeating: 0, count: cell * 3 * cell * 3 * 4)
    var holes = 0
    for (index, step) in steps.enumerated() {
        guard let pixels = render(style: style, progress: step, outgoing: outgoing, incoming: incoming,
                                  outgoingAspect: outgoingAspect, incomingAspect: incomingAspect,
                                  disableExactEnds: false, size: cell) else { continue }
        let ox = (index % 3) * cell, oy = (index / 3) * cell
        for y in 0..<cell {
            for x in 0..<cell {
                let from = (y * cell + x) * 4, to = ((oy + y) * cell * 3 + ox + x) * 4
                for c in 0..<4 { sheet[to + c] = pixels[from + c] }
                if y > cell / 3, y < cell * 2 / 3, x > 8, x < cell - 8, pixels[from + 3] < 250 { holes += 1 }
            }
        }
    }
    check(holes == 0, "\(name): no see-through holes in the picture (\(holes))")
    let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let provider = CGDataProvider(data: Data(sheet) as CFData),
          let image = CGImage(width: cell * 3, height: cell * 3, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: cell * 3 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil,
                              shouldInterpolate: false, intent: .defaultIntent),
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { check(false, "\(name): contact sheet"); return }
    try? png.write(to: URL(fileURLWithPath: outputDir).appendingPathComponent(name + ".png"))
}

if let a = makeTexture(from: makeSquareTestImageA(size: 512)),
   let b = makeTexture(from: makeSquareTestImageB(size: 512)),
   let wide = makeTexture(from: makeWideTestImage(width: 910, height: 512)) {
    let names = ["luma-dissolve", "light-wipe", "defocus-rack", "beat-strips", "beat-tiles", "diagonal-split",
                 "push", "zoom-through", "echo-trails", "loop-stutter", "mirror-fold", "ripple-bloom",
                 "hard-cut", "grain-halftone", "tape-stop", "glitch-blocks", "colour-sweep"]
    for (index, name) in names.enumerated() {
        let style = UInt32(index + 1)
        writeSheet(style: style, name: "sq-sq-\(style)-\(name)", outgoing: a, incoming: b,
                   outgoingAspect: 1, incomingAspect: 1)
        writeSheet(style: style, name: "sq-wide-\(style)-\(name)", outgoing: a, incoming: wide,
                   outgoingAspect: 1, incomingAspect: 16.0 / 9.0)
    }
}

print("")
if failures > 0 {
    print("visual mix: \(failures) check(s) failed")
    exit(1)
}
print("visual mix checks passed")
