import NaturalLanguage
import UIKit
import WebKit

/// A tab as extensions see it (`browser.tabs`). WebKit wants the same object for a tab every time: `WebTab.extensionTab`.
@MainActor
final class ExtensionTab: NSObject, WKWebExtensionTab {
    weak var tab: WebTab?
    /// The tab the extension says opened this one.
    private weak var parent: ExtensionTab?

    init(_ tab: WebTab) { self.tab = tab }

    private var browser: Browser? { tab?.browser }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let tab else { return nil }
        return tab.isPrivate ? ExtensionManager.shared.privateWindow : ExtensionManager.shared.window
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        guard let tab else { return 0 }
        return (tab.isPrivate ? ExtensionManager.shared.privateWindow : ExtensionManager.shared.window).tabs.firstIndex { $0 === tab } ?? 0
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? { tab?.loadedWebView }
    func title(for context: WKWebExtensionContext) -> String? { tab?.title }
    func url(for context: WKWebExtensionContext) -> URL? { tab?.url }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { tab?.isLoading != true }
    func size(for context: WKWebExtensionContext) -> CGSize { tab?.loadedWebView?.bounds.size ?? .zero }
    func isSelected(for context: WKWebExtensionContext) -> Bool { tab != nil && browser?.selectedTab === tab }
    func parentTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { parent }
    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool { true }

    func setParentTab(_ parentTab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        parent = parentTab as? ExtensionTab
        completionHandler(nil)
    }

    func isPinned(for context: WKWebExtensionContext) -> Bool { tab?.savedID != nil }

    func setPinned(_ pinned: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab, let browser, !tab.isPrivate {
            if pinned, tab.savedID == nil { browser.save(tab, in: browser.pinPlace(of: tab)) }
            if !pinned, let id = tab.savedID { browser.unsave(id) }
        }
        completionHandler(nil)
    }

    func zoomFactor(for context: WKWebExtensionContext) -> Double { Double(tab?.loadedWebView?.pageZoom ?? 1) }

    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        tab?.loadedWebView?.pageZoom = zoomFactor
        completionHandler(nil)
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab {
            tab.load(url)
            // Loads it now, whether it's looked at or not.
            _ = tab.webView
        }
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if fromOrigin { tab?.loadedWebView?.reloadFromOrigin() } else { tab?.loadedWebView?.reload() }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        tab?.loadedWebView?.goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        tab?.loadedWebView?.goForward()
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab, let browser {
            ExtensionManager.shared.closePopup()
            browser.showsSettings = false
            browser.showPage(tab)
        }
        completionHandler(nil)
    }

    func setSelected(_ selected: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        // One tab always shows, so there's nothing to do to take that away from it.
        if selected { activate(for: context, completionHandler: completionHandler) } else { completionHandler(nil) }
    }

    func duplicate(using configuration: WKWebExtension.TabConfiguration, for context: WKWebExtensionContext,
                   completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        guard let tab, let browser else { return completionHandler(nil, nil) }
        completionHandler(browser.duplicate(tab, showing: configuration.shouldBeActive).extensionTab, nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab { browser?.close(tab) }
        completionHandler(nil)
    }

    func detectWebpageLocale(for context: WKWebExtensionContext, completionHandler: @escaping (Locale?, (any Error)?) -> Void) {
        guard let view = tab?.loadedWebView else { return completionHandler(nil, nil) }
        Task {
            let script = "return { lang: document.documentElement.lang || '', text: (document.body?.innerText || '').slice(0, 4000) }"
            let page = (try? await view.callAsyncJavaScript(script, contentWorld: WebEngine.scriptWorld)) as? [String: String]
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(page?["text"] ?? "")
            let declared = page?["lang"].flatMap { $0.isEmpty ? nil : $0 }
            completionHandler((recognizer.dominantLanguage?.rawValue ?? declared).map(Locale.init(identifier:)), nil)
        }
    }

    func takeSnapshot(using configuration: WKSnapshotConfiguration, for context: WKWebExtensionContext,
                      completionHandler: @escaping (UIImage?, (any Error)?) -> Void) {
        guard let view = tab?.loadedWebView else { return completionHandler(nil, nil) }
        // WebKit asks for an empty rectangle and means all of the page, which is a null one.
        if configuration.rect == .zero { configuration.rect = .null }
        view.takeSnapshot(with: configuration) { completionHandler($0, $1) }
    }

    func isReaderModeActive(for context: WKWebExtensionContext) -> Bool { tab?.reader != nil }

    func setReaderModeActive(_ active: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab, active != (tab.reader != nil) { tab.toggleReader() }
        completionHandler(nil)
    }
}

/// Tuff's window as extensions see it (`browser.windows`): all its ordinary tabs are one window's, whichever space they're
/// in, and the private ones another's, for the extensions allowed in Incognito.
@MainActor
final class ExtensionWindow: NSObject, WKWebExtensionWindow {
    nonisolated let isPrivate: Bool

    nonisolated init(isPrivate: Bool) { self.isPrivate = isPrivate }

    private var browser: Browser? { ExtensionManager.shared.browser }

    /// A phone's own tabs and all spaces', in the order extensions count them in.
    var tabs: [WebTab] { (browser?.allTabs ?? []).filter { $0.isPrivate == isPrivate } }

    /// The one showing, or, while the others' window shows, the one last used.
    var activeTab: WebTab? {
        if let tab = browser?.selectedTab, tab.isPrivate == isPrivate { return tab }
        return tabs.max { $0.lastActive < $1.lastActive }
    }

    private func isVisible(to context: WKWebExtensionContext) -> Bool { !isPrivate || context.hasAccessToPrivateData }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] { isVisible(to: context) ? tabs.map(\.extensionTab) : [] }
    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { isVisible(to: context) ? activeTab?.extensionTab : nil }
    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }
    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState { .normal }
    func isPrivate(for context: WKWebExtensionContext) -> Bool { isPrivate }
    func screenFrame(for context: WKWebExtensionContext) -> CGRect { UIApplication.shared.mainWindow?.screen.bounds ?? .zero }
    func frame(for context: WKWebExtensionContext) -> CGRect { UIApplication.shared.mainWindow?.frame ?? .zero }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let tab = activeTab, browser?.selectedTab !== tab { browser?.showPage(tab) }
        completionHandler(nil)
    }
}
