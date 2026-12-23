import Foundation
import WebKit

/// The desktop app's side of HTTPS for every site (shared/TuffKit/Web/HTTPSUpgrade.swift).
extension HTTPSUpgrade {
    static func policy(for url: URL, incognito: Bool) -> WKWebpagePreferences.UpgradeToHTTPSPolicy {
        let privacy = AppSettings.shared.privacy
        return policy(for: url, incognito: incognito, upgrades: privacy.upgradeToHTTPS, only: privacy.httpsOnly)
    }

    /// The page shown in place of an http site that has no secure version, with a "Continue to
    /// Site" button that talks to `HTTPSWarningHandler`.
    static func warningPage(for url: URL) -> String {
        let host = url.host(percentEncoded: false) ?? url.absoluteString
        return WebEngine.statusPage(
            title: "Not a secure connection",
            heading: "\(host) doesn’t support a secure connection",
            message: "Tuff tried to open it over HTTPS and couldn’t. If you continue, anyone on your network could see or change what you send to it, such as passwords or card numbers.",
            detail: url.absoluteString,
            icon: .shield,
            tone: .warning,
            buttons: [
                .init(label: "Go Back", primary: true, key: "↩", action: "history.length > 1 ? history.back() : location.replace('about:blank')"),
                .init(label: "Continue to Site", primary: false, key: nil, action: "tuffHTTPS()"),
            ],
            script: """
            function tuffHTTPS() {
              const h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(HTTPSWarningHandler.name);
              if (h) h.postMessage('proceed');
            }
            """
        )
    }
}

/// The warning page's "Continue to Site". A message only counts from the main frame of a tab
/// showing the warning for that very site (`Tab.httpsWarningURL`), so no other page can use it.
final class HTTPSWarningHandler: NSObject, WKScriptMessageHandler {
    static let name = "tuffHTTPS"
    static let shared = HTTPSWarningHandler()

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let tab = (message.webView as? TuffWebView)?.tab, let url = tab.httpsWarningURL,
              let host = url.host(percentEncoded: false), message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.host.lowercased() == host.lowercased(),
              message.body as? String == "proceed" else { return }
        HTTPSUpgrade.allowHTTP(host: host, incognito: tab.browser?.isPrivate ?? false)
        tab.httpsWarningURL = nil
        tab.load(url)
    }
}
