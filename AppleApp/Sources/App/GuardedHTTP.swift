import Foundation
import BitChordShared

/// Native artwork requests use the same credential boundary as the shared HTTP
/// seam. Account cookies never enter this session's cookie storage.
///
/// Every request is routed through `ProxyTransport`, which asks the shared
/// `ProxyRouter` where the URL goes and vends a session carrying the route's
/// proxy — so a configured proxy is honoured on the artwork path too, and a
/// broken route fails the call here rather than connecting direct.
final class GuardedHTTP: NSObject, @unchecked Sendable {
    static let shared = GuardedHTTP()

    func data(for request: URLRequest) async throws -> Data {
        let (data, http) = try await response(to: request)
        guard (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        return data
    }

    /// The first answer that isn't a redirect, whatever its status. Its `url` is
    /// where the redirects led.
    func response(to request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let endpoint = request.url, ["http", "https"].contains(endpoint.scheme ?? ""),
              endpoint.user == nil, endpoint.password == nil else { throw URLError(.unsupportedURL) }
        var current = request
        for hop in 0...5 {
            guard let from = current.url, let session = ProxyTransport.shared.session(for: from)
            else { throw URLError(.badServerResponse) }
            let (data, response) = try await session.data(for: current)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard [301, 302, 303, 307, 308].contains(http.statusCode) else { return (data, http) }
            guard ["GET", "HEAD"].contains(current.httpMethod ?? "GET"),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let to = URL(string: location, relativeTo: from)?.absoluteURL
            else { throw URLError(.badServerResponse) }
            guard hop < 5 else { throw URLError(.httpTooManyRedirects) }
            let sensitive = (current.allHTTPHeaderFields ?? [:]).keys.contains {
                ["authorization", "cookie", "proxy-authorization", "x-api-key"].contains($0.lowercased())
                    || $0.lowercased().hasPrefix("x-goog-")
            }
            guard CredentialPolicy.shared.mayRedirect(from: from.absoluteString, to: to.absoluteString,
                                                       carriesCredentials: sensitive)
            else { throw URLError(.redirectToNonExistentLocation) }
            if !Self.sameOrigin(from, to) {
                for key in ["Origin", "X-Origin", "Referer", "Host"] {
                    current.setValue(nil, forHTTPHeaderField: key)
                }
            }
            current.url = to
        }
        throw URLError(.httpTooManyRedirects)
    }

    static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        let port: (URL) -> Int? = { $0.port ?? ($0.scheme == "https" ? 443 : $0.scheme == "http" ? 80 : nil) }
        return first.scheme?.lowercased() == second.scheme?.lowercased() &&
            first.host?.lowercased() == second.host?.lowercased() && port(first) == port(second)
    }
}
