import Foundation
import Network
#if os(iOS)
import UIKit
#else
import Darwin
#endif

// MARK: - This device's identity

/// Who this device says it is in the Connect handshake. The id is generated
/// once and persisted, so a paired peer recognises this device across launches
/// and reconnects skip pairing.
enum ConnectIdentity {
    static let app = "bitchord-apple"

    static var id: String {
        let key = "connect.device.id"
        if let stored = UserDefaults.standard.string(forKey: key), !stored.isEmpty {
            return stored
        }
        let fresh = ConnectCrypto.randomId()
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    static var name: String {
        #if os(iOS)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? "Mac"
        #endif
    }

    static var platform: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
        #else
        "macOS"
        #endif
    }

    static var form: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "phone"
        #else
        macForm
        #endif
    }

    #if os(macOS)
    /// A MacBook is a laptop; anything else is a desktop. There is no API for
    /// this, so the model string is the honest source.
    private static var macForm: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "desktop" }
        var model = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &model, &size, nil, 0) == 0 else { return "desktop" }
        return String(cString: model).contains("MacBook") ? "laptop" : "desktop"
    }
    #endif

    /// This device's hello. `known` is set by the listener when it holds a
    /// pairing key for the dialler.
    static func hello(nonce: Data, known: Bool? = nil) -> ConnectHello {
        ConnectHello(
            id: id, name: name, platform: platform, form: form, app: app,
            nonce: nonce.base64EncodedString(), known: known
        )
    }
}

// MARK: - Discovered devices

/// A device found on the network via Bonjour. The id and name come from the
/// TXT record; the host and port are resolved only when the user connects.
struct ConnectDiscoveredDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    /// The Bonjour instance name, needed to resolve the service at dial time.
    let serviceName: String
    let domain: String
}

// MARK: - Browsing

/// Watches `_bitchord._tcp` on the local network.
///
/// The browser runs for as long as the app does; the list it reports is the
/// raw discovery feed, and `ConnectManager` merges it with paired devices and
/// the live connection for the UI.
final class ConnectBrowser: @unchecked Sendable {
    private var browser: NWBrowser?
    private let lock = NSLock()
    private var devices: [ConnectDiscoveredDevice] = []

    /// Called on the browser's queue with the full current list.
    var onDevicesChanged: (@Sendable ([ConnectDiscoveredDevice]) -> Void)?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: ConnectProtocol.service, domain: nil),
            using: .tcp
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.rebuild(from: results)
        }
        browser.stateUpdateHandler = { state in
            switch state {
            case .failed(let error):
                NSLog("[BitChord] Connect browser failed: %@", error.localizedDescription)
            case .waiting(let error):
                NSLog("[BitChord] Connect browser waiting: %@", error.localizedDescription)
            default:
                break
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
        var found: [ConnectDiscoveredDevice] = []
        for result in results {
            guard case let .service(name, type, domain, _) = result.endpoint else { continue }
            guard type.replacingOccurrences(of: ".", with: "") ==
                    ConnectProtocol.service.replacingOccurrences(of: ".", with: "") else { continue }

            var id: String?
            var displayName: String?
            if case let .bonjour(txtRecord) = result.metadata {
                id = txtRecord["id"]
                displayName = txtRecord["name"]
            }
            // Our own advertisement must not list itself.
            if id == ConnectIdentity.id { continue }

            found.append(ConnectDiscoveredDevice(
                id: id ?? name,
                name: displayName ?? name,
                serviceName: name,
                domain: domain
            ))
        }
        found.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        lock.lock()
        devices = found
        lock.unlock()
        onDevicesChanged?(found)
    }
}

// MARK: - Resolving a service to host and port

/// Resolves a Bonjour service to the host and port a WebSocket URL needs.
///
/// `NWBrowser` hands out service endpoints, but `URLSessionWebSocketTask`
/// dials a `ws://host:port/connect` URL, so the service is resolved through
/// Foundation's `NetService` at the moment the user asks to connect. mDNS
/// being blocked on a hotspot or corporate Wi-Fi is exactly when this fails,
/// which is why the sheet also offers a manual host and port entry.
enum ConnectServiceResolver {
    static func resolve(name: String, type: String, domain: String,
                        timeout: TimeInterval = 5) async -> (host: String?, port: UInt16?) {
        let resolver = Resolution()
        return await resolver.resolve(name: name, type: type, domain: domain, timeout: timeout)
    }

    private final class Resolution: NSObject, NetServiceDelegate, @unchecked Sendable {
        private var service: NetService?
        private var continuation: CheckedContinuation<(String?, UInt16?), Never>?

        func resolve(name: String, type: String, domain: String,
                     timeout: TimeInterval) async -> (String?, UInt16?) {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                let service = NetService(
                    domain: domain.isEmpty ? "local." : (domain.hasSuffix(".") ? domain : domain + "."),
                    type: type.hasSuffix(".") ? type : type + ".",
                    name: name
                )
                service.delegate = self
                self.service = service
                service.schedule(in: .main, forMode: .common)
                service.resolve(withTimeout: timeout)
            }
        }

        func netServiceDidResolveAddress(_ sender: NetService) {
            let port = sender.port > 0 && sender.port <= Int(UInt16.max) ? UInt16(sender.port) : nil
            finish(sender.hostName, port)
        }

        func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
            finish(nil, nil)
        }

        private func finish(_ host: String?, _ port: UInt16?) {
            service?.stop()
            service = nil
            continuation?.resume(returning: (host, port))
            continuation = nil
        }
    }
}
