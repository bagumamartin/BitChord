import Foundation

/// The queue identifies a recording; the resolved origin identifies the stream actually used.
enum PlaybackSourceLabel {
    static func name(origin: String?, source: String, isLocal: Bool) -> String? {
        switch origin {
        case "substitute": return String(localized: "Alternative source")
        case "youtube": return "YouTube"
        case "cache": return String(localized: "Cached audio")
        case "local": return String(localized: "Local files")
        default:
            if isLocal { return String(localized: "Local files") }
            if source.hasPrefix("yt:") { return "YouTube" }
            if source.hasPrefix("src:") { return String(localized: "Add-on") }
            if source.hasPrefix("saavn:") { return "JioSaavn" }
            return nil
        }
    }
}

