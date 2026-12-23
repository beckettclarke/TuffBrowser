import WebKit

extension ExtensionManager {
    /// A configuration for a hidden, never-throttled extension page (socket relay, event relay,
    /// offscreen document). A copied `WKWebViewConfiguration` still shares its `WKPreferences`
    /// with the original, so setting the scheduling policy on it would also stop WebKit from
    /// throttling every other page of the extension (its popups, side panel, options tab).
    /// The relay gets preferences of its own instead.
    static func hiddenPageConfiguration(_ base: WKWebViewConfiguration) -> WKWebViewConfiguration {
        let configuration = extensionPageConfiguration(base)
        let shared = configuration.preferences
        let own: WKPreferences
        if shared.responds(to: #selector(NSCopying.copy(with:))), let copy = shared.copy() as? WKPreferences, copy !== shared {
            own = copy
        } else {
            own = WKPreferences()
            own.javaScriptCanOpenWindowsAutomatically = shared.javaScriptCanOpenWindowsAutomatically
            own.isFraudulentWebsiteWarningEnabled = shared.isFraudulentWebsiteWarningEnabled
        }
        own.inactiveSchedulingPolicy = .none
        configuration.preferences = own
        return configuration
    }
}

/// An off-screen web view showing an extension's socket relay page. It never sleeps, and comes
/// back if its web content process dies, since the extension's open sockets live in it.
final class SocketRelay: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private let url: URL

    init(configuration: WKWebViewConfiguration?, url: URL) {
        self.url = url
        super.init()
        guard let configuration = configuration.map(ExtensionManager.hiddenPageConfiguration) else { return }
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
        view.navigationDelegate = self
        webView = view
        ExtensionManager.keepAwake(view)
        view.load(URLRequest(url: url))
    }

    func stop() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.load(URLRequest(url: url))
    }
}
