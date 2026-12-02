import AppKit
import WebKit

/// Cookies for the websites an extension works with, as Chrome gives them.
///
/// Chrome sends a site's cookies with the requests and frames of an extension page to a site the
/// extension has host access to, whatever their SameSite setting and even if third-party cookies are
/// blocked. WebKit has no such exemption: an extension page is a third party to every website, so
/// its `fetch(…, { credentials: 'include' })` and the frames it embeds get no `SameSite=Lax`
/// cookies, and none at all when cross-site tracking prevention is on. Claude's side panel asks
/// claude.ai who is signed in and embeds claude.ai, so it showed "Sign in to Claude" to someone
/// who was signed in.
///
/// Two parts, neither specific to an extension:
/// - Pages of an extension are exempt from third-party cookie blocking (WebKit's own per-page switch
///   for this), and their embedded sites aren't bound by the extension's CSP baseline.
/// - Sites an extension names in `externally_connectable` (the sites that are paired with it, and
///   may message it) have their `SameSite=Lax`/`Strict` cookies kept as `SameSite=None`, which is
///   what lets WebKit send them from an extension page. That loosens CSRF protection for those
///   cookies in every tab, which is why it is limited to sites an extension has declared.
final class ExtensionCookieAccess: NSObject, WKHTTPCookieStoreObserver {
    static let shared = ExtensionCookieAccess()

    /// extension id -> domains (`claude.ai`, `*.claude.ai`) from its `externally_connectable.matches`.
    private var domains: [String: [String]] = [:]
    private var observed: [ObjectIdentifier] = []
    private let debouncer = Debouncer(delay: 0.5)

    // MARK: Extension pages

    /// Sets up a web view configuration for an extension's own pages so the websites they embed work
    /// as they do in Chrome:
    /// - Exempt from third-party cookie blocking (WebKit's per-page switch for it).
    /// - No extension CSP baseline for embedded documents. WebKit's MV3 mode enforces `script-src 'self'`
    ///   on every document in the web view, claude.ai's frame in Claude's side panel included, so none of
    ///   its scripts ran ("Refused to load … because it does not appear in the script-src directive").
    ///   The extension's own pages keep their CSP (the manifest's, or MV3's default): both are still
    ///   enforced with this mode, as the tests in `ExtensionCookieAccessTests` and by hand showed.
    static func prepareExtensionPages(_ configuration: WKWebViewConfiguration) {
        // Only for the configuration of an extension's pages (WebKit objects to it on any other).
        guard configuration.webExtensionController != nil else { return }
        typealias SetBool = @convention(c) (AnyObject, Selector, Bool) -> Void
        typealias SetMode = @convention(c) (AnyObject, Selector, UInt) -> Void
        let relax = NSSelectorFromString("_setShouldRelaxThirdPartyCookieBlocking:")
        if let method = class_getInstanceMethod(WKWebViewConfiguration.self, relax) {
            unsafeBitCast(method_getImplementation(method), to: SetBool.self)(configuration, relax, true)
        }
        // Sites framed in an extension page (Claude's side panel is claude.ai in an iframe) can message
        // the extension they are paired with.
        ExtensionExternalMessaging.shared.attach(configuration.userContentController)
        let mode = NSSelectorFromString("_setContentSecurityPolicyModeForExtension:")
        if let method = class_getInstanceMethod(WKWebViewConfiguration.self, mode) {
            unsafeBitCast(method_getImplementation(method), to: SetMode.self)(configuration, mode, 0)
        }
    }

    // MARK: Sites an extension is paired with

    func extensionLoaded(_ id: String, manifest: [String: Any]) {
        let patterns = (manifest["externally_connectable"] as? [String: Any])?["matches"] as? [String] ?? []
        let hosts = patterns.compactMap(Self.domain(ofPattern:))
        guard !hosts.isEmpty || domains[id] != nil else { return }
        domains[id] = hosts.isEmpty ? nil : hosts
        guard !hosts.isEmpty else { return }
        for store in DataStores.all { watch(store) }
        scheduleRelax()
    }

    func extensionUnloaded(_ id: String) {
        domains[id] = nil
    }

    /// `https://claude.ai/*` and `https://*.claude.ai/*` both give `claude.ai` (a cookie for the site
    /// or any subdomain). Patterns that name no site (`*`, `https://*.com/*`) give nothing.
    static func domain(ofPattern pattern: String) -> String? {
        guard let range = pattern.range(of: "://") else { return nil }
        var host = pattern[range.upperBound...].prefix { $0 != "/" && $0 != ":" }
        if host.hasPrefix("*.") { host = host.dropFirst(2) }
        let labels = host.split(separator: ".")
        guard labels.count >= 2, !host.contains("*") else { return nil }
        return host.lowercased()
    }

    /// Whether a cookie belongs to one of those sites.
    private func isPaired(_ cookie: HTTPCookie) -> Bool {
        let host = cookie.domain.drop { $0 == "." }.lowercased()
        return domains.values.contains { $0.contains { host == $0 || host.hasSuffix("." + $0) } }
    }

    /// A store's changes are watched from here on: a site sets its cookie again (and as `Lax` again)
    /// whenever it renews its session.
    func watch(_ store: WKWebsiteDataStore) {
        guard store.isPersistent, !observed.contains(ObjectIdentifier(store)) else { return }
        observed.append(ObjectIdentifier(store))
        store.httpCookieStore.add(self)
        scheduleRelax()
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        scheduleRelax()
    }

    private func scheduleRelax() {
        guard !domains.isEmpty else { return }
        debouncer.schedule { [weak self] in self?.relaxCookies() }
    }

    private func relaxCookies() {
        for store in DataStores.all where store.isPersistent {
            let cookieStore = store.httpCookieStore
            cookieStore.getAllCookies { [weak self] cookies in
                guard let self else { return }
                for cookie in cookies where cookie.sameSitePolicy != nil && cookie.isSecure && self.isPaired(cookie) {
                    var properties = cookie.properties ?? [:]
                    properties.removeValue(forKey: .sameSitePolicy)
                    if let relaxed = HTTPCookie(properties: properties) { cookieStore.setCookie(relaxed) }
                }
            }
        }
    }
}
