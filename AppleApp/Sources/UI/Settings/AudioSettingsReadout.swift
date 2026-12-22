import Foundation

/// Presentation never infers a measured result from a stored preference.
struct AudioSettingsReadout {
    var loaded = false
    var appleRenderer = false
    var outputStarted = false
    var sourceRate: UInt32 = 0
    var outputRate: UInt32 = 0
    var outputFormat = ""
    var bitPerfectActive = false
    var bitPerfectReason = ""
    var activeStages: [String] = []

    var processingBypass: String? {
        if appleRenderer { return String(localized: "Apple’s Dolby renderer is playing this song, so effects are off.") }
        if loaded && outputStarted && bitPerfectActive { return String(localized: "Bit-perfect output is on, so effects are off.") }
        return nil
    }
    func bitPerfectStatus(requested: Bool) -> String {
        guard loaded else { return String(localized: "Play a track to check exclusive output.") }
        if appleRenderer { return String(localized: "Inactive · Apple’s Dolby renderer is in use.") }
        guard outputStarted else { return String(localized: "Waiting for the output device.") }
        if bitPerfectActive { return String(localized: "Active · exclusive integer PCM confirmed by CoreAudio.") }
        guard requested else { return String(localized: "Off · standard CoreAudio output.") }
        if !bitPerfectReason.isEmpty && bitPerfectReason != "Bit-perfect output is off" { return String(localized: "Inactive · \(bitPerfectReason)") }
        return String(localized: "Inactive · requires a supported lossless stereo track and a direct output that grants exclusive access.")
    }
    static func pcmLabel(_ mode: String) -> String {
        switch mode {
        case "FLOAT_32": return "Float 32"
        case "PCM_16": return "PCM 16"
        case "PCM_24": return "PCM 24"
        case "": return String(localized: "Not reported")
        default: return String(localized: "Unknown format (\(mode))")
        }
    }
}
