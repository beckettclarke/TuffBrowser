import WebKit

/// The desktop app's side of the blocker (shared/HostContract.swift): its settings, and how its page scripts are made.
enum ContentBlockerHost {
    static var blocksAds: Bool { AppSettings.shared.privacy.blockAds }
    /// Ads and trackers are one switch here.
    static let separatesTrackers = false
    static var blocksTrackers: Bool { blocksAds }
    static var hidesCookieBanners: Bool { AppSettings.shared.mods.hideCookieBanners }
    static var allowedSites: [String] { AppSettings.shared.privacy.adBlockAllowlist }
    static var regionalLists: [String] { AppSettings.shared.privacy.regionalFilterLists }
    static var scriptWorld: WKContentWorld { WebEngine.scriptWorld }

    static func makeScript(_ source: String, in world: WKContentWorld) -> WKUserScript {
        ExtensionContentScripts.makeScript(
            source: source, time: .atDocumentStart, mainFrameOnly: false,
            include: ["http://*/*", "https://*/*"], exclude: [], world: world
        )
    }

    static func trace(_ message: String) { ExtensionManager.shared.trace(message) }
}

extension ContentBlocker {
    /// Flips blocking for `host` (and its subdomains) and reloads the tab showing it.
    func toggleAllowed(host: String, reloading tab: Tab?) {
        let host = host.lowercased().replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        var list = AppSettings.shared.privacy.adBlockAllowlist
        if isAllowed(host: host) {
            list.removeAll { host == $0 || host.hasSuffix("." + $0) }
        } else {
            list.append(host)
        }
        AppSettings.shared.privacy.adBlockAllowlist = list.sorted()
        if let view = tab?.webView, let url = view.url {
            prepare(view.configuration.userContentController, for: url)
            view.reload()
        }
    }
}
