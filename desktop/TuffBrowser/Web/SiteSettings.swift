import AppKit
import Observation
import SwiftUI
import WebKit

struct ContentSettingPattern {
    let scheme: String
    let host: String
    let port: String?

    var key: String { "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "") }
    var isGlobal: Bool { scheme == "*" && host == "*" && (port == nil || port == "*") }
    var specificity: Int {
        (host == "*" ? 0 : host.hasPrefix("*.") ? 100 + host.count : 1000 + host.count)
            + (scheme == "*" ? 0 : 100) + (port == nil || port == "*" ? 0 : 10)
    }

    private static let parser = try! NSRegularExpression(pattern: #"^(\*|https?)://(\*|(?:\*\.)?[^/:*]+)(?::([0-9]+|\*))?(?:/.*)?$"#)
    private final class Cached {
        let value: ContentSettingPattern
        init(_ value: ContentSettingPattern) { self.value = value }
    }
    private static let cache: NSCache<NSString, Cached> = {
        let cache = NSCache<NSString, Cached>()
        cache.countLimit = 512
        return cache
    }()

    init?(pattern: String) {
        if let cached = Self.cache.object(forKey: pattern as NSString) {
            self = cached.value
            return
        }
        let regex = Self.parser
        guard let match = regex.firstMatch(in: pattern, range: NSRange(pattern.startIndex..., in: pattern)),
              let schemeRange = Range(match.range(at: 1), in: pattern),
              let hostRange = Range(match.range(at: 2), in: pattern) else { return nil }
        scheme = String(pattern[schemeRange]).lowercased()
        host = String(pattern[hostRange]).lowercased()
        port = Range(match.range(at: 3), in: pattern).map { String(pattern[$0]) }
        Self.cache.setObject(Cached(self), forKey: pattern as NSString)
    }

    func matches(_ url: URL?) -> Bool {
        guard let url, let pageScheme = url.scheme?.lowercased(), ["http", "https"].contains(pageScheme),
              let pageHost = url.host(percentEncoded: false)?.lowercased() else { return false }
        if scheme != "*" && scheme != pageScheme { return false }
        let hostMatches: Bool
        if host == "*" {
            hostMatches = true
        } else if host.hasPrefix("*.") {
            let bare = String(host.dropFirst(2))
            hostMatches = pageHost == bare || pageHost.hasSuffix("." + bare)
        } else {
            hostMatches = pageHost == host
        }
        guard hostMatches else { return false }
        guard let port, port != "*" else { return true }
        let defaultPort = pageScheme == "https" ? 443 : 80
        return Int(port) == (url.port ?? defaultPort)
    }

    func matches(origin: String) -> Bool { matches(URL(string: origin)) }
}

/// Per-site choices that override Settings → Privacy for one site: JavaScript, pop-ups and
/// autoplay, plus the cross-site cookie access sites ask for with the Storage Access API.
///
/// Sites are keyed by host without "www.". Choices made in an Incognito window stay in memory
/// and are dropped when the last Incognito window closes; Incognito reads the saved ones too.
@Observable
final class SiteSettings {
    struct Entry: Codable, Equatable {
        /// nil: as Settings says.
        var javaScript: Bool?
        var popups: Bool?
        var autoplay: AutoplayPolicy?
        var sound: Bool?
        var images: Bool?
        /// `"allow"`, `"block"`, or `"session_only"`.
        var cookies: String?
        /// `"allow"`, `"block"`, or `"ask"`.
        var automaticDownloads: String?
        /// `"allow"`, `"block"`, or `"ask"`.
        var clipboard: String?
        /// `true` = allow, `false` = block (Chrome `contentSettings.autoVerify`).
        var autoVerify: Bool?
        /// Per-site user-agent mode override (nil = follow Settings → Advanced).
        var userAgent: UserAgentMode?
        /// Custom user-agent string when `userAgent == .custom`.
        var customUserAgent: String?
        /// `true`: the site's tabs are never unloaded automatically (idle, heavy, memory pressure).
        var neverSleep: Bool?

        var isEmpty: Bool {
            javaScript == nil && popups == nil && autoplay == nil && sound == nil
                && images == nil && cookies == nil && automaticDownloads == nil && clipboard == nil && autoVerify == nil
                && userAgent == nil && (customUserAgent?.isEmpty ?? true) && neverSleep == nil
        }

        /// This entry's choices, with `other`'s wherever this one has none.
        func filling(from other: Entry?) -> Entry {
            guard let other else { return self }
            return Entry(
                javaScript: javaScript ?? other.javaScript, popups: popups ?? other.popups,
                autoplay: autoplay ?? other.autoplay, sound: sound ?? other.sound, images: images ?? other.images,
                cookies: cookies ?? other.cookies, automaticDownloads: automaticDownloads ?? other.automaticDownloads,
                clipboard: clipboard ?? other.clipboard, autoVerify: autoVerify ?? other.autoVerify,
                userAgent: userAgent ?? other.userAgent,
                customUserAgent: userAgent != nil ? customUserAgent : (customUserAgent ?? other.customUserAgent),
                neverSleep: neverSleep ?? other.neverSleep
            )
        }
    }

    static let shared = SiteSettings()

    private(set) var sites: [String: Entry] = [:]
    /// Storage Access answers, "embedded|top-level" → allowed.
    private(set) var storageAccess: [String: Bool] = [:]
    /// Default sound setting when a site has no entry of its own (nil = allow).
    var defaultSound: Bool? {
        didSet { save() }
    }
    /// Default images setting when a site has no entry of its own (nil = allow).
    var defaultImages: Bool? {
        didSet { save(); rebuildContentRules() }
    }
    /// Default cookies setting (`"allow"`, `"block"`, `"session_only"`; nil = `"allow"`).
    var defaultCookies: String? {
        didSet { save(); rebuildContentRules() }
    }
    /// Default automatic downloads setting (`"allow"`, `"block"`, `"ask"`; nil = `"ask"`).
    var defaultAutomaticDownloads: String? {
        didSet { save() }
    }
    /// Default clipboard read setting (`"allow"`, `"block"`, `"ask"`; nil = `"ask"`).
    var defaultClipboard: String? {
        didSet { save(); rebuildClipboardScript() }
    }
    /// Default auto-verify (Private State Tokens) setting (nil = allow).
    var defaultAutoVerify: Bool? {
        didSet { save(); rebuildAutoVerifyScript() }
    }
    /// Incognito's own choices: only the fields changed there, so everything else keeps
    /// following the normal entry, including later changes to it.
    @ObservationIgnored private var incognitoSites: [String: Entry] = [:]
    @ObservationIgnored private var incognitoStorageAccess: [String: Bool] = [:]
    @ObservationIgnored private let file = Paths.appSupport.appendingPathComponent("site-settings.json")

    /// The rule list and scripts installed in one kind of window. Normal and Incognito web
    /// views get their own, so Incognito-only choices never reach a normal page.
    private final class Installed {
        let controllers = NSHashTable<WKUserContentController>.weakObjects()
        var contentRules: WKContentRuleList?
        var clipboardScript: WKUserScript?
        var autoVerifyScript: WKUserScript?
        var rulesGeneration = 0
        var rulesCompiledGeneration = -1
    }
    @ObservationIgnored private let normalInstall = Installed()
    @ObservationIgnored private let incognitoInstall = Installed()

    private func installed(_ incognito: Bool) -> Installed { incognito ? incognitoInstall : normalInstall }

    /// Every site's settings as one kind of window sees them.
    private func effectiveSites(incognito: Bool) -> [String: Entry] {
        guard incognito else { return sites }
        var merged = sites
        for (key, overlay) in incognitoSites { merged[key] = overlay.filling(from: sites[key]) }
        return merged
    }

    struct Saved: Codable {
        var sites: [String: Entry]
        var storageAccess: [String: Bool]?
        var defaultSound: Bool?
        var defaultImages: Bool?
        var defaultCookies: String?
        var defaultAutomaticDownloads: String?
        var defaultClipboard: String?
        var defaultAutoVerify: Bool?
    }

    private init() {
        if let saved = DataFile.load(Saved.self, from: file).value {
            sites = saved.sites
            storageAccess = saved.storageAccess ?? [:]
            defaultSound = saved.defaultSound
            defaultImages = saved.defaultImages
            defaultCookies = saved.defaultCookies
            defaultAutomaticDownloads = saved.defaultAutomaticDownloads
            defaultClipboard = saved.defaultClipboard
            defaultAutoVerify = saved.defaultAutoVerify
        }
    }

    func soundAllowed(for url: URL?, incognito: Bool) -> Bool {
        entry(for: url, incognito: incognito).sound ?? defaultSound ?? true
    }

    func imagesAllowed(for url: URL?, incognito: Bool) -> Bool {
        entry(for: url, incognito: incognito).images ?? defaultImages ?? true
    }

    func cookiesSetting(for url: URL?, incognito: Bool) -> String {
        entry(for: url, incognito: incognito).cookies ?? defaultCookies ?? "allow"
    }

    func automaticDownloadsSetting(for url: URL?, incognito: Bool) -> String {
        entry(for: url, incognito: incognito).automaticDownloads ?? defaultAutomaticDownloads ?? "ask"
    }

    func clipboardSetting(for url: URL?, incognito: Bool) -> String {
        entry(for: url, incognito: incognito).clipboard ?? defaultClipboard ?? "ask"
    }

    /// The site is set never to be unloaded automatically (its tabs still sleep when you ask).
    func neverSleeps(_ url: URL?, incognito: Bool) -> Bool {
        guard url != nil, !sites.isEmpty || (incognito && !incognitoSites.isEmpty) else { return false }
        return entry(for: url, incognito: incognito).neverSleep == true
    }

    /// Sites set never to be unloaded, for Settings › Tabs.
    var neverSleepSites: [String] {
        sites.filter { $0.value.neverSleep == true }.keys.sorted()
    }

    func autoVerifyAllowed(for url: URL?, incognito: Bool) -> Bool {
        entry(for: url, incognito: incognito).autoVerify ?? defaultAutoVerify ?? true
    }

    /// Effective user agent string for `url` (nil = WebKit's default Safari UA).
    /// Applies a per-site override when configured; otherwise falls back to Settings → Advanced.
    func resolvedUserAgent(for url: URL?, incognito: Bool) -> String? {
        let e = entry(for: url, incognito: incognito)
        guard let mode = e.userAgent else {
            // Edge Add-ons installs only into Edge (`ExtensionStoreBridge.edgeScripts`).
            if url?.host == ExtensionStoreBridge.edgeHost { return BrowserVersions.edgeUserAgent }
            return AppSettings.shared.advanced.resolvedUserAgent
        }
        switch mode {
        case .safari: return nil
        case .chrome: return BrowserVersions.chromeUserAgent
        case .firefox: return BrowserVersions.firefoxUserAgent
        case .custom:
            let trimmed = (e.customUserAgent ?? "").trimmed
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    /// Installs the image / cookie rules and clipboard / auto-verify scripts in a new web view's
    /// controller: Incognito's (`incognito`) or the normal windows' set.
    func attachContentRules(to controller: WKUserContentController, incognito: Bool) {
        let target = installed(incognito)
        target.controllers.add(controller)
        if let rules = target.contentRules {
            controller.add(rules)
        } else if target.rulesCompiledGeneration != target.rulesGeneration, !contentRulesJSON(incognito: incognito).isEmpty {
            rebuildContentRules(incognito: incognito)
        }
        if let script = target.clipboardScript {
            controller.addUserScript(script)
        } else if hasBlockedClipboardRule(incognito: incognito) {
            rebuildClipboardScript(incognito: incognito)
        }
        if let script = target.autoVerifyScript {
            controller.addUserScript(script)
        } else if hasBlockedAutoVerifyRule(incognito: incognito) {
            rebuildAutoVerifyScript(incognito: incognito)
        }
    }

    private static func removeScript(_ script: WKUserScript?, from target: Installed) {
        guard let script else { return }
        let removeSel = NSSelectorFromString("_removeUserScript:")
        for controller in target.controllers.allObjects where controller.responds(to: removeSel) {
            controller.perform(removeSel, with: script)
        }
    }

    private func hasBlockedAutoVerifyRule(incognito: Bool) -> Bool {
        if defaultAutoVerify == false { return true }
        return effectiveSites(incognito: incognito).values.contains { $0.autoVerify == false }
    }

    /// Installs or removes a lightweight `.atDocumentStart` script enforcing `contentSettings.autoVerify`
    /// `"block"` rules. Zero page overhead when no auto-verify block rules exist.
    func rebuildAutoVerifyScript() {
        rebuildAutoVerifyScript(incognito: false)
        rebuildAutoVerifyScript(incognito: true)
    }

    private func rebuildAutoVerifyScript(incognito: Bool) {
        let target = installed(incognito)
        Self.removeScript(target.autoVerifyScript, from: target)
        target.autoVerifyScript = nil
        guard hasBlockedAutoVerifyRule(incognito: incognito) else { return }

        let allSites = effectiveSites(incognito: incognito)
        func matchPatterns(for key: String) -> [String] {
            if let p = ContentSettingPattern(pattern: key) {
                let schemes = p.scheme == "*" ? ["http", "https"] : [p.scheme]
                return schemes.map { "\($0)://\(p.host)/*" }
            }
            return ["http://\(key)/*", "https://\(key)/*", "http://*.\(key)/*", "https://*.\(key)/*"]
        }

        let include: [String]
        let exclude: [String]
        if defaultAutoVerify == false {
            include = ["http://*/*", "https://*/*"]
            exclude = allSites.compactMap { $0.value.autoVerify == true ? $0.key : nil }
                .flatMap(matchPatterns(for:))
        } else {
            include = allSites.compactMap { $0.value.autoVerify == false ? $0.key : nil }
                .flatMap(matchPatterns(for:))
            exclude = []
        }
        guard !include.isEmpty else { return }

        let source = #"""
        (() => {
          try {
            if (typeof Document !== 'undefined') {
              if ('hasPrivateToken' in Document.prototype) {
                Object.defineProperty(Document.prototype, 'hasPrivateToken', { value: () => Promise.resolve(false), configurable: true });
              }
              if ('hasRedemptionRecord' in Document.prototype) {
                Object.defineProperty(Document.prototype, 'hasRedemptionRecord', { value: () => Promise.resolve(false), configurable: true });
              }
            }
          } catch (e) {}
          try {
            const origFetch = window.fetch;
            if (typeof origFetch === 'function') {
              window.fetch = function (input, init) {
                if (init && typeof init === 'object' && 'privateToken' in init) {
                  const copy = Object.assign({}, init);
                  delete copy.privateToken;
                  return origFetch.call(this, input, copy);
                }
                return origFetch.call(this, input, init);
              };
            }
          } catch (e) {}
        })();
        """#
        let script = ExtensionContentScripts.makeScript(
            source: source, time: .atDocumentStart, mainFrameOnly: false,
            include: include, exclude: exclude, world: .page
        )
        target.autoVerifyScript = script
        for controller in target.controllers.allObjects {
            controller.addUserScript(script)
        }
    }

    private func hasBlockedClipboardRule(incognito: Bool) -> Bool {
        if defaultClipboard == "block" { return true }
        return effectiveSites(incognito: incognito).values.contains { $0.clipboard == "block" }
    }

    /// Installs or removes a lightweight `.atDocumentStart` script enforcing `contentSettings.clipboard`
    /// `"block"` rules. Does nothing (zero page overhead) when no clipboard block rules exist.
    func rebuildClipboardScript() {
        rebuildClipboardScript(incognito: false)
        rebuildClipboardScript(incognito: true)
    }

    private func rebuildClipboardScript(incognito: Bool) {
        let target = installed(incognito)
        Self.removeScript(target.clipboardScript, from: target)
        target.clipboardScript = nil
        guard hasBlockedClipboardRule(incognito: incognito) else { return }

        let allSites = effectiveSites(incognito: incognito)
        func matchPatterns(for key: String) -> [String] {
            if let p = ContentSettingPattern(pattern: key) {
                let schemes = p.scheme == "*" ? ["http", "https"] : [p.scheme]
                return schemes.map { "\($0)://\(p.host)/*" }
            }
            return ["http://\(key)/*", "https://\(key)/*", "http://*.\(key)/*", "https://*.\(key)/*"]
        }

        let include: [String]
        let exclude: [String]
        if defaultClipboard == "block" {
            include = ["http://*/*", "https://*/*"]
            exclude = allSites.compactMap { $0.value.clipboard == "allow" || $0.value.clipboard == "ask" ? $0.key : nil }
                .flatMap(matchPatterns(for:))
        } else {
            include = allSites.compactMap { $0.value.clipboard == "block" ? $0.key : nil }
                .flatMap(matchPatterns(for:))
            exclude = []
        }
        guard !include.isEmpty else { return }

        let source = #"""
        (() => {
          const deny = () => Promise.reject(new DOMException('Clipboard read blocked by site setting.', 'NotAllowedError'));
          try {
            if (navigator.clipboard) {
              Object.defineProperty(navigator.clipboard, 'read', { value: deny, configurable: true });
              Object.defineProperty(navigator.clipboard, 'readText', { value: deny, configurable: true });
            }
          } catch (e) {}
          try {
            const orig = Document.prototype.execCommand;
            if (typeof orig === 'function') {
              Document.prototype.execCommand = function (cmd) {
                if (String(cmd || '').toLowerCase() === 'paste') return false;
                return orig.apply(this, arguments);
              };
            }
          } catch (e) {}
        })();
        """#
        let script = ExtensionContentScripts.makeScript(
            source: source, time: .atDocumentStart, mainFrameOnly: false,
            include: include, exclude: exclude, world: .page
        )
        target.clipboardScript = script
        for controller in target.controllers.allObjects {
            controller.addUserScript(script)
        }
    }

    /// Builds the `WKContentRuleList` rules enforcing per-site / global image and cookie blocking.
    /// Empty when nothing blocks images or cookies (so zero cost on pages).
    func contentRulesJSON(incognito: Bool = false) -> [[String: Any]] {
        var rules: [[String: Any]] = []

        func topURLRegex(for key: String) -> String? {
            // WebKit content-blocker regexes reject `(?:...)`, `|`, and non-terminal `$`;
            // normalized HTTP(S) top-level URLs always have a `/` after the authority.
            if let pattern = ContentSettingPattern(pattern: key) {
                let scheme = pattern.scheme == "*" ? "https?" : NSRegularExpression.escapedPattern(for: pattern.scheme)
                let host: String
                if pattern.host == "*" {
                    host = "[^/]+"
                } else if pattern.host.hasPrefix("*.") {
                    let bare = NSRegularExpression.escapedPattern(for: String(pattern.host.dropFirst(2)))
                    host = "([^/]+\\.)?" + bare
                } else {
                    host = NSRegularExpression.escapedPattern(for: pattern.host)
                }
                let port = (pattern.port != nil && pattern.port != "*") ? ":" + NSRegularExpression.escapedPattern(for: pattern.port!) : "(:[0-9]+)?"
                return "^\(scheme)://\(host)\(port)/"
            }
            let escaped = NSRegularExpression.escapedPattern(for: key)
            return "^https?://(www\\.)?\(escaped)(:[0-9]+)?/"
        }

        // Images rules.
        let allSites = effectiveSites(incognito: incognito)
        let blockedImageURLs = allSites.compactMap { key, entry -> String? in
            entry.images == false ? topURLRegex(for: key) : nil
        }
        let allowedImageURLs = allSites.compactMap { key, entry -> String? in
            entry.images == true ? topURLRegex(for: key) : nil
        }
        if defaultImages == false {
            var trigger: [String: Any] = ["url-filter": ".*", "resource-type": ["image"]]
            if !allowedImageURLs.isEmpty { trigger["unless-top-url"] = allowedImageURLs }
            rules.append(["trigger": trigger, "action": ["type": "block"]])
        } else if !blockedImageURLs.isEmpty {
            rules.append([
                "trigger": ["url-filter": ".*", "resource-type": ["image"], "if-top-url": blockedImageURLs],
                "action": ["type": "block"],
            ])
        }

        // Cookies rules.
        let blockedCookieURLs = allSites.compactMap { key, entry -> String? in
            entry.cookies == "block" ? topURLRegex(for: key) : nil
        }
        let allowedCookieURLs = allSites.compactMap { key, entry -> String? in
            (entry.cookies == "allow" || entry.cookies == "session_only") ? topURLRegex(for: key) : nil
        }
        if defaultCookies == "block" {
            var trigger: [String: Any] = ["url-filter": ".*"]
            if !allowedCookieURLs.isEmpty { trigger["unless-top-url"] = allowedCookieURLs }
            rules.append(["trigger": trigger, "action": ["type": "block-cookies"]])
        } else if !blockedCookieURLs.isEmpty {
            rules.append([
                "trigger": ["url-filter": ".*", "if-top-url": blockedCookieURLs],
                "action": ["type": "block-cookies"],
            ])
        }

        return rules
    }

    func rebuildContentRules() {
        rebuildContentRules(incognito: false)
        rebuildContentRules(incognito: true)
    }

    private func rebuildContentRules(incognito: Bool) {
        let target = installed(incognito)
        target.rulesGeneration += 1
        let generation = target.rulesGeneration
        let rules = contentRulesJSON(incognito: incognito)
        let live = target.controllers.allObjects
        // Nothing to block, or no web view of this kind left (the last Incognito window has
        // closed): the old list comes out now. Otherwise it stays until its successor is in.
        if rules.isEmpty || live.isEmpty {
            if let old = target.contentRules { live.forEach { $0.remove(old) } }
            target.contentRules = nil
            target.rulesCompiledGeneration = rules.isEmpty ? generation : -1
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return }
        target.rulesCompiledGeneration = generation
        let identifier = incognito ? "tuff-content-settings-incognito" : "tuff-content-settings"
        WKContentRuleListStore.default()?.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { [weak target] list, error in
            if let error { NSLog("Tuff: site content rules failed to compile: \(error.localizedDescription)") }
            DispatchQueue.main.async {
                guard let target, target.rulesGeneration == generation, let list else { return }
                let old = target.contentRules
                target.contentRules = list
                for controller in target.controllers.allObjects {
                    if let old { controller.remove(old) }
                    controller.add(list)
                }
            }
        }
    }

    /// Whether anything is set to keep cookies only until quit.
    var hasSessionOnlyCookies: Bool {
        defaultCookies == "session_only" || sites.values.contains { $0.cookies == "session_only" }
    }

    /// The origin a cookie belongs to, as Chrome works it out for content settings: its domain
    /// without the leading dot, `https` for a Secure cookie and `http` otherwise, default port
    /// (cookies aren't tied to a port).
    static func cookieOrigin(_ cookie: HTTPCookie) -> URL? {
        var host = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
        guard !host.isEmpty else { return nil }
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        return URL(string: "\(cookie.isSecure ? "https" : "http")://\(host)/")
    }

    /// Whether the cookie settings say to delete `cookie` at quit.
    func clearsAtQuit(_ cookie: HTTPCookie) -> Bool {
        guard let origin = Self.cookieOrigin(cookie) else { return false }
        func pattern(_ key: String) -> ContentSettingPattern? {
            ContentSettingPattern(pattern: key) ?? ContentSettingPattern(pattern: "*://*.\(key)/*")
        }
        // The most specific site rule decides; with none, the default does.
        let rule = sites.compactMap { key, entry -> (String, Int)? in
            guard let cookies = entry.cookies, let pattern = pattern(key), pattern.matches(origin) else { return nil }
            return (cookies, pattern.specificity)
        }.max { $0.1 < $1.1 }?.0
        return (rule ?? defaultCookies) == "session_only"
    }

    /// Deletes the cookies of sites set to `session_only` from every profile's store (called on
    /// quit), then calls `done` once every delete has finished.
    func clearSessionOnlyCookies(then done: @escaping () -> Void = {}) {
        guard hasSessionOnlyCookies else { done(); return }
        let group = DispatchGroup()
        for store in DataStores.all {
            let cookieStore = store.httpCookieStore
            group.enter()
            cookieStore.getAllCookies { [weak self] cookies in
                for cookie in cookies where self?.clearsAtQuit(cookie) == true {
                    group.enter()
                    cookieStore.delete(cookie) { group.leave() }
                }
                group.leave()
            }
        }
        group.notify(queue: .main, execute: done)
    }

    /// The key a page's settings are kept under: its host, lowercased, without "www.".
    static func key(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    static func key(forDomain domain: String) -> String {
        var host = domain.lowercased()
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    private func matchingEntry(in entries: [String: Entry], for url: URL?) -> (key: String, entry: Entry)? {
        entries.compactMap { key, entry -> (String, Entry, Int)? in
            guard key.contains("://"), let pattern = ContentSettingPattern(pattern: key), pattern.matches(url) else { return nil }
            return (key, entry, pattern.specificity)
        }.max { $0.2 < $1.2 }.map { ($0.0, $0.1) }
    }

    /// The entry for `url` in `entries` (a site's own key, else the most specific pattern),
    /// with how specific it is.
    private func resolve(in entries: [String: Entry], key: String, url: URL?) -> (entry: Entry, specificity: Int)? {
        if let exact = entries[key] { return (exact, .max) }
        return matchingEntry(in: entries, for: url).map { ($0.entry, ContentSettingPattern(pattern: $0.key)?.specificity ?? 0) }
    }

    /// A site's settings. In Incognito, its own choices win field by field over the normal
    /// ones, unless the normal entry is for a more specific site.
    func entry(for url: URL?, incognito: Bool) -> Entry {
        guard let key = Self.key(for: url) else { return Entry() }
        let normal = resolve(in: sites, key: key, url: url)
        guard incognito, let overlay = resolve(in: incognitoSites, key: key, url: url) else { return normal?.entry ?? Entry() }
        guard let normal else { return overlay.entry }
        return overlay.specificity >= normal.specificity
            ? overlay.entry.filling(from: normal.entry)
            : normal.entry.filling(from: overlay.entry)
    }

    /// Only Incognito's own choices for `url`, without what it inherits from normal windows.
    func incognitoOverrides(for url: URL?) -> Entry {
        guard let key = Self.key(for: url) else { return Entry() }
        return resolve(in: incognitoSites, key: key, url: url)?.entry ?? Entry()
    }

    func update(_ url: URL?, incognito: Bool, _ change: (inout Entry) -> Void) {
        guard let key = Self.key(for: url) else { return }
        update(key: key, incognito: incognito, change)
    }

    func update(key: String, incognito: Bool, _ change: (inout Entry) -> Void) {
        if incognito {
            // Only what Incognito changes; the rest keeps following the normal entry.
            var entry = incognitoSites[key] ?? Entry()
            change(&entry)
            incognitoSites[key] = entry.isEmpty ? nil : entry
            return
        }
        var entry = sites[key] ?? Entry()
        change(&entry)
        sites[key] = entry.isEmpty ? nil : entry
        save()
    }

    func remove(site key: String) {
        sites[key] = nil
        save()
    }

    /// Every site's own JavaScript, pop-up and autoplay settings (cross-site cookie answers stay).
    func removeSites() {
        sites.removeAll()
        save()
    }

    // MARK: Cross-site cookies (Storage Access API)

    func storageAccess(domain: String, under top: String, incognito: Bool) -> Bool? {
        let key = Self.key(forDomain: domain) + "|" + Self.key(forDomain: top)
        if incognito, let answer = incognitoStorageAccess[key] { return answer }
        return storageAccess[key]
    }

    func setStorageAccess(_ allowed: Bool, domain: String, under top: String, incognito: Bool) {
        let key = Self.key(forDomain: domain) + "|" + Self.key(forDomain: top)
        if incognito {
            incognitoStorageAccess[key] = allowed
        } else {
            storageAccess[key] = allowed
            save()
        }
    }

    func removeStorageAccess(_ key: String) {
        storageAccess[key] = nil
        save()
    }

    func removeAll() {
        sites.removeAll()
        storageAccess.removeAll()
        save()
    }

    /// Called when the last Incognito window closes.
    func forgetIncognito() {
        let hadSites = !incognitoSites.isEmpty
        incognitoSites.removeAll()
        incognitoStorageAccess.removeAll()
        guard hadSites else { return }
        rebuildContentRules(incognito: true)
        rebuildClipboardScript(incognito: true)
        rebuildAutoVerifyScript(incognito: true)
    }

    private func save() {
        let payload = Saved(
            sites: sites, storageAccess: storageAccess,
            defaultSound: defaultSound, defaultImages: defaultImages,
            defaultCookies: defaultCookies, defaultAutomaticDownloads: defaultAutomaticDownloads,
            defaultClipboard: defaultClipboard, defaultAutoVerify: defaultAutoVerify
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        DataFile.write(data, to: file, item: .sites, retry: { [weak self] in self?.save() })
    }

    // MARK: Applying

    /// Sets a page load's JavaScript, pop-up and autoplay rules from Settings and the site's own
    /// choices. Called for every main-frame navigation; pop-up and autoplay use WebKit's
    /// per-page policies (`_setPopUpPolicy:`, `_setAutoplayPolicy:`; key-value coding finds the
    /// underscored setter from the plain key), so a site's choice doesn't leak
    /// into the pop-up tabs that share its preferences.
    static func apply(to preferences: WKWebpagePreferences, for url: URL?, incognito: Bool) {
        let privacy = AppSettings.shared.privacy
        let site = shared.entry(for: url, incognito: incognito)
        preferences.allowsContentJavaScript = site.javaScript ?? privacy.javaScript
        // _WKWebsitePopUpPolicy: 0 default (the global preference), 1 allow, 2 block.
        if let popups = site.popups, preferences.responds(to: NSSelectorFromString("_setPopUpPolicy:")) {
            preferences.setValue(popups ? 1 : 2, forKey: "popUpPolicy")
        }
        // _WKWebsiteAutoplayPolicy: 0 default (the configuration's), 1 allow, 2 without sound, 3 deny.
        if let autoplay = site.autoplay, preferences.responds(to: NSSelectorFromString("_setAutoplayPolicy:")) {
            let value = switch autoplay {
            case .allow: 1
            case .muted: 2
            case .never: 3
            }
            preferences.setValue(value, forKey: "autoplayPolicy")
        }
    }

    /// Turns WebKit's cross-site tracking prevention (which blocks third-party cookies) on or
    /// off for every website data store in use, as Settings → Privacy says.
    static func applyCookiePolicy(to stores: [WKWebsiteDataStore]) {
        let block = AppSettings.shared.privacy.blockCrossSiteCookies
        for store in stores where store.responds(to: NSSelectorFromString("_setResourceLoadStatisticsEnabled:")) {
            store.setValue(block, forKey: "resourceLoadStatisticsEnabled")
        }
    }
}

// MARK: - Page menu: Site Settings

/// The page menu's "Site Settings" page: this site's permissions (Ask, Allow or Deny), and its
/// JavaScript, pop-ups and autoplay, each "Default" (as Settings says), "Allow" or "Block".
/// Changing one of the last three reloads the page.
struct SiteSettingsPanel: View {
    @Environment(BrowserState.self) private var state
    let back: () -> Void
    private var store: SiteSettings { .shared }
    private var permissions: SitePermissions { .shared }

    var body: some View {
        let tab = state.selectedTab
        let url = tab?.url
        let incognito = state.isPrivate
        let profileID = incognito ? state.bookmarksProfileID : (tab.flatMap { state.profile(containing: $0)?.id } ?? state.currentProfile.id)
        // In Incognito, "Default" is whatever normal windows use for the site.
        let normal = store.entry(for: url, incognito: false)
        let entry = incognito ? store.incognitoOverrides(for: url) : normal
        let inherited = incognito ? normal : SiteSettings.Entry()
        let privacy = AppSettings.shared.privacy
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                IconButton(symbol: "chevron.left", size: 11, weight: .bold, side: 24, help: "Back", action: back)
                Text(SiteSettings.key(for: url) ?? "Site Settings")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 0)
            }
            .padding(.leading, -4)

            if let origin = SitePermissions.origin(of: url) {
                VStack(spacing: 4) {
                    // Incognito windows never get notifications, and few sites ever want MIDI.
                    ForEach(SitePermissionKind.perSite.filter { kind in
                        kind == .midi ? SitePermissions.shared.setting(origin: origin, kind: kind, profileID: profileID, incognito: incognito) != .ask
                            : !incognito || kind != .notifications
                    }, id: \.self) { kind in
                        permissionRow(kind, origin: origin, profileID: profileID, incognito: incognito)
                    }
                }
            }

            VStack(spacing: 4) {
                row("JavaScript", symbol: "curlybraces", value: entry.javaScript, fallback: inherited.javaScript ?? privacy.javaScript) { value in
                    change(url, tab) { $0.javaScript = value }
                }
                row("Pop-ups", symbol: "macwindow.on.rectangle", value: entry.popups, fallback: inherited.popups ?? !privacy.blockPopups) { value in
                    change(url, tab) { $0.popups = value }
                }
                autoplayRow(entry.autoplay, fallback: inherited.autoplay ?? privacy.autoplay) { value in
                    change(url, tab) { $0.autoplay = value }
                }
                SiteSettingRow(title: "Unloading", symbol: "moon.zzz") {
                    Menu {
                        Button("Default") { store.update(url, incognito: incognito) { $0.neverSleep = nil } }
                        Button("Never") { store.update(url, incognito: incognito) { $0.neverSleep = true } }
                    } label: {
                        Text(entry.neverSleep == true ? "Never" : (inherited.neverSleep == true ? "Default (Never)" : "Default"))
                    }
                }
                userAgentRow(
                    entry.userAgent,
                    customString: entry.customUserAgent,
                    fallback: inherited.userAgent ?? AppSettings.shared.advanced.userAgent,
                    url: url,
                    tab: tab
                )
            }

            if !incognito, let origin = SitePermissions.origin(of: url) {
                Button {
                    state.pageMenuVisible = false
                    state.toolbarMenuVisible = false
                    AppDelegate.shared?.showSettings(tab: .websites, site: origin, profileID: profileID)
                } label: {
                    Label("All Site Settings…", systemImage: "gearshape")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary.opacity(0.75))
                .padding(.leading, 2)
            }

            if !incognito, SiteSettings.key(for: url) != nil {
                Button {
                    clearData(for: url, tab: tab)
                } label: {
                    Label("Clear Website Data…", systemImage: "trash")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.red.opacity(0.85))
                .padding(.leading, 2)
            }

            Text(incognito ? "Kept until you close Incognito." : "Default follows Settings → Websites.")
                .font(.system(size: 11))
                .foregroundStyle(.primary.opacity(0.45))
                .padding(.leading, 2)
        }
        .disabled(SiteSettings.key(for: url) == nil)
    }

    /// Removes this site's cookies and storage in every profile (after asking), then reloads.
    private func clearData(for url: URL?, tab: Tab?) {
        state.pageMenuVisible = false
        state.toolbarMenuVisible = false
        WebsiteData.siteName(for: url) { name in
            let site = name ?? SiteSettings.key(for: url) ?? "this site"
            Task { @MainActor in
                guard name != nil else {
                    state.show(Toast(symbol: "checkmark", text: "\(site) has no data stored"))
                    return
                }
                let confirmed = await PromptPresenter.present(Prompt(
                    browser: state, icon: tab?.favicon, symbol: "trash.fill", symbolColor: .red,
                    title: "Clear \(site)’s website data?",
                    message: "Its cookies and site storage are removed in every profile, and the page reloads. You may be signed out of \(site).",
                    confirmTitle: "Clear", destructive: true
                ))
                guard confirmed, let name else { return }
                WebsiteData.remove(site: name) {
                    tab?.reload()
                    state.show(Toast(symbol: "trash", text: "Cleared \(site)’s data"))
                }
            }
        }
    }

    private func change(_ url: URL?, _ tab: Tab?, _ edit: (inout SiteSettings.Entry) -> Void) {
        store.update(url, incognito: state.isPrivate, edit)
        tab?.reload()
    }

    private func permissionRow(_ kind: SitePermissionKind, origin: String, profileID: UUID?, incognito: Bool) -> some View {
        let current = permissions.setting(origin: origin, kind: kind, profileID: profileID, incognito: incognito)
        return SiteSettingRow(title: kind.label, symbol: kind.symbols.first ?? "questionmark") {
            Menu {
                ForEach(PermissionSetting.allCases) { setting in
                    Button(setting.label) { permissions.set(setting, origin: origin, kind: kind, profileID: profileID, incognito: incognito) }
                }
            } label: {
                Text(current.label)
            }
        }
    }

    private func row(_ title: String, symbol: String, value: Bool?, fallback: Bool, set: @escaping (Bool?) -> Void) -> some View {
        SiteSettingRow(title: title, symbol: symbol) {
            Menu {
                Button("Default (\(fallback ? "Allow" : "Block"))") { set(nil) }
                Button("Allow") { set(true) }
                Button("Block") { set(false) }
            } label: {
                Text(value.map { $0 ? "Allow" : "Block" } ?? "Default")
            }
        }
    }

    private func autoplayRow(_ value: AutoplayPolicy?, fallback: AutoplayPolicy, set: @escaping (AutoplayPolicy?) -> Void) -> some View {
        SiteSettingRow(title: "Autoplay", symbol: "play.rectangle") {
            Menu {
                Button("Default (\(fallback.label))") { set(nil) }
                ForEach(AutoplayPolicy.allCases) { policy in
                    Button(policy.label) { set(policy) }
                }
            } label: {
                Text(value?.label ?? "Default")
            }
        }
    }

    private func userAgentRow(
        _ value: UserAgentMode?,
        customString: String?,
        fallback: UserAgentMode,
        url: URL?,
        tab: Tab?
    ) -> some View {
        SiteSettingRow(title: "User Agent", symbol: "desktopcomputer") {
            Menu {
                Button("Default (\(fallback.label))") {
                    change(url, tab) {
                        $0.userAgent = nil
                        $0.customUserAgent = nil
                    }
                }
                Divider()
                ForEach(UserAgentMode.allCases) { mode in
                    if mode == .custom {
                        Button("Custom…") {
                            let existing = customString ?? ""
                            state.pageMenuVisible = false
                            state.toolbarMenuVisible = false
                            Task { @MainActor in
                                var prompt = Prompt(
                                    symbol: "desktopcomputer",
                                    title: "Custom User Agent",
                                    message: "Override the User-Agent header for \(SiteSettings.key(for: url) ?? "this site").",
                                    confirmTitle: "Save",
                                    fields: [Prompt.Field(placeholder: "Mozilla/5.0 …", text: existing)]
                                )
                                prompt.browser = state
                                let result = await PromptPresenter.ask(prompt)
                                guard result.confirmed else { return }
                                let typed = (result.fields.first ?? "").trimmed
                                change(url, tab) {
                                    if typed.isEmpty {
                                        $0.userAgent = nil
                                        $0.customUserAgent = nil
                                    } else {
                                        $0.userAgent = .custom
                                        $0.customUserAgent = typed
                                    }
                                }
                            }
                        }
                    } else {
                        Button(mode.label) {
                            change(url, tab) {
                                $0.userAgent = mode
                                $0.customUserAgent = nil
                            }
                        }
                    }
                }
            } label: {
                Text(value?.label ?? "Default")
            }
        }
    }
}

private struct SiteSettingRow<Control: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary.opacity(0.6))
                .frame(width: 18)
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
            Spacer(minLength: 6)
            control()
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .fixedSize()
                .font(.system(size: 12))
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.primary.opacity(0.07)))
    }
}

// MARK: - Storage Access prompt

extension Tab {
    /// A site embedded in this page (a comment widget, a sign-in frame) asked to use its own
    /// cookies here (`document.requestStorageAccess()`). Cross-site cookies are otherwise
    /// blocked, so this is how one site at a time gets them, like Safari's prompt. Remembered
    /// per pair of sites.
    @objc(_webView:requestStorageAccessPanelForDomain:underCurrentDomain:completionHandler:)
    func webView(
        _ webView: WKWebView, requestStorageAccessPanelForDomain domain: String,
        underCurrentDomain current: String, completionHandler: @escaping (Bool) -> Void
    ) {
        let incognito = browser?.isPrivate ?? false
        if let remembered = SiteSettings.shared.storageAccess(domain: domain, under: current, incognito: incognito) {
            completionHandler(remembered)
            return
        }
        let prompt = Prompt(
            icon: favicon,
            symbol: "lock.open.fill",
            title: "Let “\(domain)” use cookies on “\(current)”?",
            message: "This lets \(domain) see that you’ve used it before, and possibly track what you do on \(current).",
            confirmTitle: "Allow",
            cancelTitle: "Don’t Allow"
        )
        Task { @MainActor in
            guard let result = await askForPage(prompt) else { completionHandler(false); return }
            SiteSettings.shared.setStorageAccess(result.confirmed, domain: domain, under: current, incognito: incognito)
            completionHandler(result.confirmed)
        }
    }

    @objc(_webView:requestStorageAccessPanelForDomain:underCurrentDomain:forQuirkDomains:completionHandler:)
    func webView(
        _ webView: WKWebView, requestStorageAccessPanelForDomain domain: String,
        underCurrentDomain current: String, forQuirkDomains quirkDomains: NSDictionary?,
        completionHandler: @escaping (Bool) -> Void
    ) {
        self.webView(webView, requestStorageAccessPanelForDomain: domain, underCurrentDomain: current, completionHandler: completionHandler)
    }
}

// MARK: - Embeds that need their cookies

/// Google Docs, Slides, Sheets, Drive and Calendar embedded in another site need google.com's
/// cookies, but they never call `document.requestStorageAccess()` themselves, so with cross-site
/// cookies blocked they show "Can't access your Google Account" (Safari does the same). When
/// one of those frames loads without access, Tuff asks for it on the frame's behalf: WebKit then
/// raises the usual Storage Access card (above, remembered per pair of sites) and, once allowed,
/// the frame reloads with its cookies. WebKit only allows this for a site the user has used
/// directly before; otherwise the request quietly fails and nothing is shown.
enum EmbeddedSignIn {
    private static let world = WKContentWorld.world(name: "TuffEmbeddedSignIn")
    private static let handlerName = "tuffEmbeddedSignIn"
    private static let hosts: Set<String> = ["docs.google.com", "drive.google.com", "calendar.google.com", "sites.google.com"]

    private static let script = """
    (() => {
        if (window.top === window || !\(Array(hosts).description).includes(location.hostname)) return;
        if (!document.hasStorageAccess) return;
        document.hasStorageAccess().then(has => {
            if (!has) window.webkit.messageHandlers.\(handlerName).postMessage(location.hostname);
        });
    })();
    """

    private static let installedScript = ExtensionContentScripts.makeScript(
        source: script, time: .atDocumentEnd, mainFrameOnly: false,
        include: hosts.sorted().map { "https://\($0)/*" }, exclude: [], world: world
    )
    private static let messageHandler = MessageHandler()

    static func install(into controller: WKUserContentController) {
        // Only into those hosts' frames: a script in a world of its own costs every other frame a
        // second JavaScript global object for nothing.
        controller.addUserScript(installedScript)
        controller.add(messageHandler, contentWorld: world, name: handlerName)
    }

    private final class MessageHandler: NSObject, WKScriptMessageHandler {
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            let frame = message.frameInfo
            guard !frame.isMainFrame, EmbeddedSignIn.hosts.contains(frame.securityOrigin.host.lowercased()),
                  AppSettings.shared.privacy.blockCrossSiteCookies,
                  let webView = message.webView as? TuffWebView, webView.tab != nil else { return }
            // Run as a user gesture, which the Storage Access API needs. If the answer is no
            // (or WebKit refuses), the frame is left as it is, so this can't loop.
            let request = "document.requestStorageAccess().then(() => location.reload(), () => {}); 0"
            webView.evaluateJavaScript(request, in: frame, in: EmbeddedSignIn.world) { _ in }
        }
    }
}
