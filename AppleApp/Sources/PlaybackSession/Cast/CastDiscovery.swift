import Foundation
import Network

/// A Cast receiver found on the local network via Bonjour.
struct CastDevice: Identifiable, Equatable, Sendable {
    /// The TXT `id` — stable across reboots, unlike the host address.
    let id: String
    /// The TXT `fn` — the name the user gave the device.
    let name: String
    /// The TXT `md` — model name, shown as a subtitle.
    let model: String
    /// The advertised service, which is what is dialed: the system looks up its
    /// address then, so a device that has moved is still found.
    let endpoint: NWEndpoint
}

/// Browses `_googlecast._tcp` and reports the receivers it finds.
///
/// The browser runs only while the picker is open or a session is active —
/// browsing keeps the local-network radio awake and shows the system's
/// local-network prompt, so it should not run forever in the background.
final class CastBrowser: @unchecked Sendable {
    static let serviceType = "_googlecast._tcp"

    private var browser: NWBrowser?
    private let lock = NSLock()
    private var devices: [CastDevice] = []

    /// Called on the browser's queue with the full current list.
    var onDevicesChanged: (@Sendable ([CastDevice]) -> Void)?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil),
            using: .tcp
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.rebuild(from: results)
        }
        browser.stateUpdateHandler = { state in
            if case let .failed(error) = state {
                NSLog("[BitChord] Cast browser failed: %@", error.localizedDescription)
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        lock.lock()
        devices = []
        lock.unlock()
    }

    private func rebuild(from results: Set<NWBrowser.Result>) {
        var found: [CastDevice] = []
        for result in results {
            guard case let .service(name, type, _, _) = result.endpoint else { continue }
            guard type == Self.serviceType else { continue }

            var id: String?
            var friendlyName: String?
            var model: String?
            if case let .bonjour(txtRecord) = result.metadata {
                id = txtRecord["id"]
                friendlyName = txtRecord["fn"]
                model = txtRecord["md"]
            }

            found.append(CastDevice(
                id: id ?? name,
                name: friendlyName ?? name,
                model: model ?? "",
                endpoint: result.endpoint
            ))
        }
        found.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        lock.lock()
        devices = found
        lock.unlock()
        onDevicesChanged?(found)
    }
}
