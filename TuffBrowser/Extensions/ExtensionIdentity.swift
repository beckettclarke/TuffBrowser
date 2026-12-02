import AppKit
import WebKit

/// Native `chrome.identity` for extensions:
/// - `launchWebAuthFlow`: presented web view watching for `https://<id>.chromiumapp.org/` redirect
/// - `getAuthToken` / `removeCachedAuthToken` / `clearAllCachedAuthTokens`: Google OAuth2 token
///   acquisition via `manifest.oauth2` (`client_id` + `scopes`) with in-memory expiry-aware caching
/// - `getProfileUserInfo` / `getAccounts` / `onSignInChanged`: reports accounts signed in through
///   `getAuthToken` (populated from Google's `userinfo` endpoint). Each extension sees only the
///   accounts it signed in itself, and `getProfileUserInfo` gives the email only with the
///   `identity.email` permission, as in Chrome.
final class ExtensionIdentity {
    static let shared = ExtensionIdentity()

    struct CachedToken: Equatable {
        let token: String
        let scopes: Set<String>
        let expiresAt: Date
        let accountID: String
        let email: String
    }

    struct AccountInfo: Equatable {
        let id: String
        let email: String
    }

    /// Flows in progress. Chrome lets an extension run several at once (a silent re-auth and a sign-in).
    private var flows: [ObjectIdentifier: AuthFlow] = [:]
    /// extensionID -> cached non-expired OAuth access tokens.
    private var tokens: [String: [CachedToken]] = [:]
    /// extensionID -> signed-in accounts keyed by account ID. Never shared between extensions.
    private var accounts: [String: [String: AccountInfo]] = [:]

    private func error(_ message: String) -> Error {
        NSError(domain: "Tuff.Identity", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: launchWebAuthFlow

    /// Chrome's `launchWebAuthFlow`. Non-interactive flows load in a hidden web view and succeed only if the
    /// page redirects to the extension's `chromiumapp.org` address on its own (a silent re-auth with
    /// `prompt=none`); interactive ones show a window once the page turns out to need the user.
    func launchWebAuthFlow(
        details: [String: Any], extensionID: String,
        finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void
    ) {
        guard let urlString = details["url"] as? String, let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http" else {
            return fail(error("Authorization page could not be loaded."))
        }
        let interactive = details["interactive"] as? Bool ?? false
        let mode: AuthFlow.Mode = interactive ? .interactive : .silent(
            abortOnLoad: details["abortOnLoadForNonInteractive"] as? Bool ?? true,
            timeout: (details["timeoutMsForNonInteractive"] as? Double).map { max(0, $0) / 1000 } ?? 60)
        var key: ObjectIdentifier?
        let flow = AuthFlow(
            url: url, redirectHost: "\(extensionID).chromiumapp.org", redirectPath: nil, mode: mode,
            dataStore: BrowserState.shared.currentProfile.dataStore
        ) { [weak self] responseURL, message in
            if let key { self?.flows[key] = nil }
            if let responseURL {
                finish(responseURL.absoluteString)
            } else {
                fail(NSError(domain: "Tuff.Identity", code: 2, userInfo: [NSLocalizedDescriptionKey: message ?? "The user did not approve access."]))
            }
        }
        key = ObjectIdentifier(flow)
        flows[ObjectIdentifier(flow)] = flow
        flow.start()
    }

    // MARK: getAuthToken / token cache / accounts

    func getAuthToken(
        details: [String: Any],
        manifest: [String: Any],
        extensionID: String,
        finish: @escaping (Any?) -> Void,
        fail: @escaping (Error) -> Void
    ) {
        let oauth2 = manifest["oauth2"] as? [String: Any]
        guard let clientID = oauth2?["client_id"] as? String, !clientID.isEmpty else {
            return fail(error("OAuth2 client_id is not declared in manifest.json."))
        }
        let requestedScopes = (details["scopes"] as? [String])
            ?? (oauth2?["scopes"] as? [String])
            ?? []
        let scopeSet = Set(requestedScopes)
        let interactive = details["interactive"] as? Bool ?? false
        let accountFilter = (details["account"] as? [String: Any])?["id"] as? String

        pruneExpiredTokens()
        if let hit = cachedToken(for: extensionID, scopes: scopeSet, accountID: accountFilter) {
            return finish([
                "token": hit.token,
                "grantedScopes": Array(hit.scopes).sorted(),
            ])
        }

        guard interactive else {
            return fail(error("OAuth2 not granted or revoked."))
        }
        // Binds the response to this request: a redirect carrying any other state is refused.
        let state = Self.randomState()
        guard let authURL = Self.googleOAuthURL(clientID: clientID, extensionID: extensionID, scopes: requestedScopes, state: state) else {
            return fail(error("Could not build OAuth2 authorization URL."))
        }

        var key: ObjectIdentifier?
        let flow = AuthFlow(
            url: authURL,
            redirectHost: "\(extensionID).chromiumapp.org", redirectPath: "/", mode: .interactive,
            dataStore: BrowserState.shared.currentProfile.dataStore
        ) { [weak self] responseURL, message in
            guard let self else { return }
            if let key { self.flows[key] = nil }
            guard let responseURL else {
                return fail(self.error(message ?? "The user did not approve access."))
            }
            guard let parsed = Self.parseOAuthFragment(url: responseURL) else {
                return fail(self.error("OAuth2 response did not include an access token."))
            }
            guard parsed.state == state else {
                return fail(self.error("OAuth2 response did not match the request."))
            }
            let granted = parsed.scopes.isEmpty ? scopeSet : parsed.scopes
            let expiresAt = Date().addingTimeInterval(TimeInterval(max(60, parsed.expiresIn)))
            Task {
                let info = await Self.fetchGoogleUserInfo(token: parsed.token)
                await MainActor.run {
                    self.storeToken(
                        CachedToken(
                            token: parsed.token,
                            scopes: granted,
                            expiresAt: expiresAt,
                            accountID: info.id,
                            email: info.email
                        ),
                        extensionID: extensionID
                    )
                    finish([
                        "token": parsed.token,
                        "grantedScopes": Array(granted).sorted(),
                    ])
                }
            }
        }
        key = ObjectIdentifier(flow)
        flows[ObjectIdentifier(flow)] = flow
        flow.start()
    }

    func removeCachedAuthToken(token: String, extensionID: String) {
        guard !token.isEmpty else { return }
        tokens[extensionID]?.removeAll { $0.token == token }
        if tokens[extensionID]?.isEmpty == true { tokens.removeValue(forKey: extensionID) }
        reconcileSignedOutAccounts(extensionID: extensionID)
    }

    func clearAllCachedAuthTokens(extensionID: String) {
        tokens.removeValue(forKey: extensionID)
        reconcileSignedOutAccounts(extensionID: extensionID)
    }

    /// The extension's own signed-in account. Without `identity.email` both fields are empty,
    /// as Chrome reports them.
    func getProfileUserInfo(extensionID: String, canSeeEmail: Bool, accountStatus: String? = nil) -> [String: Any] {
        pruneExpiredTokens()
        guard canSeeEmail,
              let first = (accounts[extensionID] ?? [:]).values.sorted(by: { $0.id < $1.id }).first else {
            return ["email": "", "id": ""]
        }
        return ["email": first.email, "id": first.id]
    }

    func getAccounts(extensionID: String) -> [[String: Any]] {
        pruneExpiredTokens()
        return (accounts[extensionID] ?? [:]).values.sorted(by: { $0.id < $1.id }).map { ["id": $0.id] }
    }

    func extensionUnloaded(_ extensionID: String) {
        tokens.removeValue(forKey: extensionID)
        accounts.removeValue(forKey: extensionID)  // unloading isn't signing out, so no event
    }

    // MARK: Token storage & helpers

    func storeToken(_ entry: CachedToken, extensionID: String) {
        var list = tokens[extensionID] ?? []
        list.removeAll { $0.token == entry.token }
        list.append(entry)
        tokens[extensionID] = list

        if !entry.accountID.isEmpty {
            let isNew = accounts[extensionID]?[entry.accountID] == nil
            accounts[extensionID, default: [:]][entry.accountID] = AccountInfo(id: entry.accountID, email: entry.email)
            if isNew {
                ExtensionEventPush.shared.emit("identity.onSignInChanged", args: [["id": entry.accountID], true], to: extensionID)
            }
        }
    }

    private func cachedToken(for extensionID: String, scopes: Set<String>, accountID: String?) -> CachedToken? {
        let now = Date()
        return (tokens[extensionID] ?? []).first { entry in
            guard entry.expiresAt > now else { return false }
            if let accountID, !accountID.isEmpty, entry.accountID != accountID { return false }
            return scopes.isSubset(of: entry.scopes)
        }
    }

    private func pruneExpiredTokens() {
        let now = Date()
        for (extID, list) in tokens where list.contains(where: { $0.expiresAt <= now }) {
            let remaining = list.filter { $0.expiresAt > now }
            if remaining.isEmpty { tokens.removeValue(forKey: extID) } else { tokens[extID] = remaining }
            reconcileSignedOutAccounts(extensionID: extID)
        }
    }

    /// Signs the extension out of accounts it no longer holds a token for, telling only it.
    private func reconcileSignedOutAccounts(extensionID: String) {
        let active = Set((tokens[extensionID] ?? []).map(\.accountID))
        for id in (accounts[extensionID] ?? [:]).keys where !active.contains(id) {
            accounts[extensionID]?.removeValue(forKey: id)
            ExtensionEventPush.shared.emit("identity.onSignInChanged", args: [["id": id], false], to: extensionID)
        }
        if accounts[extensionID]?.isEmpty == true { accounts.removeValue(forKey: extensionID) }
    }

    /// 32 random bytes, base64url: the OAuth `state` that ties a response to its request.
    static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max) }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func googleOAuthURL(clientID: String, extensionID: String, scopes: [String], state: String) -> URL? {
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")
        components?.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "token"),
            URLQueryItem(name: "redirect_uri", value: "https://\(extensionID).chromiumapp.org/"),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
        ]
        return components?.url
    }

    /// Whether `url` is the extension's callback: exactly `https://<redirectHost>` on the default
    /// port, with no user info, and at `path` when one is given. A look-alike (http, another port,
    /// `evil.com/?x=<id>.chromiumapp.org`) never counts.
    static func isCallback(_ url: URL, host redirectHost: String, path: String?) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host(percentEncoded: false)?.lowercased() == redirectHost.lowercased(),
              url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else { return false }
        if let path { return (url.path.isEmpty ? "/" : url.path) == path }
        return true
    }

    static func parseOAuthFragment(url: URL) -> (token: String, expiresIn: Int, scopes: Set<String>, state: String?)? {
        let raw = url.fragment ?? url.query ?? ""
        guard !raw.isEmpty else { return nil }
        var params: [String: String] = [:]
        for pair in raw.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let key = parts[0].removingPercentEncoding ?? parts[0]
            let value = parts[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? parts[1]
            params[key] = value
        }
        guard let token = params["access_token"], !token.isEmpty else { return nil }
        let expires = Int(params["expires_in"] ?? "") ?? 3600
        let scopes = Set((params["scope"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
        return (token, expires, scopes, params["state"])
    }

    private static func fetchGoogleUserInfo(token: String) async -> AccountInfo {
        guard let url = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo") else {
            return AccountInfo(id: "", email: "")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return AccountInfo(id: "", email: "")
        }
        let id = (json["id"] as? String) ?? (json["sub"] as? String) ?? ""
        let email = (json["email"] as? String) ?? ""
        return AccountInfo(id: id, email: email)
    }
}

/// A web view for one OAuth flow. Completes when the page heads for the extension's `chromiumapp.org`
/// address (the response URL). A silent flow never shows anything and fails like Chrome's: on load, or at
/// its timeout when told to wait for script redirects. An interactive one shows its window only if the page
/// is still there shortly after loading, and fails when the user closes it.
private final class AuthFlow: NSObject, WKNavigationDelegate, NSWindowDelegate {
    enum Mode {
        case interactive
        case silent(abortOnLoad: Bool, timeout: TimeInterval)
    }

    private let mode: Mode
    private let webView: WKWebView
    private var window: NSWindow?
    private let redirectHost: String
    private let redirectPath: String?
    private let url: URL
    private var onComplete: ((URL?, String?) -> Void)?

    static let interactionRequired = "User interaction required."
    static let loadFailed = "Authorization page could not be loaded."

    init(url: URL, redirectHost: String, redirectPath: String?, mode: Mode, dataStore: WKWebsiteDataStore, onComplete: @escaping (URL?, String?) -> Void) {
        self.url = url
        self.redirectHost = redirectHost
        self.redirectPath = redirectPath
        self.mode = mode
        self.onComplete = onComplete
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.applicationNameForUserAgent = WebEngine.userAgentApplicationName
        // A silent flow's page is never in a window: keep its timers and script redirects running.
        configuration.preferences.inactiveSchedulingPolicy = .none
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 720), configuration: configuration)
        webView.customUserAgent = AppSettings.shared.advanced.resolvedUserAgent
        super.init()
        webView.navigationDelegate = self
    }

    func start() {
        webView.load(URLRequest(url: url))
        let timeout: TimeInterval
        switch mode {
        case .interactive: return
        case .silent(_, let seconds): timeout = seconds
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.complete(nil, Self.interactionRequired)
        }
    }

    private func showWindow() {
        guard window == nil, onComplete != nil else { return }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 720),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.title = "Sign in"
        window.contentView = webView
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }

    private func complete(_ url: URL?, _ message: String?) {
        guard let callback = onComplete else { return }
        onComplete = nil
        ExtensionManager.shared.trace("identity flow \(url == nil ? "failed: \(message ?? "-")" : "redirected") at \(webView.url?.host ?? "-")\(webView.url?.path ?? "")")
        webView.stopLoading()
        webView.navigationDelegate = nil
        window?.delegate = nil   // so closing here doesn't re-enter via windowWillClose
        window?.close()
        callback(url, message)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url, url.host?.lowercased() == redirectHost.lowercased() {
            // Never load the callback host; only the real callback address completes the flow.
            decisionHandler(.cancel)
            if ExtensionIdentity.isCallback(url, host: redirectHost, path: redirectPath) {
                complete(url, nil)
            } else {
                complete(nil, "Authorization page redirected to an invalid callback address.")
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        switch mode {
        case .interactive:
            // A page that redirects by script right after loading never needs the window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showWindow() }
        case .silent(let abortOnLoad, _):
            if abortOnLoad { complete(nil, Self.interactionRequired) }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    private func loadFailed(_ error: Error) {
        // Cancelled loads are ours (the redirect) or a page replacing its own navigation.
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain", nsError.code == 102 { return } // frame load interrupted
        complete(nil, Self.loadFailed)
    }

    func windowWillClose(_ notification: Notification) {
        complete(nil, "The user did not approve access.")
    }
}
