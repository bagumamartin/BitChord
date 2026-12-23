import AVFoundation
import Foundation

/// What a receiver is told a track is. It plays AAC, MP3, FLAC, Opus, Vorbis
/// and WAV; anything else is either turned into FLAC here or refused.
enum CastMediaFormat {
    /// The type of a file, read from the file. Its name does not settle it: a
    /// cached YouTube track is Opus in WebM under an `.m4a` name, and Apple
    /// Lossless shares that name with AAC. Nil when a receiver cannot play it.
    static func contentType(ofFile path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count >= 12 else { return nil }
        let bytes = [UInt8](head)
        func has(_ text: String, at offset: Int = 0) -> Bool { bytes[offset...].starts(with: Array(text.utf8)) }
        if has("fLaC") { return "audio/flac" }
        if has("OggS") { return "audio/ogg" }
        if has("RIFF"), has("WAVE", at: 8) { return "audio/wav" }
        if bytes.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return "audio/webm" }
        if has("ID3") { return "audio/mpeg" }
        if bytes[0] == 0xFF, bytes[1] & 0xF6 == 0xF0 { return "audio/aac" }
        if bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0 { return "audio/mpeg" }
        if has("ftyp", at: 4) {
            guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return "audio/mp4" }
            let codec = file.fileFormat.streamDescription.pointee.mFormatID
            return [kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2].contains(codec) ? "audio/mp4" : nil
        }
        return nil
    }

    /// The type of a stream, from what its address or its resolver says.
    static func contentType(ofStream url: URL, codec: String?) -> String? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        if let mime = items?.first(where: { $0.name == "mime" })?.value { return mime }
        if codec == "Live HLS" || url.pathExtension.lowercased() == "m3u8" { return "application/x-mpegURL" }
        if url.pathExtension.lowercased() == "mpd" { return "application/dash+xml" }
        switch (codec ?? "").lowercased() {
        case "flac": return "audio/flac"
        case "mp3", "mpeg": return "audio/mpeg"
        case "opus": return "audio/webm"
        case "aac", "mp4", "m4a", "mp4a": return "audio/mp4"
        case "": break
        default: return nil
        }
        switch url.pathExtension.lowercased() {
        case "flac": return "audio/flac"
        case "mp3": return "audio/mpeg"
        case "ogg", "opus": return "audio/ogg"
        case "wav": return "audio/wav"
        case "webm": return "audio/webm"
        case "alac", "dsf", "dff", "aif", "aiff", "ec3", "ac3", "eac3": return nil
        default: return "audio/mp4"
        }
    }

    /// Drop every copy `flacCopy` has made.
    static func removeCopies() {
        let folder = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix("cast-") && name.hasSuffix(".flac") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// The same sound as FLAC, for what this device can read and a receiver
    /// cannot: Apple Lossless and AIFF. Nil for the rest (DSD, Dolby).
    static func flacCopy(of path: String) throws -> URL? {
        guard let source = try? AVAudioFile(forReading: URL(fileURLWithPath: path)), source.length > 0 else { return nil }
        let format = source.processingFormat
        let depth = source.fileFormat.streamDescription.pointee.mBitsPerChannel
        let formatFlags = source.fileFormat.streamDescription.pointee.mFormatFlags
        // Apple Lossless states its depth in the flags: 1 is 16-bit.
        let isALAC = source.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatAppleLossless
        let bits = isALAC ? (formatFlags == kAppleLosslessFormatFlag_16BitSourceData ? 16 : 24) : (depth == 16 ? 16 : 24)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("cast-\(UUID().uuidString).flac")
        do {
            let output = try AVAudioFile(forWriting: target, settings: [
                AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount, AVLinearPCMBitDepthKey: bits,
                AVEncoderBitDepthHintKey: bits,
            ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else { return nil }
            while source.framePosition < source.length {
                try Task.checkCancellation()
                try source.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                try output.write(from: buffer)
            }
            return target
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }
}
