import AppKit
import Observation
import SwiftUI
import WebKit

/// Reader mode: the page's article, pulled out of the clutter and shown in Tuff's own type.
///
/// 1. `ReaderScript.extract` runs in the page (in an isolated content world, so the page's own
///    scripts can't interfere) and finds the main article by scoring its paragraphs, much as
///    Safari's and Firefox's readers do. It hands back cleaned-up HTML plus the title, byline,
///    site name and date.
/// 2. A `Reader` shows that in a second web view of its own, laid over the page the way the PDF
///    viewer is. That web view runs no JavaScript and its content-security policy lets in
///    nothing but images, video and inline styles. The page underneath is left exactly as it
///    was, so leaving reader mode is instant and loses nothing.
/// 3. Any navigation in the page (a link, Back, a reload, a single-page app moving on) ends it.
@Observable
final class Reader: NSObject {
    let article: ReaderArticle
    /// The page the article came from (the reader web view's base URL).
    let url: URL
    @ObservationIgnored weak var tab: Tab?
    @ObservationIgnored let view: ReaderWebView
    let speech: ReaderSpeech

    init(article: ReaderArticle, url: URL, tab: Tab, dataStore: WKWebsiteDataStore) {
        self.article = article
        self.url = url
        self.tab = tab
        self.speech = ReaderSpeech(article: article)

        let config = WKWebViewConfiguration()
        // Same store as the page: images load with its cookies, and Incognito stays off disk.
        config.websiteDataStore = dataStore
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.isElementFullscreenEnabled = false
        if config.preferences.responds(to: NSSelectorFromString("_setShouldAllowUserInstalledFonts:")) {
            config.preferences.setValue(false, forKey: "shouldAllowUserInstalledFonts")
        }
        if config.preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) {
            config.preferences.setValue(AppSettings.shared.advanced.webInspector, forKey: "developerExtrasEnabled")
        }
        view = ReaderWebView(frame: .zero, configuration: config)
        super.init()
        view.reader = self
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsMagnification = false
        view.allowsBackForwardNavigationGestures = false
        view.loadHTMLString(ReaderPage.html(for: article, prefs: ReaderSettings.shared.prefs), baseURL: url)
    }

    /// Puts a change of theme, font or size into the page without reloading it.
    func apply(_ prefs: ReaderPreferences) {
        let js = """
        (() => { const r = document.documentElement;
          r.dataset.theme = '\(prefs.theme.rawValue)'; r.dataset.font = '\(prefs.font.rawValue)';
          r.style.setProperty('--size', '\(prefs.size)px'); })()
        """
        view.evaluateJavaScript(js, completionHandler: nil)
    }

    func close() {
        speech.stop()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.reader = nil
        view.stopLoading()
        view.removeFromSuperview()
    }
}

extension Reader: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard action.navigationType == .linkActivated, let target = action.request.url else {
            // The article itself (`loadHTMLString`); with scripts off nothing else navigates.
            decisionHandler(action.targetFrame?.isMainFrame == true ? .allow : .cancel)
            return
        }
        // A footnote or a heading further down the article.
        if target.fragment != nil, Self.withoutFragment(target) == Self.withoutFragment(url) {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        // Articles are websites' pages: their links to Tuff's pages, files and other schemes go nowhere.
        guard ViewerLinks.opensInTab(target), let tab, let browser = tab.browser else { return }
        if action.modifierFlags.contains(.command) || action.buttonNumber == 4 {
            let foreground = AppSettings.shared.tabs.foregroundLinks != action.modifierFlags.contains(.shift)
            browser.newTab(url: target, select: foreground, after: tab)
        } else {
            tab.closeReader()
            tab.load(target)
        }
    }

    private static func withoutFragment(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }
}

/// The reader's web view. Esc leaves reader mode.
final class ReaderWebView: WKWebView {
    weak var reader: Reader?
    /// Where the last right click (or Control-click) was, for Tuff's menu card.
    private var lastMenuClick: (location: NSPoint, time: TimeInterval)?

    var recentMenuClick: NSPoint? {
        lastMenuClick.flatMap { ProcessInfo.processInfo.systemUptime - $0.time < 5 ? $0.location : nil }
    }

    override func rightMouseDown(with event: NSEvent) {
        lastMenuClick = (event.locationInWindow, event.timestamp)
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { lastMenuClick = (event.locationInWindow, event.timestamp) }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
           let tab = reader?.tab {
            tab.closeReader()
            return
        }
        super.keyDown(with: event)
    }
}

extension Reader: WKUIDelegate {
    /// "Open Link in New Tab" / "Open Image in New Tab" from the right-click menu.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, ViewerLinks.opensInTab(url), let tab, let browser = tab.browser {
            browser.newTab(url: url, select: AppSettings.shared.tabs.foregroundLinks, after: tab)
        }
        return nil
    }

    /// The right-click menu: WebKit's, tidied for the article, in Tuff's card like a page's
    /// (or as is with Settings › General › "Native right-click menu" on).
    @objc(_webView:getContextMenuFromProposedMenu:forElement:userInfo:completionHandler:)
    func webView(
        _ webView: WKWebView, getContextMenuFromProposedMenu menu: NSMenu, forElement element: AnyObject?,
        userInfo: AnyObject?, completionHandler: @escaping (NSMenu?) -> Void
    ) {
        tidy(menu, element: element)
        guard !AppSettings.shared.behavior.nativeContextMenu, let state = tab?.browser, state.window === view.window,
              menu.items.contains(where: { !$0.isSeparatorItem && !$0.isHidden }) else {
            completionHandler(menu)
            return
        }
        menu.update()
        view.showContextCard(menu, click: view.recentMenuClick, state: state)
        completionHandler(nil)
    }

    /// Leaves out what doesn't apply to the article (reloading it, opening a link in place,
    /// downloads, which its web view has nowhere to put) and, on the article itself, offers
    /// leaving reader mode, printing and reading aloud.
    private func tidy(_ menu: NSMenu, element: AnyObject?) {
        let id = { (item: NSMenuItem) in (item.identifier?.rawValue ?? "").replacingOccurrences(of: "WKMenuItemIdentifier", with: "") }
        let onArticle = menu.items.contains { id($0) == "Reload" }
        let dropped: Set<String> = [
            "Reload", "Stop", "GoBack", "GoForward", "OpenLink", "OpenFrameInNewWindow",
            "DownloadLinkedFile", "DownloadImage", "DownloadMedia",
        ]
        menu.items.removeAll { dropped.contains(id($0)) }
        for item in menu.items {
            switch id(item) {
            case "OpenLinkInNewWindow": item.title = "Open Link in New Tab"
            case "OpenImageInNewWindow": item.title = "Open Image in New Tab"
            case "OpenMediaInNewWindow": item.title = "Open Video in New Tab"
            default: break
            }
        }
        if let imageURL = TuffWebView.imageURL(element), !imageURL.absoluteString.isEmpty,
           let anchor = menu.items.firstIndex(where: { id($0) == "CopyImage" })
               ?? menu.items.firstIndex(where: { id($0) == "OpenImageInNewWindow" }) {
            let copyAddress = NSMenuItem(title: "Copy Image Address", action: #selector(copyContextImageAddress(_:)), keyEquivalent: "")
            copyAddress.target = self
            copyAddress.representedObject = imageURL
            menu.insertItem(copyAddress, at: anchor + 1)
        }
        if onArticle {
            let items: [NSMenuItem] = [
                TuffMenuItem("Exit Reader Mode", symbol: "doc.plaintext.fill") { [weak self] in self?.tab?.closeReader() },
                TuffMenuItem("Print…", symbol: "printer") { AppDelegate.shared?.printPage(nil) },
                TuffMenuItem(
                    speech.isPaused ? "Resume Reading Aloud" : speech.isSpeaking ? "Pause Reading Aloud" : "Read Aloud",
                    symbol: speech.isSpeaking && !speech.isPaused ? "pause" : "speaker.wave.2"
                ) { [weak self] in self?.speech.togglePlayPause() },
                .separator(),
            ]
            for (offset, item) in items.enumerated() { menu.insertItem(item, at: offset) }
        }
        // No separator first, last or doubled where items went.
        var previousWasSeparator = true
        for item in menu.items {
            if item.isSeparatorItem, previousWasSeparator { menu.removeItem(item) } else { previousWasSeparator = item.isSeparatorItem }
        }
        if menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.numberOfItems - 1) }
    }

    @objc private func copyContextImageAddress(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        tab?.browser?.show(Toast(symbol: "link", text: "Copied image address"))
    }
}

// MARK: - Tab

extension Tab {
    /// The page is something reader mode can try (a web page or file, not a PDF or a Tuff page).
    var canUseReader: Bool {
        guard isAwake, webView != nil, pdf == nil, video == nil, !showingRenderedFile, !isExtensionPage, let scheme = url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https" || scheme == "file"
    }

    func toggleReader() {
        if reader != nil { closeReader() } else { openReader() }
    }

    func openReader() {
        guard reader == nil, canUseReader, let webView, let url = webView.url ?? url else { return }
        webView.callAsyncJavaScript(ReaderScript.extract, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            // Still on that page (a script tidying its address with replaceState doesn't count).
            guard let self, self.webView === webView, self.reader == nil,
                  let now = webView.url, Self.samePage(now, url) else { return }
            guard case .success(let value) = result, let article = ReaderArticle(value) else {
                self.browser?.show(Toast(symbol: "doc.plaintext", text: "Reader mode isn’t available for this page"))
                return
            }
            let reader = Reader(article: article, url: now, tab: self, dataStore: webView.configuration.websiteDataStore)
            withAnimation(Motion.quick) { self.reader = reader }
            self.browser?.tabDidChange(self, properties: .readerMode)
            self.browser?.focusWebView()
        }
    }

    /// Back to the page. `focus`: hand the keyboard back to it (not when the tab is going to sleep).
    func closeReader(focus: Bool = true) {
        guard let reader else { return }
        reader.close()
        withAnimation(Motion.quick) { self.reader = nil }
        browser?.tabDidChange(self, properties: .readerMode)
        if focus, browser?.selectedTab === self { browser?.focusWebView() }
    }
}
