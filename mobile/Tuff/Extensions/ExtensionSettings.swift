import UIKit

/// Browser settings as extensions see them (`chrome.privacy`, `chrome.proxy.settings`, Firefox's `browserSettings` and
/// `fontSettings`). They can be read, not changed: each says it's not controllable, as Chrome does for one a policy has set.
@MainActor
enum ExtensionSettings {
    static func get(_ path: String) throws -> [String: Any] {
        guard let value = value(of: path) else { throw ExtensionAPISupport.APIError("Unknown setting: \(path).") }
        return ["value": value, "levelOfControl": "not_controllable"]
    }

    static func change(_ path: String) throws {
        _ = try get(path)
        throw ExtensionAPISupport.APIError("\(path) can’t be changed in Tuff.")
    }

    private static func value(of path: String) -> Any? {
        let settings = AppSettings.shared
        return switch path {
        case "privacy.services.searchSuggestEnabled": settings.searchSuggestions
        case "privacy.services.passwordSavingEnabled": settings.fillPasswords
        case "privacy.services.autofillEnabled", "privacy.services.autofillAddressEnabled", "privacy.services.autofillCreditCardEnabled":
            settings.fillForms
        case "privacy.websites.trackingProtectionMode": settings.blockTrackers ? "always" : "never"
        case "privacy.network.httpsOnlyMode": settings.httpsOnly ? "always" : "never"
        default: fixed[path] ?? (path.hasPrefix("fontSettings.font.") ? font(path) : nil)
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
        "proxy.settings": ["mode": "system", "proxyType": "system"],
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
