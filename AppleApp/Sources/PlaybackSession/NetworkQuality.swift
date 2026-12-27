import Foundation
import Network
import Observation
import BitChordShared

/// Wi-Fi vs cellular (metered) for per-network quality ceilings.
@MainActor
@Observable
final class NetworkQuality {
    static let shared = NetworkQuality()
    private(set) var metered = false
    /// True on cellular / personal hotspot paths (`path.isExpensive`).
    private(set) var expensive = false
    /// True when iOS/macOS Low Data Mode is enabled (`path.isConstrained`).
    private(set) var constrained = false
    private(set) var connected = true
    @ObservationIgnored private let monitor = NWPathMonitor()
    /// Which interface carries traffic, and whether it is up. A change here is
    /// what strands a request on a dead socket (leaving Wi-Fi, a VPN coming up).
    @ObservationIgnored private var pathSignature: String?
    /// Bumped on every real path change, for anything that wants to retry.
    private(set) var pathChanges = 0

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let isExpensive = path.isExpensive
            let isConstrained = path.isConstrained
            let isMetered = isExpensive || isConstrained
            let signature = "\(path.status)|" + path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
                .map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
            Task { @MainActor in
                guard let self else { return }
                let wasConnected = self.connected
                self.expensive = isExpensive
                self.constrained = isConstrained
                self.metered = isMetered; self.connected = path.status == .satisfied
                StreamDownloadBridge.shared.networkStatus(available: self.connected)
                AppSettings.shared.setMeteredConnection(value: KotlinBoolean(bool: isMetered))
                DownloadStore.shared.networkPolicyChanged()
                if let previous = self.pathSignature, previous != signature {
                    self.pathChanges += 1
                    VideoThroughput.shared.forget(metered: isMetered)
                    // Active streams drop requests on the old path and resume at
                    // their offsets, rather than waiting out a socket timeout.
                    if self.connected && wasConnected { StreamDownloadBridge.shared.networkChanged() }
                } else if self.pathSignature == nil {
                    VideoThroughput.shared.launched(metered: isMetered)
                }
                self.pathSignature = signature
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    var maxKbps: Swift.Int32 {
        AppSettings.shared.effectiveAudioQuality(metered: metered).maxKbps
    }

    var canvasAllowed: Bool {
        if constrained { return false }
        if AnalysisResourceGovernor.shared.isBatterySaverActive { return false }
        let enabled = PlatformSettings.shared.getBoolean(key: "animated_canvas", default: true)
        if !enabled { return false }
        if metered {
            return PlatformSettings.shared.getBoolean(key: "canvas_over_cellular", default: false)
        }
        return true
    }

    /// Whether speculative Lock Screen animated artwork download/export is
    /// permitted on the current network and power state.
    var lockScreenCanvasAllowed: Bool {
        guard canvasAllowed else { return false }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        return PlatformSettings.shared.getBoolean(key: "lock_screen_animated_artwork", default: true)
    }

    /// Whether automatic post-start lossless/substitute upgrades (which download
    /// a second copy of the track) are allowed. Disabled on cellular, Low Data
    /// Mode, Low Power Mode, and Battery Saver; explicit manual upgrades remain
    /// available.
    var automaticQualityUpgradeAllowed: Bool {
        connected
            && !metered
            && !constrained
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
            && !AnalysisResourceGovernor.shared.isBatterySaverActive
    }
}
