import WebKit

/// The Pointer Lock API (`element.requestPointerLock()`), which games like Shell Shockers and
/// Eaglercraft use to steer with the mouse. WebKit asks the browser through a private UI-delegate
/// call and refuses every request when nobody answers, so these pages never got the mouse.
/// Like Safari and Chrome, Tuff allows it without asking: WebKit already refuses a page that
/// isn't in the focused view of the active window, and Esc always gives the cursor back.
enum PointerLock {
    /// The web view holding the pointer right now, so Esc goes to it before Tuff's own uses.
    static weak var lockedWebView: WKWebView?
}

extension Tab {
    @objc(_webViewDidRequestPointerLock:completionHandler:)
    func webViewDidRequestPointerLock(_ webView: WKWebView, completionHandler: @escaping (Bool) -> Void) {
        guard let window = webView.window, window.isKeyWindow, NSApp.isActive else {
            completionHandler(false)
            return
        }
        PointerLock.lockedWebView = webView
        completionHandler(true)
        browser?.show(Toast(symbol: "cursorarrow", text: "Press Esc to show your cursor", duration: 3))
    }

    @objc(_webViewDidLosePointerLock:)
    func webViewDidLosePointerLock(_ webView: WKWebView) {
        if PointerLock.lockedWebView === webView { PointerLock.lockedWebView = nil }
    }
}
