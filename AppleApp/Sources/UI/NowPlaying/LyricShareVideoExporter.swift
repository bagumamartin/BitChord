import Foundation
import AVFoundation
import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Configuration for a timed lyric share video export.
///
/// `PageTint` carries SwiftUI `Color` values, which are not `Sendable`; the
/// configuration is constructed on the main actor and read from the export
/// task, so it is marked `@unchecked Sendable` with that handoff in mind.
struct LyricShareVideoConfiguration: @unchecked Sendable {
    /// The timed lines to animate, from [TimedShareLineBuilder].
    var lines: [TimedShareLine]
    var title: String
    var artist: String
    var tint: ArtworkPalette.PageTint
    var artwork: Data?
    var artworkUrl: String?
    /// Local permitted audio only. The caller passes a file URL for a track
    /// already on disk and readable by this process. Nil produces a silent
    /// video. Streamed or remote audio is never fetched here.
    var audioFileURL: URL?
    /// Where in the audio file the export begins, in seconds. The lyric
    /// timings are already relative to this offset.
    var audioOffsetSeconds: Double = 0
    /// The output pixel dimensions.
    var size: CGSize = CGSize(width: 1080, height: 1080)
    var frameRate: Int32 = 30
}

/// Progress reported during an export.
struct LyricShareVideoExportProgress: Equatable, Sendable {
    /// 0…1 through the video frames.
    var fractionComplete: Double
    /// The timestamp of the frame being written, in seconds.
    var currentTimeSeconds: Double
    /// The total duration of the video, in seconds.
    var totalTimeSeconds: Double
}

/// The outcome of an export.
enum LyricShareVideoExportResult: @unchecked Sendable {
    case success(fileURL: URL)
    case cancelled
    case failed(error: Error)
}

/// Errors specific to lyric video export.
enum LyricShareVideoExportError: LocalizedError, Sendable {
    case noTimedLines
    case audioNotReadable
    case writerSetupFailed
    case pixelBufferPoolUnavailable
    case frameRenderFailed

    var errorDescription: String? {
        switch self {
        case .noTimedLines:
            return String(localized: "No timed lyrics to export.")
        case .audioNotReadable:
            return String(localized: "The audio file could not be read.")
        case .writerSetupFailed:
            return String(localized: "The video writer could not be started.")
        case .pixelBufferPoolUnavailable:
            return String(localized: "The frame buffer could not be allocated.")
        case .frameRenderFailed:
            return String(localized: "A video frame could not be rendered.")
        }
    }
}

/// Exports an animated timed-lyric video via AVFoundation.
///
/// Frames are rendered from [LyricShareVideoCard] on the main actor —
/// `ImageRenderer` is main-actor work — and encoded into an H.264 track by
/// `AVAssetWriter` on a background queue. When the configuration carries a
/// local audio file URL, an AAC audio track is read from that file and muxed
/// in; the audio is only ever read from a file the caller supplies, never
/// fetched from the network.
///
/// Cancellation is cooperative. The export checks `Task.isCancelled` between
/// frames and also honours an explicit [CancellationHandle], so the UI can
/// cancel without needing the task reference. A cancelled export deletes its
/// partial output file.
enum LyricShareVideoExporter {

    /// A thread-safe handle that can cancel an in-flight export.
    ///
    /// The handle outlives any single `export` call's stack frame, so the UI
    /// can hold it in state and call `cancel()` from a button action while the
    /// export runs on a background task.
    final class CancellationHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var _cancelled = false
        private weak var _writer: AVAssetWriter?
        private weak var _reader: AVAssetReader?

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return _cancelled
        }

        func cancel() {
            lock.lock()
            _cancelled = true
            let writer = _writer
            let reader = _reader
            lock.unlock()
            writer?.cancelWriting()
            reader?.cancelReading()
        }

        fileprivate func attach(writer: AVAssetWriter?, reader: AVAssetReader?) {
            lock.lock()
            _writer = writer
            _reader = reader
            let already = _cancelled
            lock.unlock()
            if already {
                writer?.cancelWriting()
                reader?.cancelReading()
            }
        }
    }

    /// Export a timed lyric video.
    ///
    /// - Parameters:
    ///   - configuration: What to render and which audio to mux.
    ///   - outputURL: Where to write the finished `.mp4`. Any existing file at
    ///     this URL is replaced. A cancelled or failed export leaves no file.
    ///   - handle: An optional cancellation handle. The export also stops when
    ///     the surrounding task is cancelled.
    ///   - onProgress: Called on the main actor as frames are written.
    /// - Returns: The export result.
    static func export(
        configuration: LyricShareVideoConfiguration,
        to outputURL: URL,
        handle: CancellationHandle? = nil,
        onProgress: @escaping @MainActor (LyricShareVideoExportProgress) -> Void
    ) async -> LyricShareVideoExportResult {
        let resolvedHandle = handle ?? CancellationHandle()

        guard !configuration.lines.isEmpty else {
            return .failed(error: LyricShareVideoExportError.noTimedLines)
        }

        try? FileManager.default.removeItem(at: outputURL)

        // MARK: Writer setup

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            return .failed(error: error)
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(configuration.size.width),
            AVVideoHeightKey: Int(configuration.size.height),
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false

        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: Int(configuration.size.width),
            kCVPixelBufferHeightKey as String: Int(configuration.size.height),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: pixelBufferAttributes
        )

        guard writer.canAdd(videoInput) else {
            return .failed(error: LyricShareVideoExportError.writerSetupFailed)
        }
        writer.add(videoInput)

        // MARK: Audio setup (local file only)

        var audioInput: AVAssetWriterInput?
        var audioReader: AVAssetReader?
        var audioReaderOutput: AVAssetReaderTrackOutput?

        if let audioURL = configuration.audioFileURL {
            let asset = AVAsset(url: audioURL)
            do {
                let reader = try AVAssetReader(asset: asset)
                guard let track = asset.tracks(withMediaType: .audio).first else {
                    return .failed(error: LyricShareVideoExportError.audioNotReadable)
                }
                // Request LPCM so the writer can encode to AAC regardless of
                // the source format.
                let outputSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
                guard reader.canAdd(output) else {
                    return .failed(error: LyricShareVideoExportError.audioNotReadable)
                }
                reader.add(output)

                // Seek the reader to the export's start offset.
                let startTime = CMTime(
                    seconds: configuration.audioOffsetSeconds,
                    preferredTimescale: 600
                )
                reader.timeRange = CMTimeRange(
                    start: startTime,
                    duration: CMTime(
                        seconds: configuration.lines.last?.endSeconds ?? 0,
                        preferredTimescale: 600
                    )
                )

                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 128_000,
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                input.expectsMediaDataInRealTime = false
                guard writer.canAdd(input) else {
                    return .failed(error: LyricShareVideoExportError.writerSetupFailed)
                }
                writer.add(input)

                audioInput = input
                audioReader = reader
                audioReaderOutput = output
            } catch {
                return .failed(error: LyricShareVideoExportError.audioNotReadable)
            }
        }

        resolvedHandle.attach(writer: writer, reader: audioReader)

        // MARK: Start writing

        guard writer.startWriting() else {
            return .failed(error: LyricShareVideoExportError.writerSetupFailed)
        }
        writer.startSession(atSourceTime: .zero)

        if let reader = audioReader, !reader.startReading() {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            return .failed(error: LyricShareVideoExportError.audioNotReadable)
        }

        // MARK: Frame loop

        let totalDuration = configuration.lines.last?.endSeconds ?? 0
        guard totalDuration > 0 else {
            writer.cancelWriting()
            audioReader?.cancelReading()
            try? FileManager.default.removeItem(at: outputURL)
            return .failed(error: LyricShareVideoExportError.noTimedLines)
        }

        let frameDuration = CMTime(value: 1, timescale: configuration.frameRate)
        let totalFrames = Int(ceil(totalDuration * Double(configuration.frameRate)))

        var frameIndex = 0
        var failure: Error?

        while frameIndex < totalFrames && failure == nil {
            if Task.isCancelled || resolvedHandle.isCancelled {
                writer.cancelWriting()
                audioReader?.cancelReading()
                try? FileManager.default.removeItem(at: outputURL)
                return .cancelled
            }

            // Backpressure: wait until the input can take another buffer.
            while !videoInput.isReadyForMoreMediaData {
                if Task.isCancelled || resolvedHandle.isCancelled {
                    writer.cancelWriting()
                    audioReader?.cancelReading()
                    try? FileManager.default.removeItem(at: outputURL)
                    return .cancelled
                }
                try? await Task.sleep(nanoseconds: 2_000_000) // 2 ms
            }

            let presentationTime = CMTimeMultiply(frameDuration, multiplier: Int32(frameIndex))
            let timeSeconds = Double(frameIndex) / Double(configuration.frameRate)

            let buffer = await renderFrame(
                configuration: configuration,
                timeSeconds: timeSeconds,
                adaptor: adaptor
            )

            guard let pixelBuffer = buffer else {
                failure = LyricShareVideoExportError.frameRenderFailed
                break
            }

            guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
                failure = writer.error ?? LyricShareVideoExportError.writerSetupFailed
                break
            }

            let progress = LyricShareVideoExportProgress(
                fractionComplete: Double(frameIndex + 1) / Double(totalFrames),
                currentTimeSeconds: timeSeconds,
                totalTimeSeconds: totalDuration
            )
            await MainActor.run { onProgress(progress) }

            frameIndex += 1
        }

        // MARK: Finish or tear down

        if let failure {
            writer.cancelWriting()
            audioReader?.cancelReading()
            try? FileManager.default.removeItem(at: outputURL)
            return .failed(error: failure)
        }

        if Task.isCancelled || resolvedHandle.isCancelled {
            writer.cancelWriting()
            audioReader?.cancelReading()
            try? FileManager.default.removeItem(at: outputURL)
            return .cancelled
        }

        videoInput.markAsFinished()

        // Drain the audio reader into the audio input.
        if let audioInput, let readerOutput = audioReaderOutput {
            while let sampleBuffer = readerOutput.copyNextSampleBuffer() {
                if Task.isCancelled || resolvedHandle.isCancelled {
                    writer.cancelWriting()
                    audioReader?.cancelReading()
                    try? FileManager.default.removeItem(at: outputURL)
                    return .cancelled
                }
                while !audioInput.isReadyForMoreMediaData {
                    if Task.isCancelled || resolvedHandle.isCancelled {
                        writer.cancelWriting()
                        audioReader?.cancelReading()
                        try? FileManager.default.removeItem(at: outputURL)
                        return .cancelled
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                guard audioInput.append(sampleBuffer) else { break }
            }
            audioInput.markAsFinished()
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }

        if writer.status == .completed {
            return .success(fileURL: outputURL)
        }

        let error = writer.error ?? LyricShareVideoExportError.writerSetupFailed
        try? FileManager.default.removeItem(at: outputURL)
        return .failed(error: error)
    }

    /// Render a single frame of the animation on the main actor and return it
    /// as a pixel buffer from the adaptor's pool.
    @MainActor
    private static func renderFrame(
        configuration: LyricShareVideoConfiguration,
        timeSeconds: Double,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        // Which line is being sung at this timestamp.
        let activeIndex = configuration.lines.firstIndex { line in
            !line.isGap && timeSeconds >= line.startSeconds && timeSeconds < line.endSeconds
        }

        let card = LyricShareVideoCard(
            lines: configuration.lines,
            activeLineIndex: activeIndex,
            timeSeconds: timeSeconds,
            title: configuration.title,
            artist: configuration.artist,
            tint: configuration.tint,
            artwork: configuration.artwork,
            artworkUrl: configuration.artworkUrl,
            size: configuration.size
        )

        let renderer = ImageRenderer(content: card)
        renderer.scale = 1.0 // The card is laid out at the output size already.

        #if os(iOS)
        guard let uiImage = renderer.uiImage, let cgImage = uiImage.cgImage else {
            return nil
        }
        #else
        guard let nsImage = renderer.nsImage,
              let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            return nil
        }
        #endif

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}
