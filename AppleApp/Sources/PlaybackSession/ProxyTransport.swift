import Foundation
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
/// **HTTP/HTTPS proxies** are enforced via `connectionProxyDictionary`, with
/// credentials answered through the session delegate on a 407 challenge.
///
/// **SOCKS5** is not supported by URLSession on Apple platforms. A SOCKS5
/// route fails closed with a clear error rather than silently connecting
/// direct — the user configured a proxy and asked not to be routed around it.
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
        /// Route through the named HTTP proxy endpoint.
        case proxy(protocol: String, host: String, port: Int, username: String, password: String)
        /// The route names a protocol URLSession cannot speak (SOCKS5).
        case unsupported(String)
        /// The route is enabled but its endpoint is missing or invalid.
        case failClosed(String)
    }

    private let lock = NSLock()
    private var sessions: [String: URLSession] = [:]
    // Delegates are retained alongside their sessions; URLSession holds its
    // delegate weakly.
    private var delegates: [String: ProxySessionDelegate] = [:]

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
            if proto == "SOCKS5" {
                return .unsupported(
                    String(localized: "SOCKS5 proxies are not supported on Apple platforms; the request was not sent")
                )
            }
            guard !host.isEmpty, port > 0, port <= 65535 else {
                return .failClosed(String(localized: "Proxy endpoint is incomplete"))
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
    /// fails closed or names an unsupported protocol. The caller must not
    /// fall back to a direct session when this returns nil — that is the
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
        lock.unlock()
        for session in old.values {
            session.invalidateAndCancel()
        }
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
    ) -> URLSession {
        // The cache key includes the username but not the password: two
        // sources may share an endpoint with different logins, and a password
        // rotation is picked up when the source list republishes and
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
        config.connectionProxyDictionary = dict

        let delegate = ProxySessionDelegate(username: username, password: password)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        sessions[key] = session
        delegates[key] = delegate
        return session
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
