import AppKit
import WebKit

/// The page an extension signs in on (`ExtensionIdentity`), in a window of its own once it needs the user.
final class ExtensionSignIn: NSObject, NSWindowDelegate {
    let webView: WKWebView
    /// The user closed the window.
    var closed: (() -> Void)?
    private var window: NSWindow?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = BrowserState.shared.currentProfile.dataStore
        configuration.applicationNameForUserAgent = WebEngine.userAgentApplicationName
        // A silent flow's page is never in a window: keep its timers and script redirects running.
        configuration.preferences.inactiveSchedulingPolicy = .none
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 720), configuration: configuration)
        webView.customUserAgent = AppSettings.shared.advanced.resolvedUserAgent
        super.init()
    }

    func show() {
        guard window == nil else { return }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 720),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.title = "Sign in"
        window.contentView = webView
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window
    }

    func close() {
        closed = nil
        window?.delegate = nil   // so closing here doesn't come back through windowWillClose
        window?.close()
        window = nil
    }

    func windowWillClose(_ notification: Notification) { closed?() }
}
