import Foundation
import Network
import BitChordShared

/// A URLSession transport that routes each request through the proxy the
/// shared `ProxyRouter` decides for its host.
///
/// URLSession takes a proxy as a whole-session configuration — there is no
/// per-request hook a routing table can be installed into — so this keeps one
/// session per distinct proxy endpoint and hands out the right one when a
/// request is planned. The decision comes from the Kotlin `ProxyRouter` via
/// `SourceResolverBridge.proxyConfigFor`, which fails closed: a route that is
/// enabled but unusable comes back as `"error"` and the call fails here rather
/// than connecting direct.
///
/// ## What is and is not enforced
///
/// **HTTP/HTTPS proxies** are enforced via `connectionProxyDictionary`, or, when
/// the proxy needs a login, via `proxyConfigurations` as SOCKS5 is.
///
/// **SOCKS5 proxies** are enforced via `proxyConfigurations` with a
/// Network.framework SOCKSv5 `ProxyConfiguration` (iOS 17 / macOS 14 and
/// later; this app's minimums are iOS 18 / macOS 15). Credentials are applied
/// to the configuration itself and `allowFailover` is off, so a proxy that
/// fails fails the request — it never falls back to a direct connection.
///
/// **WebSocket handshakes** (party socket, Discord gateway) take their proxy
/// from `proxyConfigurations` too — `connectionProxyDictionary` is not
/// consulted for the upgrade — so `webSocketSession(for:)` expresses an HTTP
/// endpoint as an HTTP CONNECT proxy configuration and a SOCKS5 endpoint as a
/// SOCKSv5 one. `ConnectSession` stays direct: it is LAN-only by design.
///
/// **Addon calls made through the Kotlin Ktor/Darwin client** are enforced by
/// the Kotlin `ProxyHttpClients` cache, which mirrors this transport's
/// one-client-per-endpoint arrangement. The shared `Http` seam, the InnerTubeX
/// extraction stack, party sync REST calls, and the native decoder's ureq
/// agent all honor the same route table — see `ProxyRouter` for the full
/// enforcement matrix.
///
/// Every session this transport vends refuses redirects at the delegate
/// level. The caller walks redirects manually so each hop can be checked
/// against the sandbox policy and re-routed through the proxy table.
final class ProxyTransport: NSObject {
    static let shared = ProxyTransport()

    /// The result of asking the router where a URL should go.
    enum Route {
        /// No proxy configured for this host; connect directly.
        case direct
        /// Route through the named proxy endpoint.
        case proxy(protocol: String, host: String, port: Int, username: String, password: String)
        /// The route names a protocol no transport here speaks (anything
        /// other than HTTP, HTTPS or SOCKS5).
        case unsupported(String)
        /// The route is enabled but its endpoint is missing or invalid.
        case failClosed(String)
    }

    private let lock = NSLock()
    private var sessions: [String: URLSession] = [:]
    // Delegates are retained alongside their sessions; URLSession holds its
    // delegate weakly.
    private var delegates: [String: ProxySessionDelegate] = [:]
    private var routeObservers: [() -> Void] = []

    /// For transports that keep proxied sessions of their own and must drop them
    /// when the routes change.
    func onRoutesChanged(_ observer: @escaping () -> Void) {
        lock.lock()
        routeObservers.append(observer)
        lock.unlock()
    }

    // MARK: - Route decision

    /// Ask the router where [url] goes. Never returns `.direct` when a proxy
    /// is configured but unusable — that case is `.failClosed`.
    func route(for url: URL) -> Route {
        let json = SourceResolverBridge.shared.proxyConfigFor(url: url.absoluteString)
        guard let data = json.data(using: .utf8),
              let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mode = doc["mode"] as? String
        else {
            return .failClosed(String(localized: "Proxy route could not be read"))
        }
        switch mode {
        case "direct":
            return .direct
        case "proxy":
            let proto = (doc["protocol"] as? String ?? "HTTP").uppercased()
            let host = doc["host"] as? String ?? ""
            let port = doc["port"] as? Int ?? 0
            let username = doc["username"] as? String ?? ""
            let password = doc["password"] as? String ?? ""
            guard !host.isEmpty, port > 0, port <= 65535 else {
                return .failClosed(String(localized: "Proxy endpoint is incomplete"))
            }
            guard proto == "HTTP" || proto == "HTTPS" || proto == "SOCKS5" else {
                return .unsupported(
                    String(localized: "This proxy type is not supported; the request was not sent")
                )
            }
            return .proxy(
                protocol: proto, host: host, port: port,
                username: username, password: password
            )
        default:
            return .failClosed(doc["message"] as? String ?? String(localized: "Proxy route is not usable"))
        }
    }

    /// The session to use for a request to [url], or nil when the route
    /// fails closed, names an unsupported protocol, or names an endpoint
    /// that cannot be expressed as a proxy configuration. The caller must
    /// not fall back to a direct session when this returns nil — that is the
    /// leak this transport exists to prevent.
    func session(for url: URL) -> URLSession? {
        switch route(for: url) {
        case .direct:
            return directSession
        case .proxy(let proto, let host, let port, let username, let password):
            return proxiedSession(
                protocol: proto, host: host, port: port,
                username: username, password: password
            )
        case .unsupported, .failClosed:
            return nil
        }
    }

    /// The error to surface when [session] returned nil for [url].
    func routeError(for url: URL) -> String {
        switch route(for: url) {
        case .unsupported(let message), .failClosed(let message):
            return message
        case .direct, .proxy:
            return String(localized: "Proxy route is not usable")
        }
    }

    /// Drop every cached proxied session. Called when the source list
    /// changes, so a session opened through an old route cannot carry the
    /// next request around a new one.
    func invalidateProxiedSessions() {
        lock.lock()
        let old = sessions
        sessions.removeAll()
        delegates.removeAll()
        let observers = routeObservers
        lock.unlock()
        for session in old.values {
            session.invalidateAndCancel()
        }
        for observer in observers { observer() }
    }

    // MARK: - Sessions

    private lazy var directSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 4
        let delegate = ProxySessionDelegate(username: "", password: "")
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        lock.lock()
        delegates["direct"] = delegate
        lock.unlock()
        return session
    }()

    private func proxiedSession(
        protocol proto: String, host: String, port: Int,
        username: String, password: String
    ) -> URLSession? {
        // The cache key includes the protocol, host, port and the username —
        // the credentials' identity — but not the password: two sources may
        // share an endpoint with different logins, and a password rotation is
        // picked up when the source list republishes and
        // invalidateProxiedSessions() runs.
        let key = "\(proto)://\(username)@\(host):\(port)"
        lock.lock()
        defer { lock.unlock() }
        if let existing = sessions[key] { return existing }

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 4

        // A login has to go this way too: URLSession never offers the names in
        // `connectionProxyDictionary` to a proxy that asks, nor asks the delegate.
        if proto == "SOCKS5" || !username.isEmpty {
            // SOCKS5 rides on Network.framework proxy configurations — the
            // only proxy API URLSession has for it. nil here means the
            // endpoint could not be expressed as a configuration, and the
            // caller fails closed rather than vending a direct session.
            guard let proxyConfig = Self.proxyConfiguration(
                protocol: proto, host: host, port: port,
                username: username, password: password
            ) else { return nil }
            config.proxyConfigurations = [proxyConfig]
        } else {
            config.connectionProxyDictionary = Self.httpProxyDictionary(
                host: host, port: port, username: username, password: password
            )
        }

        let delegate = ProxySessionDelegate(username: username, password: password)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        sessions[key] = session
        delegates[key] = delegate
        return session
    }

    // MARK: - WebSocket sessions

    /// The session to use for a WebSocket handshake to [url], or nil when the
    /// route fails closed or names an unsupported protocol. The caller must
    /// not fall back to a direct session when this returns nil — that is the
    /// leak this transport exists to prevent.
    ///
    /// A web socket task takes its proxy from the session's
    /// `proxyConfigurations`; `connectionProxyDictionary` is not consulted
    /// for the upgrade. Both proxy kinds are therefore expressed as
    /// Network.framework configurations here — an HTTP endpoint as an HTTP
    /// CONNECT proxy, a SOCKS5 endpoint as a SOCKSv5 proxy — with credentials
    /// applied to the configuration and failover off.
    ///
    /// The session is new per call, not cached: the socket owners invalidate
    /// their session when the socket closes, and a cached session would let
    /// one socket tear down another's transport.
    ///
    /// [url] may name `ws`/`wss`; the router decides per http/https host, so
    /// the scheme is mapped back before the table is asked.
    func webSocketSession(
        for url: URL,
        delegate: URLSessionDelegate? = nil,
        delegateQueue: OperationQueue? = nil
    ) -> URLSession? {
        switch route(for: Self.routeURL(for: url)) {
        case .direct:
            return URLSession(configuration: .default, delegate: delegate, delegateQueue: delegateQueue)
        case .proxy(let proto, let host, let port, let username, let password):
            guard let proxyConfig = Self.proxyConfiguration(
                protocol: proto, host: host, port: port,
                username: username, password: password
            ) else { return nil }
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            config.proxyConfigurations = [proxyConfig]
            return URLSession(configuration: config, delegate: delegate, delegateQueue: delegateQueue)
        case .unsupported, .failClosed:
            return nil
        }
    }

    /// The error to surface when [webSocketSession] returned nil for [url].
    func webSocketRouteError(for url: URL) -> String {
        routeError(for: Self.routeURL(for: url))
    }

    /// The router decides per http/https host; a socket URL names the same
    /// host under `ws`/`wss`, so the scheme is mapped back before asking.
    private static func routeURL(for url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme
        else { return url }
        switch scheme.lowercased() {
        case "ws": components.scheme = "http"
        case "wss": components.scheme = "https"
        default: return url
        }
        return components.url ?? url
    }

    // MARK: - Proxy configurations

    /// The `connectionProxyDictionary` for an HTTP endpoint, with credentials
    /// when the endpoint names a login. Internal so the download transport's
    /// foreground proxied sessions carry the identical configuration.
    static func httpProxyDictionary(
        host: String, port: Int, username: String, password: String
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "HTTPEnable": 1,
            "HTTPProxy": host,
            "HTTPPort": port,
            "HTTPSEnable": 1,
            "HTTPSProxy": host,
            "HTTPSPort": port,
        ]
        if !username.isEmpty {
            dict["kCFProxyUsernameKey"] = username
            dict["kCFProxyPasswordKey"] = password
        }
        return dict
    }

    /// The Network.framework proxy configuration for one endpoint: a SOCKSv5
    /// configuration for a SOCKS5 route, an HTTP CONNECT configuration
    /// otherwise. HTTP and HTTPS alike stay cleartext to the proxy — no
    /// transport in this app opens TLS to the proxy itself, the same
    /// treatment the `connectionProxyDictionary` path gives the HTTPS choice.
    ///
    /// Credentials are applied to the configuration itself, so they never
    /// appear in a URL or a log. `allowFailover` is false — the default, set
    /// explicitly — so a proxy that fails fails the connection rather than
    /// falling back to a direct one. Returns nil when the endpoint cannot be
    /// expressed as a configuration; the caller must fail closed then.
    static func proxyConfiguration(
        protocol proto: String, host: String, port: Int,
        username: String, password: String
    ) -> ProxyConfiguration? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(exactly: port) ?? 0), nwPort.rawValue > 0 else { return nil }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        var configuration: ProxyConfiguration
        if proto == "SOCKS5" {
            configuration = ProxyConfiguration(socksv5Proxy: endpoint)
        } else {
            configuration = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        }
        if !username.isEmpty {
            configuration.applyCredential(username: username, password: password)
        }
        configuration.allowFailover = false
        return configuration
    }
}

/// Answers proxy authentication challenges and refuses every redirect.
///
/// Redirects are refused rather than followed so the caller can walk them
/// manually — each hop names a new host, and each host has to pass the same
/// sandbox and proxy-route gates the original URL did. A redirect followed
/// silently inside URLSession would skip both.
private final class ProxySessionDelegate: NSObject, URLSessionTaskDelegate {
    private let username: String
    private let password: String

    init(username: String, password: String) {
        self.username = username
        self.password = password
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.isProxy(),
              !username.isEmpty,
              challenge.previousFailureCount == 0
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let credential = URLCredential(
            user: username, password: password, persistence: .forSession
        )
        completionHandler(.useCredential, credential)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Refuse: the caller reads the 3xx and the Location header and
        // decides whether to follow, under the same policy gates as the
        // original request.
        completionHandler(nil)
    }
}
