import UIKit
import WebKit

/// Browser settings as extensions see them (`chrome.privacy`, `chrome.proxy.settings`, Firefox's `browserSettings` and
/// `fontSettings`). Those that are one of Tuff's own (a password manager turns off Tuff's), and the proxy, can be changed, by one
/// extension at a time; `clear`, or the extension going, puts back what was there. The others say they're not controllable,
/// as Chrome does for one a policy has set.
@MainActor
final class ExtensionSettings {
    static let shared = ExtensionSettings()

    private struct Saved: Codable {
        /// Setting -> who changed it, and what was there before, as JSON.
        var controllers: [String: String] = [:]
        var originals: [String: String] = [:]
        /// The proxy config an extension set (Chrome's or Firefox's shape), as JSON.
        var proxy: String?
    }

    private var saved: Saved
    private let file = Paths.appSupport.appendingPathComponent("extension-settings.json")

    private init() {
        saved = DataFile.load(Saved.self, from: file).value ?? Saved()
        if let proxyConfig, let plan = try? ExtensionProxyPlan.make(proxyConfig) { plan.start {} }
    }

    private func save() { try? JSONEncoder().encode(saved).write(to: file, options: .atomic) }

    func get(_ path: String, extensionID: String) throws -> [String: Any] {
        guard let value = value(of: path) else { throw ExtensionAPISupport.APIError("Unknown setting: \(path).") }
        return ["value": value, "levelOfControl": levelOfControl(path, extensionID: extensionID)]
    }

    private func levelOfControl(_ path: String, extensionID: String) -> String {
        guard Self.switches[path] != nil || path == "proxy.settings" else { return "not_controllable" }
        guard let controller = saved.controllers[path] else { return "controllable_by_this_extension" }
        return controller == extensionID ? "controlled_by_this_extension" : "controlled_by_other_extensions"
    }

    /// Incognito tabs have no extensions, so there's nothing to set for them.
    func set(_ path: String, to value: Any, scope: String?, extensionID: String) throws {
        guard let before = self.value(of: path) else { throw ExtensionAPISupport.APIError("Unknown setting: \(path).") }
        guard ["regular", "regular_only", nil].contains(scope) else {
            throw ExtensionAPISupport.APIError("You do not have permission to access incognito preferences.")
        }
        switch levelOfControl(path, extensionID: extensionID) {
        case "not_controllable": throw ExtensionAPISupport.APIError("\(path) can’t be changed in Tuff.")
        case "controlled_by_other_extensions": throw ExtensionAPISupport.APIError("\(path) is controlled by another extension.")
        default: break
        }
        try apply(value, to: path)
        if saved.controllers[path] == nil {
            saved.controllers[path] = extensionID
            saved.originals[path] = Self.encode(before)
        }
        save()
        changed(path)
    }

    func clear(_ path: String, extensionID: String) {
        guard saved.controllers[path] == extensionID else { return }
        saved.controllers[path] = nil
        if let original = saved.originals.removeValue(forKey: path).flatMap(Self.decode) { try? apply(original, to: path) }
        save()
        changed(path)
    }

    /// The extension was removed or turned off.
    func extensionRemoved(_ id: String) {
        for (path, controller) in saved.controllers where controller == id { clear(path, extensionID: id) }
    }

    private func apply(_ value: Any, to path: String) throws {
        if let change = Self.switches[path] {
            guard let on = value as? Bool else { throw ExtensionAPISupport.APIError("The value must be a boolean.") }
            change(AppSettings.shared, on)
            return
        }
        guard let config = value as? [String: Any], config["mode"] is String || config["proxyType"] is String else {
            throw ExtensionAPISupport.APIError("A proxy config with a mode is required.")
        }
        let plan = try ExtensionProxyPlan.make(config)
        saved.proxy = plan.isSystem ? nil : Self.encode(config)
        plan.start { ExtensionProxyHost.apply() }
    }

    /// Tells the extensions that listen, each with its own level of control.
    private func changed(_ path: String) {
        guard let value = value(of: path) else { return }
        for id in ExtensionManager.shared.contexts.keys {
            ExtensionEventPush.shared.emit("settings.onChange." + path,
                                           args: [["value": value, "levelOfControl": levelOfControl(path, extensionID: id)]], to: id)
        }
    }

    private static func encode(_ value: Any) -> String? {
        (try? JSONSerialization.data(withJSONObject: ["v": value])).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func decode(_ text: String) -> Any? {
        ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])?["v"]
    }

    /// Those that are switches of Tuff's.
    private static let switches: [String: (AppSettings, Bool) -> Void] = [
        "privacy.services.searchSuggestEnabled": { $0.searchSuggestions = $1 },
        "privacy.services.passwordSavingEnabled": { $0.fillPasswords = $1 },
        "privacy.services.autofillEnabled": { $0.fillForms = $1 },
        "privacy.services.autofillAddressEnabled": { $0.fillForms = $1 },
        "privacy.services.autofillCreditCardEnabled": { $0.fillForms = $1 },
    ]

    // MARK: The proxy

    private var proxyConfig: [String: Any]? { saved.proxy.flatMap(Self.decode) as? [String: Any] }

    private var hasProxy: Bool { saved.proxy != nil || ExtensionProxyRelay.shared.needsRelay }

    /// A store about to be used. It keeps no proxy between launches.
    func prepare(_ store: WKWebsiteDataStore) {
        if hasProxy, store.isPersistent { applyProxy(to: [store]) }
    }

    func applyProxy(to stores: [WKWebsiteDataStore]) {
        var configurations: [nw_proxy_config_t] = []
        if let relay = ExtensionProxyRelay.shared.proxyConfiguration() {
            configurations = [relay]
        } else if let proxyConfig, case .native(let list) = try? ExtensionProxyPlan.make(proxyConfig) {
            configurations = list
        }
        for store in stores where !configurations.isEmpty || !(store.__proxyConfigurations ?? []).isEmpty {
            store.__proxyConfigurations = configurations
        }
    }

    /// iOS takes away the relay's port while Tuff isn't in use.
    func enteringForeground() {
        guard ExtensionProxyRelay.shared.needsRelay else { return }
        ExtensionProxyRelay.shared.checkListening { ExtensionProxyHost.apply() }
    }

    // MARK: Reading them

    private func value(of path: String) -> Any? {
        let settings = AppSettings.shared
        return switch path {
        case "proxy.settings": proxyConfig ?? ["mode": "system", "proxyType": "system"]
        case "privacy.services.searchSuggestEnabled": settings.searchSuggestions
        case "privacy.services.passwordSavingEnabled": settings.fillPasswords
        case "privacy.services.autofillEnabled", "privacy.services.autofillAddressEnabled", "privacy.services.autofillCreditCardEnabled":
            settings.fillForms
        case "privacy.websites.trackingProtectionMode": settings.blockTrackers ? "always" : "never"
        case "privacy.network.httpsOnlyMode": settings.httpsOnly ? "always" : "never"
        default: Self.fixed[path] ?? (path.hasPrefix("fontSettings.font.") ? Self.font(path) : nil)
        }
    }

    /// `fontSettings.font.<family>`: what WebKit uses for each kind of font.
    private static func font(_ path: String) -> String {
        switch path.split(separator: ".").last {
        case "sansserif": "Helvetica"
        case "fixed": "Courier"
        case "cursive": "Snell Roundhand"
        case "fantasy": "Papyrus"
        default: "Times New Roman"
        }
    }

    /// What WebKit does, and nothing here changes.
    private static let fixed: [String: Any] = [
        "privacy.services.safeBrowsingEnabled": true,
        "privacy.services.alternateErrorPagesEnabled": false,
        "privacy.services.safeBrowsingExtendedReportingEnabled": false,
        "privacy.services.spellingServiceEnabled": false,
        "privacy.services.translationServiceEnabled": false,
        "privacy.network.networkPredictionEnabled": true,
        "privacy.network.webRTCIPHandlingPolicy": "default",
        "privacy.network.peerConnectionEnabled": true,
        "privacy.network.globalPrivacyControl": false,
        "privacy.websites.thirdPartyCookiesAllowed": false,
        "privacy.websites.hyperlinkAuditingEnabled": true,
        "privacy.websites.referrersEnabled": true,
        "privacy.websites.doNotTrackEnabled": false,
        "privacy.websites.protectedContentEnabled": true,
        "privacy.websites.topicsEnabled": false,
        "privacy.websites.fledgeEnabled": false,
        "privacy.websites.adMeasurementEnabled": false,
        "privacy.websites.relatedWebsiteSetsEnabled": false,
        "privacy.websites.cookieConfig": ["behavior": "reject_trackers", "nonPersistentCookies": false] as [String: Any],
        "privacy.websites.firstPartyIsolate": false,
        "privacy.websites.resistFingerprinting": false,
        "browserSettings.allowPopupsForUserEvents": true,
        "browserSettings.cacheEnabled": true,
        "browserSettings.closeTabsByDoubleClick": false,
        "browserSettings.contextMenuShowEvent": "mousedown",
        "browserSettings.ftpProtocolEnabled": false,
        "browserSettings.homepageOverride": "about:blank",
        "browserSettings.imageAnimationBehavior": "normal",
        "browserSettings.newTabPageOverride": "about:newtab",
        "browserSettings.newTabPosition": "atEnd",
        "browserSettings.openBookmarksInNewTabs": false,
        "browserSettings.openSearchResultsInNewTabs": false,
        "browserSettings.openUrlbarResultsInNewTabs": false,
        "browserSettings.webNotificationsDisabled": true,
        "browserSettings.overrideDocumentColors": "never",
        "browserSettings.overrideContentColorScheme": "auto",
        "browserSettings.useDocumentFonts": true,
        "browserSettings.verticalTabs": false,
        "browserSettings.zoomFullPage": true,
        "browserSettings.zoomSiteSpecific": true,
        "browserSettings.tlsMinimumVersion": "TLSv1.2",
        "browserSettings.tlsMaximumVersion": "TLSv1.3",
        "fontSettings.defaultFontSize": 16,
        "fontSettings.defaultFixedFontSize": 13,
        "fontSettings.minimumFontSize": 0,
    ]

    static func fontList() -> [[String: Any]] {
        UIFont.familyNames.sorted().map { ["fontId": $0, "displayName": $0] }
    }
}

/// What the shared proxy code asks of the app (`shared/HostContract.swift`).
@MainActor
enum ExtensionProxyHost {
    static func apply() {
        guard let browser = ExtensionManager.shared.browser else { return }
        ExtensionSettings.shared.applyProxy(to: browser.profiles.map { browser.dataStore(profile: $0.id) })
    }
}

/// `webRequest.onAuthRequired` with an answer: a server or proxy asks for a password, and an extension may know it
/// (the ones that set a proxy do).
@MainActor
final class ExtensionPasswordRequests {
    static let shared = ExtensionPasswordRequests()

    enum Answer { case cancel, credential(URLCredential) }

    private var listeners: [String: [String]] = [:]
    private var waiting: [Int: (id: String, done: ([String: Any]?) -> Void)] = [:]
    private var last = 0

    func register(_ id: String, urls: [String]) { listeners[id] = urls }

    func extensionUnloaded(_ id: String) {
        listeners[id] = nil
        for (request, entry) in waiting where entry.id == id { reply(request, nil, from: id) }
    }

    func reply(_ request: Int, _ response: [String: Any]?, from id: String) {
        guard waiting[request]?.id == id else { return }
        waiting.removeValue(forKey: request)?.done(response)
    }

    /// Nil when no extension has one.
    func answer(_ challenge: URLAuthenticationChallenge, for page: URL?, in tab: WebTab) async -> Answer? {
        guard !listeners.isEmpty, !tab.isPrivate else { return nil }
        let space = challenge.protectionSpace, proxy = space.isProxy()
        let server = URL(string: "\(space.protocol ?? "https")://\(space.host)\([80, 443].contains(space.port) ? "" : ":\(space.port)")/")
        guard let url = proxy ? page : server else { return nil }
        for (id, urls) in listeners {
            guard ExtensionProxyRelay.matchesAnyPattern(url.absoluteString, patterns: urls),
                  let context = ExtensionManager.shared.contexts[id], context.hasAccess(to: url, in: tab.extensionTab) else { continue }
            last += 1
            let request = last
            let details: [String: Any] = [
                "requestId": "tuff-auth-\(request)", "url": url.absoluteString, "method": "GET", "type": "main_frame", "frameId": 0, "parentFrameId": -1,
                "timeStamp": Date().timeIntervalSince1970 * 1000, "challenger": ["host": space.host, "port": space.port] as [String: Any], "isProxy": proxy,
                "scheme": space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest ? "digest" : "basic", "realm": space.realm ?? "",
                "statusCode": proxy ? 407 : 401, "statusLine": proxy ? "HTTP/1.1 407 Proxy Authentication Required" : "HTTP/1.1 401 Unauthorized",
            ]
            let response = await withCheckedContinuation { continuation in
                waiting[request] = (id, { continuation.resume(returning: $0) })
                var extra: [String: Any] = ["authRequest": request]
                if let index = ExtensionManager.shared.window.tabs.firstIndex(where: { $0 === tab }) { extra["tabs"] = ["tabId": index] }
                ExtensionEventPush.shared.emit("webRequest.__blockingAuthRequired", args: [details], extra: extra, to: id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.reply(request, nil, from: id) }
            }
            if response?["cancel"] as? Bool == true { return .cancel }
            if let known = response?["authCredentials"] as? [String: Any], let user = known["username"] as? String, let password = known["password"] as? String {
                return .credential(URLCredential(user: user, password: password, persistence: .forSession))
            }
        }
        return nil
    }
}

/// `chrome.idle` and `chrome.power`. iOS says only whether Tuff is in use, so that's what idle means here.
@MainActor
final class ExtensionPresence {
    static let shared = ExtensionPresence()

    private var awake: Set<String> = []
    private var state = "active"
    private var watching = false

    func queryState() -> String { UIApplication.shared.applicationState == .active ? "active" : "idle" }

    func startMonitoring() {
        guard !watching else { return }
        watching = true
        state = queryState()
        for (name, now) in [(UIApplication.didBecomeActiveNotification, "active"), (UIApplication.didEnterBackgroundNotification, "idle")] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard Self.shared.state != now else { return }
                    Self.shared.state = now
                    ExtensionEventPush.shared.emit("idle.onStateChanged", args: [now])
                }
            }
        }
    }

    func keepAwake(_ on: Bool, extensionID: String) {
        guard on != awake.contains(extensionID) else { return }
        if on { awake.insert(extensionID) } else { awake.remove(extensionID) }
        UIApplication.shared.isIdleTimerDisabled = !awake.isEmpty
    }
}
