import SwiftUI
import WebKit
import BitChordShared

/// Captures a Discord user token the same unofficial way upstream's Kizzy login does.
struct DiscordLoginView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var status = String(localized: "Sign in to Discord. BitChord reads the token Discord stores locally — never your password.")
    @State private var username: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                DiscordWebView { token in
                    DiscordBridge.shared.validateToken(token: token, callback: TokenAdapter { ok, name in
                        Task { @MainActor in
                            if ok {
                                username = name
                                status = String(localized: "Signed in as \(name ?? String("Discord"))")
                                DiscordGateway.shared.connect(token: token)
                            } else {
                                status = String(localized: "Token rejected.")
                            }
                        }
                    })
                }
            }
            .navigationTitle("Discord")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if username != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
        }
        .task {
            // A Discord session persisted in the process-wide store by an
            // older build must not wave this sign-in through as the account
            // it belongs to: presenting the login means the listener wants to
            // sign in, possibly as someone else. The web view below uses its
            // own non-persistent store, so this only ever cleans up leftovers.
            DiscordWebSession.clear()
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 640)
        #endif
    }
}

/// The navigation and capture rules for the Discord login.
///
/// Its own type, and free of WebKit, for the same reason `SignInNavigation`
/// is: a rule buried inside a navigation delegate is invisible until somebody
/// tries to sign in, and by then it looks like a broken account rather than a
/// broken rule. See `scripts/check-discord-login.sh`, which compiles this
/// file's real source and asks the rules directly.
enum DiscordLoginRules {

    /// Discord login may only navigate on Discord's own hosts. Port of
    /// upstream `isAllowedDiscordWebUrl`, with the scheme check added: a
    /// main-frame URL that is not a web page (a `discord://` app link, say)
    /// would hand the sign-in to another app, which is the failure this rule
    /// exists to prevent.
    ///
    /// Read on a dot-delimited suffix, so `canary.discord.com` matches and
    /// `discord.com.evil.test` does not — the dot is the entire difference
    /// between those two, and a `contains` check would accept the second.
    static func isAllowedWebURL(_ url: URL?) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), !host.isEmpty
        else { return false }
        return host == "discord.com" || host.hasSuffix(".discord.com")
            || host == "discordapp.com" || host.hasSuffix(".discordapp.com")
    }

    /// Discord user tokens are three dot-separated segments. This is a shape
    /// check, not authentication: it keeps arbitrary page text out of the
    /// credential store. Port of upstream `isDiscordTokenShape`.
    static func isTokenShape(_ token: String) -> Bool {
        token.count >= 50
            && token.allSatisfy { !$0.isWhitespace }
            && token.reduce(0) { $0 + ($1 == "." ? 1 : 0) } == 2
    }
}

/// Forgets the Discord login held by the process-wide web data store. Port of
/// upstream `clearDiscordWebSession`.
///
/// Discord keeps cookies and web storage separately from the app's Keychain
/// token; disconnecting the account must clear both without touching Google's
/// or any other provider's session in the same process-wide jar — which is why
/// the removal is scoped to Discord's own origins rather than a blanket
/// `removeAllData`. The login view itself uses a non-persistent store, so this
/// is for leftovers older builds wrote into the default store, and for the
/// disconnect path in settings to call alongside removing the Keychain token.
enum DiscordWebSession {
    private static let discordHosts = ["discord.com", "discordapp.com"]

    static func clear() {
        let store = WKWebsiteDataStore.default()
        let types: Set<String> = [
            WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage,
        ]
        store.fetchDataRecords(ofTypes: types) { records in
            let discord = records.filter { record in
                let host = record.displayName.lowercased()
                return discordHosts.contains { host == $0 || host.hasSuffix("." + $0) }
            }
            guard !discord.isEmpty else { return }
            store.removeData(ofTypes: types, for: discord) {}
        }
    }
}

#if os(macOS)
private struct DiscordWebView: NSViewRepresentable {
    var onToken: (String) -> Void
    func makeNSView(context: Context) -> WKWebView {
        context.coordinator.attach(Self.makeWebView())
    }
    func updateNSView(_ view: WKWebView, context: Context) {}
    func makeCoordinator() -> DiscordTokenHarvester { DiscordTokenHarvester(onToken: onToken) }
}
#else
private struct DiscordWebView: UIViewRepresentable {
    var onToken: (String) -> Void
    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.attach(Self.makeWebView())
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
    func makeCoordinator() -> DiscordTokenHarvester { DiscordTokenHarvester(onToken: onToken) }
}
#endif

private extension DiscordWebView {
    /// The login session belongs to this view alone. A non-persistent store
    /// keeps Discord's cookies and `localStorage` out of the process-wide jar,
    /// where a later sign-in — Google's or Discord's — could read them. The
    /// Google sign-in view makes the same choice for the same reason.
    static func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return WKWebView(frame: .zero, configuration: configuration)
    }
}

/// Lifts the session token out of discord.com once the page has signed in —
/// upstream's `DiscordLoginScreen`, on WebKit.
///
/// Two things kept the old version on the login page forever. Discord routes from
/// the login form to the app with `pushState`, so no navigation finishes after
/// sign-in and a `didFinish` hook only ever ran on the form itself. And once the
/// client boots it takes `localStorage` away from the top-level window, so reading
/// it there finds nothing even at the right moment. Watching `url` catches the
/// `pushState`, and a fresh same-origin iframe still has an untouched handle on
/// the store where the token sits.
private final class DiscordTokenHarvester: NSObject, WKNavigationDelegate {
    /// Returns the token, or `''` while the client is still booting so the caller
    /// retries rather than waiting on a snippet that threw.
    private static let tokenSnippet = """
        (function () {
          try {
            var frame = document.createElement('iframe');
            document.body.appendChild(frame);
            var token = frame.contentWindow.localStorage.token;
            document.body.removeChild(frame);
            return token ? JSON.parse(token) : '';
          } catch (e) {
            return '';
          }
        })()
        """
    /// The token lands a moment after the client starts for `/app`, so the first
    /// read is usually empty. Twelve tries half a second apart covers a slow boot.
    private static let maxAttempts = 12

    private let onToken: (String) -> Void
    private weak var webView: WKWebView?
    private var urlObservation: NSKeyValueObservation?
    private var retry: Timer?
    private var attempts = 0
    private var captured = false

    init(onToken: @escaping (String) -> Void) { self.onToken = onToken }

    deinit {
        retry?.invalidate()
        urlObservation?.invalidate()
    }

    func attach(_ view: WKWebView) -> WKWebView {
        webView = view
        view.navigationDelegate = self
        urlObservation = view.observe(\.url, options: [.new]) { [weak self] view, _ in
            let url = view.url
            DispatchQueue.main.async { self?.pageMoved(to: url) }
        }
        view.load(URLRequest(url: URL(string: "https://discord.com/login")!))
        return view
    }

    /// Main-frame navigations may stay on Discord's own hosts and nowhere else.
    ///
    /// Subframes are not gated: a captcha or an embed is not a navigation of the
    /// login, and blocking one would break the page. Upstream's
    /// `shouldOverrideUrlLoading` fires for main-frame loads only, too. An
    /// off-origin main-frame navigation is cancelled rather than opened
    /// elsewhere — handing the URL to the system would finish the sign-in in
    /// another app's cookie jar, which is the failure this rule exists to
    /// prevent.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard navigationAction.targetFrame?.isMainFrame == true else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(DiscordLoginRules.isAllowedWebURL(navigationAction.request.url) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageMoved(to: webView.url)
    }

    /// Past the sign-in flow, wherever it landed: `/app` or `/channels/@me`
    /// depending on how the session was established. Only a Discord origin can
    /// be past the sign-in flow at all.
    private static func isSignedIn(_ url: URL?) -> Bool {
        guard let url, DiscordLoginRules.isAllowedWebURL(url) else { return false }
        return !url.path.hasPrefix("/login") && !url.path.hasPrefix("/register")
    }

    private func pageMoved(to url: URL?) {
        guard !captured, Self.isSignedIn(url) else { return }
        // A fresh run of attempts per arrival: a 2FA step can bounce through more
        // than one signed-in-looking address before the store is written.
        attempts = 0
        harvest()
    }

    private func harvest() {
        retry?.invalidate()
        retry = nil
        guard !captured, attempts < Self.maxAttempts, let webView else { return }
        attempts += 1
        webView.evaluateJavaScript(Self.tokenSnippet) { [weak self] result, _ in
            guard let self, !self.captured, let webView = self.webView else { return }
            // Only a Discord page may hand over a token, and only a
            // token-shaped payload may be captured: any page can produce text,
            // and the credential store is not a place for it.
            guard DiscordLoginRules.isAllowedWebURL(webView.url) else { return }
            if let token = result as? String, DiscordLoginRules.isTokenShape(token) {
                self.captured = true
                // Discord's own page would go on using the same sign-in.
                webView.evaluateJavaScript("navigator.userAgent") { [weak self] agent, _ in
                    webView.stopLoading()
                    webView.loadHTMLString("", baseURL: nil)
                    if let agent = agent as? String { DiscordBridge.shared.rememberUserAgent(value: agent) }
                    self?.onToken(token)
                }
            } else {
                self.retry = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                    self?.harvest()
                }
            }
        }
    }
}

private final class TokenAdapter: DiscordBridgeTokenCallback {
    let handler: (Bool, String?) -> Void
    init(_ handler: @escaping (Bool, String?) -> Void) { self.handler = handler }
    func onResult(ok: Bool, username: String?) { handler(ok, username) }
}
