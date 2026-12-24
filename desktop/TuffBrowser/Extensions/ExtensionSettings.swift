import AppKit
import CoreText
import Network
import WebKit

/// Browser settings extensions can read and change through Chrome's `types.ChromeSetting`
/// shape (`get` / `set` / `clear` / `onChange`): `chrome.privacy.*`, `chrome.proxy.settings`,
/// Firefox's `browser.browserSettings.*`, and the font preferences behind `chrome.fontSettings`.
///
/// Each setting is either backed by one of Tuff's own (Settings → Privacy, say), in which case
/// an extension that sets it changes it there too, or is reported as not controllable with the
/// value Tuff actually uses. Like Chrome, one extension at a time controls a setting; `clear`
/// (or the extension being removed or turned off) puts back the value from before it took over.
final class ExtensionSettings {
    static let shared = ExtensionSettings()

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// One setting: how to read it, and how to change it if extensions may.
    struct Setting {
        var get: () -> Any
        var set: ((Any) throws -> Void)?
    }

    private var settings: [String: Setting] = [:]

    /// Saved across launches: who controls what, what to put back, and the values Tuff keeps
    /// only for extensions (proxy, fonts).
    struct Saved: Codable {
        var controllers: [String: String] = [:]
        var originals: [String: String] = [:]
        var values: [String: String] = [:]
    }

    private var saved = Saved()
    private let file = Paths.appSupport.appendingPathComponent("extension-settings.json")

    private init() {
        if let data = try? Data(contentsOf: file), let decoded = try? JSONDecoder().decode(Saved.self, from: data) {
            saved = decoded
        }
        registerPrivacy()
        registerBrowserSettings()
        registerProxy()
        registerFonts()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? data.write(to: file, options: .atomic)
    }

    private func register(_ path: String, get: @escaping () -> Any, set: ((Any) throws -> Void)? = nil) {
        settings[path] = Setting(get: get, set: set)
    }

    /// A setting that is always `value` and can't be changed.
    private func fixed(_ path: String, _ value: Any) {
        register(path, get: { value })
    }

    // MARK: ChromeSetting

    /// `incognito`: the value Incognito windows use. Only the proxy differs there: one set by an
    /// extension that isn't allowed in Incognito doesn't reach it.
    func get(_ path: String, extensionID: String, incognito: Bool = false) throws -> [String: Any] {
        guard let setting = settings[path] else { throw Failure("Unknown setting: \(path).") }
        var value = setting.get()
        if incognito, path == "proxy.settings", !proxyReachesIncognito { value = ["mode": "system", "proxyType": "system"] }
        return ["value": value, "levelOfControl": levelOfControl(path, extensionID: extensionID)]
    }

    /// Chrome's `scope` for `set` / `clear`. Tuff keeps one value per setting, for normal windows;
    /// it reaches Incognito too when the extension is allowed there (as Chrome's `regular` does),
    /// except a proxy set as `regular_only`. Incognito has no values of its own, so the Incognito
    /// scopes are refused, with Chrome's error when the extension isn't allowed in Incognito.
    static func checkScope(_ scope: Any?, allowedInIncognito: Bool) throws {
        switch scope as? String {
        case nil, "regular", "regular_only":
            return
        case "incognito_persistent", "incognito_session_only":
            guard allowedInIncognito else { throw Failure("You do not have permission to access incognito preferences.") }
            throw Failure("Tuff can’t give Incognito windows a setting of their own. A setting for normal windows applies there too while the extension is allowed in Incognito.")
        case let other:
            throw Failure("Unknown scope: \(other ?? "").")
        }
    }

    private func levelOfControl(_ path: String, extensionID: String) -> String {
        guard settings[path]?.set != nil else { return "not_controllable" }
        switch saved.controllers[path] {
        case nil: return "controllable_by_this_extension"
        case extensionID: return "controlled_by_this_extension"
        default: return "controlled_by_other_extensions"
        }
    }

    func set(_ path: String, value: Any, extensionID: String, regularOnly: Bool = false) throws {
        guard let setting = settings[path] else { throw Failure("Unknown setting: \(path).") }
        guard let apply = setting.set else { throw Failure("\(path) can’t be changed in Tuff.") }
        if let other = saved.controllers[path], other != extensionID {
            throw Failure("\(path) is controlled by another extension.")
        }
        let before = (controller: saved.controllers[path], original: saved.originals[path], regularOnly: saved.values[Self.proxyRegularOnlyKey])
        if saved.controllers[path] == nil { saved.originals[path] = Self.encode(setting.get()) }
        // Known before the value is applied: the proxy goes to Incognito by who set it.
        saved.controllers[path] = extensionID
        if path == "proxy.settings" { saved.values[Self.proxyRegularOnlyKey] = regularOnly ? "true" : nil }
        do {
            try apply(value)
        } catch {
            saved.controllers[path] = before.controller
            saved.originals[path] = before.original
            saved.values[Self.proxyRegularOnlyKey] = before.regularOnly
            throw error
        }
        save()
        changed(path)
    }

    func clear(_ path: String, extensionID: String) throws {
        guard settings[path] != nil else { throw Failure("Unknown setting: \(path).") }
        guard saved.controllers[path] == extensionID else { return }
        restore(path)
        save()
        changed(path)
    }

    /// The extension was removed or turned off: what it changed goes back.
    func extensionRemoved(_ extensionID: String) {
        let paths = saved.controllers.filter { $0.value == extensionID }.map(\.key)
        guard !paths.isEmpty else { return }
        for path in paths { restore(path) }
        save()
        paths.forEach(changed)
    }

    private func restore(_ path: String) {
        if let original = saved.originals[path].flatMap(Self.decode), let apply = settings[path]?.set {
            try? apply(original)
        }
        saved.controllers[path] = nil
        saved.originals[path] = nil
        if path == "proxy.settings" { saved.values[Self.proxyRegularOnlyKey] = nil }
    }

    /// Tells each listening extension, with the level of control as it sees it.
    private func changed(_ path: String) {
        guard let setting = settings[path] else { return }
        let value = setting.get()
        for id in ExtensionManager.shared.contexts.keys {
            ExtensionEventPush.shared.emit(
                "settings.onChange." + path,
                args: [["value": value, "levelOfControl": levelOfControl(path, extensionID: id)]],
                to: id
            )
        }
    }

    private static func encode(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: ["v": value], options: [.fragmentsAllowed]) else { return "null" }
        return String(data: data, encoding: .utf8) ?? "null"
    }

    private static func decode(_ text: String) -> Any? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["v"]
    }

    private static func bool(_ value: Any) throws -> Bool {
        guard let bool = value as? Bool else { throw Failure("The value must be a boolean.") }
        return bool
    }

    // MARK: chrome.privacy

    private var app: AppSettings { .shared }

    private func registerPrivacy() {
        register("privacy.services.safeBrowsingEnabled", get: { self.app.privacy.fraudWarnings }) {
            self.app.privacy.fraudWarnings = try Self.bool($0)
        }
        register("privacy.services.searchSuggestEnabled", get: { self.app.general.searchSuggestions }) {
            self.app.general.searchSuggestions = try Self.bool($0)
        }
        register("privacy.websites.thirdPartyCookiesAllowed", get: { !self.app.privacy.blockCrossSiteCookies }) {
            self.app.privacy.blockCrossSiteCookies = !(try Self.bool($0))
        }
        // What WebKit does, which Tuff has no switch for.
        fixed("privacy.network.networkPredictionEnabled", true)
        fixed("privacy.network.webRTCIPHandlingPolicy", "default")
        fixed("privacy.network.peerConnectionEnabled", true)
        for name in ["alternateErrorPagesEnabled", "autofillEnabled", "autofillAddressEnabled", "autofillCreditCardEnabled",
                     "passwordSavingEnabled", "safeBrowsingExtendedReportingEnabled", "spellingServiceEnabled",
                     "translationServiceEnabled"] {
            fixed("privacy.services." + name, false)
        }
        fixed("privacy.websites.hyperlinkAuditingEnabled", true)
        fixed("privacy.websites.referrersEnabled", true)
        fixed("privacy.websites.doNotTrackEnabled", false)
        fixed("privacy.websites.protectedContentEnabled", true)
        fixed("privacy.websites.topicsEnabled", false)
        fixed("privacy.websites.fledgeEnabled", false)
        fixed("privacy.websites.adMeasurementEnabled", false)
        fixed("privacy.websites.relatedWebsiteSetsEnabled", false)
        // Firefox.
        register("privacy.websites.cookieConfig", get: {
            ["behavior": self.app.privacy.blockCrossSiteCookies ? "reject_trackers" : "allow_all", "nonPersistentCookies": false]
        }) { value in
            guard let behavior = (value as? [String: Any])?["behavior"] as? String else { throw Failure("behavior is required.") }
            switch behavior {
            case "allow_all": self.app.privacy.blockCrossSiteCookies = false
            case "reject_trackers", "reject_third_party", "allow_visited", "reject_trackers_and_partition_foreign":
                self.app.privacy.blockCrossSiteCookies = true
            default: throw Failure("Tuff can’t use the cookie behaviour “\(behavior)”.")
            }
        }
        register("privacy.websites.trackingProtectionMode", get: { self.app.privacy.blockAds ? "always" : "never" })
        register("privacy.network.httpsOnlyMode", get: { "never" })
        fixed("privacy.websites.firstPartyIsolate", false)
        fixed("privacy.websites.resistFingerprinting", false)
        register("privacy.network.globalPrivacyControl", get: { self.app.privacy.globalPrivacyControl })
    }

    // MARK: browser.browserSettings (Firefox)

    private func registerBrowserSettings() {
        fixed("browserSettings.allowPopupsForUserEvents", true)
        fixed("browserSettings.cacheEnabled", true)
        fixed("browserSettings.closeTabsByDoubleClick", false)
        fixed("browserSettings.contextMenuShowEvent", "mousedown")
        fixed("browserSettings.ftpProtocolEnabled", false)
        fixed("browserSettings.homepageOverride", "about:blank")
        fixed("browserSettings.imageAnimationBehavior", "normal")
        fixed("browserSettings.newTabPageOverride", "about:newtab")
        register("browserSettings.newTabPosition", get: {
            self.app.tabs.newTabPosition == .bottom ? "atEnd" : "relatedAfterCurrent"
        })
        fixed("browserSettings.openBookmarksInNewTabs", false)
        fixed("browserSettings.openSearchResultsInNewTabs", false)
        fixed("browserSettings.openUrlbarResultsInNewTabs", false)
        fixed("browserSettings.webNotificationsDisabled", false)
        fixed("browserSettings.overrideDocumentColors", "never")
        fixed("browserSettings.overrideContentColorScheme", "auto")
        fixed("browserSettings.useDocumentFonts", true)
        fixed("browserSettings.zoomFullPage", true)
        fixed("browserSettings.zoomSiteSpecific", true)
        fixed("browserSettings.tlsMinimumVersion", "TLSv1.2")
        fixed("browserSettings.tlsMaximumVersion", "TLSv1.3")
        register("browserSettings.verticalTabs", get: { self.app.tabs.layout == .vertical }) {
            self.app.tabs.layout = try Self.bool($0) ? .vertical : .horizontal
        }
    }

    // MARK: chrome.proxy

    /// The proxy an extension set, as Chrome's `ProxyConfig`; nil means none (the system's).
    private var proxyConfig: [String: Any]? {
        saved.values["proxy.settings"].flatMap(Self.decode) as? [String: Any]
    }

    private func registerProxy() {
        // Chrome's ProxyConfig ({mode, rules, pacScript}) or Firefox's ({proxyType, http, ssl, socks, autoConfigUrl, …}).
        register("proxy.settings", get: { self.proxyConfig ?? ["mode": "system", "proxyType": "system"] }) { value in
            guard let config = value as? [String: Any], config["mode"] is String || config["proxyType"] is String else {
                throw Failure("A proxy config with a mode is required.")
            }
            let plan = try ExtensionProxyPlan.make(config)
            self.saved.values["proxy.settings"] = plan.isSystem ? nil : Self.encode(config)
            self.save()
            MainActor.assumeIsolated { plan.start { self.applyProxy(to: DataStores.allIncludingIncognito) } }
        }
        if let existing = proxyConfig, let plan = try? ExtensionProxyPlan.make(existing), !plan.isSystem {
            MainActor.assumeIsolated { plan.start {} }
        }
    }

    static let proxyRegularOnlyKey = "proxy.settings.regularOnly"

    /// Whether the extension-set proxy applies in Incognito: only when the extension that set it is
    /// allowed there, as in Chrome, and didn't set it for normal windows only.
    var proxyReachesIncognito: Bool {
        guard let controller = saved.controllers["proxy.settings"], saved.values[Self.proxyRegularOnlyKey] == nil else { return false }
        return ExtensionManager.shared.isAllowedInIncognito(controller)
    }

    /// Puts the extension-set proxy (or none) on website data stores; new ones get it as their
    /// first web view is configured. Incognito stores get only what extensions allowed in
    /// Incognito set up: the proxy itself, and their own `proxy.onRequest` listeners.
    func applyProxy(to stores: [WKWebsiteDataStore]) {
        var regular: [nw_proxy_config_t]?
        var incognito: [nw_proxy_config_t]?
        for store in stores {
            let configurations: [nw_proxy_config_t]
            if store.isPersistent {
                if regular == nil { regular = proxyConfigurations(isPrivate: false) }
                configurations = regular ?? []
            } else {
                if incognito == nil { incognito = proxyConfigurations(isPrivate: true) }
                configurations = incognito ?? []
            }
            if configurations.isEmpty, (store.__proxyConfigurations ?? []).isEmpty { continue }
            store.__proxyConfigurations = configurations
        }
    }

    private func proxyConfigurations(isPrivate: Bool) -> [nw_proxy_config_t] {
        let relay = ExtensionProxyRelay.shared
        let reaches = !isPrivate || proxyReachesIncognito
        if isPrivate {
            let allowed = Set(ExtensionManager.shared.records.filter { $0.allowIncognito == true }.map(\.id))
            relay.setIncognitoAccess(mode: reaches, extensionIDs: allowed)
        }
        if let relayConfig = relay.proxyConfiguration(isPrivate: isPrivate) {
            return [relayConfig]
        }
        if reaches, let config = proxyConfig, case .native(let list) = (try? ExtensionProxyPlan.make(config)) {
            return list
        }
        return []
    }

    /// An extension's Incognito access changed: Incognito windows' proxy follows.
    func incognitoAccessChanged() {
        guard hasProxy else { return }
        applyProxy(to: DataStores.incognito)
    }

    /// Whether an extension has set a proxy or `proxy.onRequest` listener (so the common case does nothing per web view).
    var hasProxy: Bool { saved.values["proxy.settings"] != nil || ExtensionProxyRelay.shared.needsRelay }

    // MARK: Fonts (chrome.fontSettings)

    static let genericFamilies = ["standard", "sansserif", "serif", "fixed", "cursive", "fantasy", "math"]
    /// The WebKit preference behind each generic family (private, read and set by key-value
    /// coding from the underscored accessors). Only the standard family has one in the WebKit
    /// this was written against; the others report WebKit's macOS default and can't be changed,
    /// unless a later WebKit adds their accessors.
    private static let fontKeys: [String: String] = [
        "standard": "standardFontFamily", "sansserif": "sansSerifFontFamily", "serif": "serifFontFamily",
        "fixed": "fixedFontFamily", "cursive": "cursiveFontFamily", "fantasy": "fantasyFontFamily",
    ]
    private static let defaultFamilies: [String: String] = [
        "standard": "Times", "serif": "Times", "sansserif": "Helvetica", "fixed": "Courier",
        "cursive": "Apple Chancery", "fantasy": "Papyrus", "math": "STIX Two Math",
    ]

    private static func canSet(_ key: String) -> Bool {
        webKitDefaults.responds(to: NSSelectorFromString("_set" + key.prefix(1).uppercased() + key.dropFirst() + ":"))
    }

    private static let webKitDefaults = WKPreferences()

    private static func defaultValue(forKey key: String) -> Any? {
        guard webKitDefaults.responds(to: NSSelectorFromString("_" + key)) else { return nil }
        return webKitDefaults.value(forKey: key)
    }

    private func registerFonts() {
        for family in Self.genericFamilies {
            let path = "fontSettings.font." + family
            let fallback = Self.defaultFamilies[family] ?? ""
            guard let key = Self.fontKeys[family], Self.canSet(key) else { fixed(path, fallback); continue }
            register(path, get: {
                self.saved.values[path].flatMap(Self.decode) as? String ?? Self.defaultValue(forKey: key) as? String ?? fallback
            }) { value in
                guard let name = value as? String else { throw Failure("fontId must be a string.") }
                self.saved.values[path] = name.isEmpty ? nil : Self.encode(name)
                self.save()
                self.applyFontsToOpenPages()
            }
        }
        for (name, key, fallback) in [("defaultFontSize", "defaultFontSize", 16), ("defaultFixedFontSize", "defaultFixedPitchFontSize", 13)] {
            let path = "fontSettings." + name
            guard Self.canSet(key) else { fixed(path, fallback); continue }
            register(path, get: {
                self.saved.values[path].flatMap(Self.decode) as? Int ?? (Self.defaultValue(forKey: key) as? NSNumber)?.intValue ?? fallback
            }) { value in
                guard let size = value as? Int, (6...72).contains(size) else { throw Failure("pixelSize must be between 6 and 72.") }
                self.saved.values[path] = Self.encode(size)
                self.save()
                self.applyFontsToOpenPages()
            }
        }
        register("fontSettings.minimumFontSize", get: { Int(self.app.advanced.minimumFontSize) }) { value in
            guard let size = value as? Int, (0...24).contains(size) else { throw Failure("pixelSize must be between 0 and 24.") }
            self.app.advanced.minimumFontSize = Double(size)
        }
    }

    /// The families pages can use: the system's (pages don't get fonts the user installed).
    func fontList() -> [[String: Any]] {
        let collection = CTFontCollectionCreateFromAvailableFonts(nil)
        let descriptors = CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor] ?? []
        var families = Set<String>()
        for descriptor in descriptors {
            guard let url = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute) as? URL,
                  url.path.hasPrefix("/System/"),
                  let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String,
                  !family.hasPrefix(".") else { continue }
            families.insert(family)
        }
        return families.sorted().map { ["fontId": $0, "displayName": $0] }
    }

    /// The font choices extensions made, on a web view's preferences.
    func applyFonts(to preferences: WKPreferences) {
        for (family, key) in Self.fontKeys {
            guard let name = saved.values["fontSettings.font." + family].flatMap(Self.decode) as? String,
                  preferences.responds(to: NSSelectorFromString("_set" + key.prefix(1).uppercased() + key.dropFirst() + ":")) else { continue }
            preferences.setValue(name, forKey: key)
        }
        for (path, key) in [("fontSettings.defaultFontSize", "defaultFontSize"), ("fontSettings.defaultFixedFontSize", "defaultFixedPitchFontSize")] {
            guard let size = saved.values[path].flatMap(Self.decode) as? Int,
                  preferences.responds(to: NSSelectorFromString("_set" + key.prefix(1).uppercased() + key.dropFirst() + ":")) else { continue }
            preferences.setValue(size, forKey: key)
        }
    }

    /// Whether any font choice is in effect (so the common case touches no private API).
    var hasFontChoices: Bool { saved.values.keys.contains { $0.hasPrefix("fontSettings.") } }

    private func applyFontsToOpenPages() {
        for state in [BrowserState.shared] {
            for tab in state.allTabs { if let view = tab.webView { applyFonts(to: view.configuration.preferences) } }
        }
    }
}

/// What the shared proxy code asks of the app (`shared/HostContract.swift`).
@MainActor
enum ExtensionProxyHost {
    static func apply() { ExtensionSettings.shared.applyProxy(to: DataStores.allIncludingIncognito) }
}
