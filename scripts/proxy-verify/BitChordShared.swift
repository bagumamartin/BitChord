import Foundation

/// The two shared-framework calls the Swift transports make, so the check can
/// set the route itself. Which route a host gets is covered by the Kotlin tests.
public final class SourceResolverBridge: @unchecked Sendable {
    public static let shared = SourceResolverBridge()
    public var route = #"{"mode":"direct"}"#
    public func proxyConfigFor(url: String) -> String { route }
}
public final class CredentialPolicy: @unchecked Sendable {
    public static let shared = CredentialPolicy()
    public func mayRedirect(from: String, to: String, carriesCredentials: Bool) -> Bool { !carriesCredentials }
}
