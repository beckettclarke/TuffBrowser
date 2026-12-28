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
///   for this), and their embedded sites aren't bound by the extension's CSP baseline. The switch does
///   nothing for a service worker, so its requests to paired sites are made by a hidden page
///   (`fetchInPage` in `ExtensionCompat`'s shim).
/// - Sites an extension names in `externally_connectable` (the sites that are paired with it, and
///   may message it) have their `SameSite=Lax`/`Strict` cookies kept as `SameSite=None`, which is
///   what lets WebKit send them from an extension page. That loosens CSRF protection for those
///   cookies in every tab, which is why it is limited to sites an extension has declared (never a
///   whole public suffix like `github.io`), and why each cookie's own SameSite is remembered
///   (`extension-cookie-samesite.json`) and put back once no extension pairs its site any more.
///   WebKit has no way to send a cookie only from extension pages.
final class ExtensionCookieAccess: NSObject, WKHTTPCookieStoreObserver {
    static let shared = ExtensionCookieAccess()

    /// extension id -> domains (`claude.ai`, `*.claude.ai`) from its `externally_connectable.matches`.
    private var domains: [String: [String]] = [:]
    private var observedStores: [ObjectIdentifier: WKWebsiteDataStore] = [:]
    private var pendingStores: [ObjectIdentifier: WKHTTPCookieStore] = [:]
    /// A page that keeps setting cookies must not put this off for good.
    private let debouncer = Debouncer(delay: 0.5, maximumWait: 2)
    private static let saveQueue = DispatchQueue(label: "tuff.extension-cookie-samesite", qos: .utility)

    /// A cookie this made `SameSite=None`, and what it was before.
    struct Relaxed: Codable, Hashable {
        var name: String
        var domain: String
        var path: String
        var policy: String
    }

    static let fileName = "extension-cookie-samesite.json"
    private let file = Paths.appSupport.appendingPathComponent(ExtensionCookieAccess.fileName)
    private lazy var relaxed: [Relaxed] = {
        let loaded = (try? Data(contentsOf: file))
            .flatMap { try? JSONDecoder().decode([Relaxed].self, from: $0) } ?? []
        let cleaned = loaded.filter { Self.isRestrictiveSameSite(HTTPCookieStringPolicy(rawValue: $0.policy)) }
        if cleaned.count != loaded.count {
            let file = self.file
            Self.saveQueue.async {
                if cleaned.isEmpty {
                    try? FileManager.default.removeItem(at: file)
                } else if let data = try? JSONEncoder().encode(cleaned) {
                    try? data.write(to: file, options: .atomic)
                }
            }
        }
        return cleaned
    }()

    /// Only `Lax` and `Strict` block extension pages from sending a site's cookies.
    /// Newer macOS/CFNetwork reports `SameSite=None` as a non-nil `"none"` policy rather than `nil`,
    /// so testing `!= nil` re-relaxed `None` cookies in an infinite `cookiesDidChange` loop.
    static func isRestrictiveSameSite(_ policy: HTTPCookieStringPolicy?) -> Bool {
        guard let raw = policy?.rawValue else { return false }
        return raw.caseInsensitiveCompare("lax") == .orderedSame
            || raw.caseInsensitiveCompare("strict") == .orderedSame
    }

    /// Whether a cookie currently has no SameSite restriction (`nil` or `"none"`).
    static func isUnrestrictedSameSite(_ policy: HTTPCookieStringPolicy?) -> Bool {
        guard let raw = policy?.rawValue else { return true }
        return raw.caseInsensitiveCompare("none") == .orderedSame
    }

    private func saveRelaxed() {
        let snapshot = relaxed
        let file = file
        Self.saveQueue.async {
            if snapshot.isEmpty {
                try? FileManager.default.removeItem(at: file)
            } else if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: file, options: .atomic)
            }
        }
    }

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
        guard domains.removeValue(forKey: id) != nil else { return }
        restoreUnpaired()
        guard domains.isEmpty else { return }
        debouncer.cancel()
        pendingStores.removeAll()
        for store in observedStores.values { store.httpCookieStore.remove(self) }
        observedStores.removeAll()
    }

    /// Puts back the SameSite of cookies whose site no loaded extension pairs any more. A cookie the
    /// site has set again since (with a SameSite of its own, or a new value) is left as it is.
    private func restoreUnpaired() {
        let orphans = relaxed.filter {
            !isPaired(domain: $0.domain) && Self.isRestrictiveSameSite(HTTPCookieStringPolicy(rawValue: $0.policy))
        }
        guard !orphans.isEmpty else {
            let before = relaxed.count
            relaxed.removeAll { !isPaired(domain: $0.domain) }
            if relaxed.count != before { saveRelaxed() }
            return
        }
        relaxed.removeAll { !isPaired(domain: $0.domain) }
        saveRelaxed()
        for store in DataStores.all where store.isPersistent {
            let cookieStore = store.httpCookieStore
            cookieStore.getAllCookies { cookies in
                for cookie in cookies where Self.isUnrestrictedSameSite(cookie.sameSitePolicy) {
                    guard let original = orphans.first(where: {
                        $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path
                    }) else { continue }
                    var properties = cookie.properties ?? [:]
                    properties[.sameSitePolicy] = HTTPCookieStringPolicy(rawValue: original.policy)
                    if let restored = HTTPCookie(properties: properties) { cookieStore.setCookie(restored) }
                }
            }
        }
    }

    /// `https://claude.ai/*` and `https://*.claude.ai/*` both give `claude.ai` (a cookie for the site
    /// or any subdomain). Patterns that name no site (`*`, `https://*.com/*`) give nothing, and nor
    /// do ones for a public suffix (`https://*.github.io/*`, `https://*.co.uk/*`), which would
    /// cover every site under it.
    static func domain(ofPattern pattern: String) -> String? {
        guard let range = pattern.range(of: "://") else { return nil }
        var host = pattern[range.upperBound...].prefix { $0 != "/" && $0 != ":" }
        if host.hasPrefix("*.") { host = host.dropFirst(2) }
        let labels = host.split(separator: ".")
        guard labels.count >= 2, !host.contains("*") else { return nil }
        let domain = host.lowercased()
        guard PublicSuffix.registrableDomain(of: domain) != nil else { return nil }
        return domain
    }

    /// Whether a cookie for `domain` belongs to one of those sites.
    private func isPaired(domain: String) -> Bool {
        let host = domain.drop { $0 == "." }.lowercased()
        return domains.values.contains { $0.contains { host == $0 || host.hasSuffix("." + $0) } }
    }

    /// A store's changes are watched from here on: a site sets its cookie again (and as `Lax` again)
    /// whenever it renews its session.
    func watch(_ store: WKWebsiteDataStore) {
        guard !domains.isEmpty, store.isPersistent else { return }
        let id = ObjectIdentifier(store)
        guard observedStores[id] == nil else { return }
        observedStores[id] = store
        store.httpCookieStore.add(self)
        scheduleRelax(for: store.httpCookieStore)
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        scheduleRelax(for: cookieStore)
    }

    private func scheduleRelax(for cookieStore: WKHTTPCookieStore? = nil) {
        guard !domains.isEmpty else { return }
        if let cookieStore {
            pendingStores[ObjectIdentifier(cookieStore)] = cookieStore
        } else {
            for store in observedStores.values { pendingStores[ObjectIdentifier(store.httpCookieStore)] = store.httpCookieStore }
        }
        debouncer.schedule { [weak self] in self?.relaxCookies() }
    }

    private func relaxCookies() {
        let stores = pendingStores
        pendingStores.removeAll()
        for cookieStore in stores.values {
            cookieStore.getAllCookies { [weak self] cookies in
                guard let self else { return }
                var recorded = false
                for cookie in cookies where Self.isRestrictiveSameSite(cookie.sameSitePolicy) && cookie.isSecure && self.isPaired(domain: cookie.domain) {
                    var properties = cookie.properties ?? [:]
                    properties.removeValue(forKey: .sameSitePolicy)
                    guard let loosened = HTTPCookie(properties: properties),
                          let originalPolicy = cookie.sameSitePolicy?.rawValue else { continue }
                    let record = Relaxed(name: cookie.name, domain: cookie.domain, path: cookie.path, policy: originalPolicy)
                    self.relaxed.removeAll { $0.name == record.name && $0.domain == record.domain && $0.path == record.path }
                    self.relaxed.append(record)
                    recorded = true
                    cookieStore.setCookie(loosened)
                }
                if recorded { self.saveRelaxed() }
            }
        }
    }
}
