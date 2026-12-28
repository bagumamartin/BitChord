import AVFoundation
import Observation
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@MainActor @Observable
final class AudioRouteState {
    static let shared = AudioRouteState()
    private(set) var name = String(localized: "System output")
    private(set) var kind = ""
    private(set) var previousKind = ""
    private(set) var spatialCapable = false
    private(set) var monoAudioEnabled = false
    /// Capability alone does not establish whether Apple is spatializing audio.
    private(set) var systemSpatialEnabled: Bool?
    private var uid = ""
    /// Told of the route after every refresh.
    @ObservationIgnored var onRefresh: (@MainActor (AudioRouteState) -> Void)?
    var earbudSide = EarbudIcon.Side.automatic
    var earbuds: EarbudIcon? { EarbudIcon(name) }


    func refresh(systemSpatialEnabled reported: Bool? = nil) {
        let oldKind = kind
        #if os(iOS)
        monoAudioEnabled = UIAccessibility.isMonoAudioEnabled
        let port = AVAudioSession.sharedInstance().currentRoute.outputs.first
        let newUID = port?.uid ?? ""
        if newUID != uid { systemSpatialEnabled = nil; uid = newUID; earbudSide = .automatic }
        name = port?.portName ?? String(localized: "System output")
        kind = port?.portType.rawValue ?? ""
        spatialCapable = port?.isSpatialAudioEnabled ?? false
        if let reported { systemSpatialEnabled = reported }
        if !spatialCapable { systemSpatialEnabled = false }
        #else
        let route = MacAudioRoutes.current()
        if route.name != name || route.kind != kind { earbudSide = .automatic }
        name = route.name; kind = route.kind
        // macOS does not expose AVAudioSession's confirmed spatial state.
        systemSpatialEnabled = nil
        #endif
        if kind != oldKind { previousKind = oldKind }
        // Addons that declare `checkValidLossless` sit out while this is false.
        PlaybackCodecCapabilities.shared.setLosslessOutput(value: carriesLossless)
        onRefresh?(self)
    }

    #if os(iOS)
    /// How long this route usually holds sound before it is heard, and the
    /// longest it can. iOS has given a Bluetooth headset two seconds; the
    /// engine then uses the usual figure. A longest of zero is a route where
    /// seconds can be real (AirPlay, a car) or that is none of these.
    var outputDelay: (usual: Double, longest: Double) {
        switch AVAudioSession.Port(rawValue: kind) {
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return (0.18, 0.6)
        case .builtInSpeaker, .builtInReceiver, .headphones, .usbAudio, .lineOut: return (0.04, 0.12)
        default: return (0, 0)
        }
    }
    #endif

    /// Whether this route can carry lossless audio. Bluetooth (AAC/SBC) is the
    /// one common route that cannot; wired, USB, built-in, HDMI and AirPlay can.
    var carriesLossless: Bool {
        LosslessRoute.permitsLossless(routeKind: kind)
    }

    var spatialDescription: String {
        if let systemSpatialEnabled { return systemSpatialEnabled ? String(localized: "Enabled by system") : String(localized: "Off") }
        return spatialCapable ? String(localized: "Available · System setting unknown") : String(localized: "Not reported")
    }
    var permitsCustomSpatial: Bool { systemSpatialEnabled != true && !monoAudioEnabled }

    /// The SF Symbol that best represents the active output route, used by the
    /// Now Playing output pill so the glyph matches what is actually playing.
    /// Reads the route name first (AirPods Pro, Beats, HomePod, …) and falls
    /// back to the port/transport kind, then to a platform-appropriate default.
    var routeSymbol: String {
        let lowered = name.lowercased()
        let kindLowered = kind.lowercased()

        // Named devices first — the name is the most specific signal we have.
        if let earbuds {
            return earbuds.symbol(earbudSide) { symbol in
                #if os(iOS)
                UIImage(systemName: symbol) != nil
                #else
                NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil
                #endif
            }
        }
        if lowered.contains("airpods max") { return "airpodsmax" }
        if lowered.contains("beats") {
            return lowered.contains("studio") || lowered.contains("solo") || lowered.contains("fit")
                ? "beats.headphones" : "beats.earphones"
        }
        if lowered.contains("homepod") { return "homepod.fill" }

        #if os(iOS)
        // Port-type detection on iOS.
        if kindLowered.contains("airplay") { return "airplayaudio" }
        if kindLowered.contains("caraudio") { return "car.fill" }
        if kindLowered.contains("usb") { return "cable.connector" }
        if kindLowered.contains("hdmi") { return "hifispeaker.fill" }
        if kindLowered.contains("bluetooth") || kindLowered.contains("headphones") || kindLowered.contains("headset") {
            return "headphones"
        }
        if kindLowered.contains("lineout") { return "hifispeaker.fill" }
        if kindLowered.contains("builtreceiver") { return "phone" }
        // The built-in speaker's port-type raw value is "Speaker" on iOS, not
        // "builtspeaker", so match the raw value and the lowered form alike.
        if kind == AVAudioSession.Port.builtInSpeaker.rawValue
            || kindLowered == "speaker" || kindLowered.contains("builtspeaker") {
            return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        }
        #else
        // Transport-kind detection on macOS.
        if kindLowered.contains("airplay") { return "airplayaudio" }
        if kindLowered.contains("bluetooth") { return "headphones" }
        if kindLowered.contains("usb") { return "cable.connector" }
        // Built-in speakers report a "Built-in" transport and a device name
        // like "MacBook Pro Speakers"; show the machine, not a hi-fi speaker.
        if kindLowered.contains("built-in") || kindLowered.contains("builtin")
            || lowered.contains("macbook") || lowered.contains("imac") || lowered.contains("mac ") {
            if lowered.contains("imac") || lowered.contains("mac studio") || lowered.contains("mac mini") {
                return "desktopcomputer"
            }
            return lowered.contains("macbook") ? "macbook" : "laptopcomputer"
        }
        #endif

        // Name-based fallback for speakers and displays.
        if lowered.contains("speaker") { return "hifispeaker.fill" }
        if lowered.contains("display") || lowered.contains("monitor") { return "display" }
        if lowered.contains("tv") || lowered.contains("television") { return "tv" }
        if lowered.contains("macbook") { return "macbook" }
        if lowered.contains("desktop") { return "desktopcomputer" }

        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #else
        return "laptopcomputer"
        #endif
    }

    /// The route name as shown under the Now Playing pill. The built-in
    /// speaker reports a generic port name ("Speaker"), so it gets a
    /// device-appropriate label; a Mac with a descriptive built-in name
    /// ("MacBook Pro Speakers") keeps it, and every other route keeps the
    /// name the system reported.
    var displayName: String {
        #if os(iOS)
        if kind == AVAudioSession.Port.builtInSpeaker.rawValue || name == "Speaker" {
            return UIDevice.current.userInterfaceIdiom == .pad ? "iPad Speaker" : "iPhone Speaker"
        }
        #else
        let lowered = name.lowercased()
        let kindLowered = kind.lowercased()
        let isBuiltIn = kindLowered.contains("built-in") || kindLowered.contains("builtin")
            || lowered.contains("macbook") || lowered.contains("imac") || lowered.contains("mac ")
        if isBuiltIn && (name.isEmpty || lowered == "speaker" || lowered == "built-in output") {
            return "Mac Speaker"
        }
        #endif
        return name
    }
}
