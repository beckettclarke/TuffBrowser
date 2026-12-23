import WebKit

/// Native `chrome.offscreen` (Manifest V3): a hidden page of the extension that stays alive so the
/// service worker can use DOM / audio / clipboard APIs it doesn't have itself. The page is a real
/// extension context (built from the extension's own configuration), so WebKit routes
/// `chrome.runtime` messages between it and the background worker — Tuff only hosts the view.
///
/// Chrome allows a single offscreen document per extension; it lives until `closeDocument` (or the
/// extension unloads). Modelled on the `SocketRelay` hidden page in `ExtensionManager`.
final class ExtensionOffscreen {
    static let shared = ExtensionOffscreen()

    private var documents: [String: OffscreenDocument] = [:]

    private func error(_ message: String) -> Error {
        NSError(domain: "Tuff.Offscreen", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func create(url: URL, context: WKWebExtensionContext, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        let id = context.uniqueIdentifier
        guard documents[id] == nil else {
            fail(error("Only one offscreen document may be open at a time. Close the existing one first."))
            return
        }
        // An offscreen document must be one of the extension's own pages.
        guard ExtensionManager.shared.context(forPage: url) === context else {
            fail(error("The offscreen document must be a page of this extension."))
            return
        }
        // Chrome resolves once the document has loaded, and extensions message it straight away
        // (SingleFile asks it for each saved page's blob URL), so the call waits for the load too.
        let document = OffscreenDocument(configuration: context.webViewConfiguration, url: url)
        documents[id] = document
        document.whenLoaded { [weak self, weak document] error in
            guard let error else { finish(nil); return }
            if let document, self?.documents[id] === document { self?.documents.removeValue(forKey: id)?.tearDown() }
            fail(error)
        }
    }

    /// The open offscreen document's address, if the extension has one.
    func url(id: String) -> URL? { documents[id]?.url }

    func has(id: String, finish: @escaping (Any?) -> Void) {
        finish(documents[id] != nil)
    }

    func close(id: String, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let document = documents.removeValue(forKey: id) else {
            fail(error("No offscreen document is open."))
            return
        }
        document.tearDown()
        finish(nil)
    }

    /// Called when the extension unloads, so its hidden page doesn't outlive it.
    func extensionUnloaded(_ id: String) {
        documents.removeValue(forKey: id)?.tearDown()
    }
}

/// The hidden web view showing an extension's offscreen document. Never added to a window; kept from
/// being throttled, and reloaded if its content process dies, so it stays available to the worker.
private final class OffscreenDocument: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    let url: URL
    private var loaded: ((Error?) -> Void)?
    private var outcome: Error??

    init(configuration: WKWebViewConfiguration?, url: URL) {
        self.url = url
        super.init()
        guard let configuration = configuration.map(ExtensionManager.hiddenPageConfiguration) else {
            outcome = .some(NSError(domain: "Tuff.Offscreen", code: 1, userInfo: [NSLocalizedDescriptionKey: "The offscreen document could not be created."]))
            return
        }
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
        view.navigationDelegate = self
        webView = view
        ExtensionManager.keepAwake(view)
        view.load(URLRequest(url: url))
    }

    /// Calls `done` once the first load has finished (nil) or failed (the error).
    func whenLoaded(_ done: @escaping (Error?) -> Void) {
        if let outcome { done(outcome); return }
        loaded = done
        // A page whose load never finishes mustn't keep the extension waiting forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.settle(nil) }
    }

    private func settle(_ error: Error?) {
        guard outcome == nil else { return }
        outcome = .some(error)
        let done = loaded
        loaded = nil
        done?(error)
    }

    func tearDown() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        settle(NSError(domain: "Tuff.Offscreen", code: 1, userInfo: [NSLocalizedDescriptionKey: "The offscreen document was closed."]))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        settle(nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        settle(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        settle(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.load(URLRequest(url: url))
    }
}