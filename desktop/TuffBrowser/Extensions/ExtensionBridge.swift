import AppKit
import NaturalLanguage
import WebKit

// MARK: - Tabs as seen by extensions (browser.tabs.*)

extension Tab: WKWebExtensionTab {
    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        ExtensionManager.shared.windowAdapter(for: browser)
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        browser?.index(of: self) ?? 0
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? { webView }

    func title(for context: WKWebExtensionContext) -> String? { pageTitle }

    func isPinned(for context: WKWebExtensionContext) -> Bool {
        guard let section = browser?.section(of: self) else { return false }
        return section != .tabs
    }

    func setPinned(_ pinned: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser?.move(self, to: pinned ? .pinned : .tabs)
        completionHandler(nil)
    }

    func isPlayingAudio(for context: WKWebExtensionContext) -> Bool { isPlayingAudio }

    func isMuted(for context: WKWebExtensionContext) -> Bool { isMuted }

    func setMuted(_ muted: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        setMuted(muted)
        completionHandler(nil)
    }

    func size(for context: WKWebExtensionContext) -> CGSize { webView?.bounds.size ?? .zero }

    func zoomFactor(for context: WKWebExtensionContext) -> Double { Double(pageZoom) }

    func setZoomFactor(_ zoomFactor: Double, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        setZoom(CGFloat(zoomFactor))
        completionHandler(nil)
    }

    func url(for context: WKWebExtensionContext) -> URL? { webView?.url ?? url }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !isLoading }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        load(url, byExtension: true)
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        reload(fromOrigin: fromOrigin)
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        goForward()
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        SidePanelManager.shared.selecting(for: context.uniqueIdentifier) { browser?.select(self) }
        completionHandler(nil)
    }

    func isSelected(for context: WKWebExtensionContext) -> Bool { browser?.selectedTab === self }

    func setSelected(_ selected: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        // There is always one active tab; deselecting isn't meaningful, so only honour selection.
        if selected { SidePanelManager.shared.selecting(for: context.uniqueIdentifier) { browser?.select(self) } }
        completionHandler(nil)
    }

    func pendingURL(for context: WKWebExtensionContext) -> URL? { pendingURL }

    func parentTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? { openerTab }

    func setParentTab(_ parentTab: (any WKWebExtensionTab)?, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        openerTab = parentTab as? Tab
        completionHandler(nil)
    }

    func detectWebpageLocale(for context: WKWebExtensionContext, completionHandler: @escaping (Locale?, (any Error)?) -> Void) {
        guard let webView else { completionHandler(nil, nil); return }
        // WebKit has no public page-language detector: read a slice of the page's text and detect
        // its dominant language, falling back to the page's declared `lang`.
        let script = "(function(){var t=document.body?document.body.innerText:'';return{lang:document.documentElement.lang||'',text:t.slice(0,4000)};})()"
        webView.evaluateJavaScript(script) { result, _ in
            var identifier: String?
            if let info = result as? [String: Any] {
                let recognizer = NLLanguageRecognizer()
                recognizer.processString(info["text"] as? String ?? "")
                identifier = recognizer.dominantLanguage?.rawValue
                if identifier == nil, let lang = info["lang"] as? String, !lang.isEmpty { identifier = lang }
            }
            completionHandler(identifier.map { Locale(identifier: $0) }, nil)
        }
    }

    func takeSnapshot(using configuration: WKSnapshotConfiguration, for context: WKWebExtensionContext, completionHandler: @escaping (NSImage?, (any Error)?) -> Void) {
        guard let webView else { completionHandler(nil, nil); return }
        // WebKit asks for `tabs.captureVisibleTab` with a zero rect, which snapshots nothing (an
        // empty "data:," image); the whole page is meant, which is what a null rect gives.
        var configuration = configuration
        if configuration.rect == .zero {
            configuration = configuration.copy() as! WKSnapshotConfiguration
            configuration.rect = .null
        }
        webView.takeSnapshot(with: configuration) { image, error in
            completionHandler(image, error)
        }
    }

    func duplicate(
        using configuration: WKWebExtension.TabConfiguration, for context: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void
    ) {
        guard let browser else { completionHandler(nil, nil); return }
        let parent = configuration.parentTab as? Tab
        let index = configuration.index == NSNotFound ? nil : configuration.index
        let copy = browser.duplicate(
            self, select: configuration.shouldBeActive, extensionIndex: index,
            pinned: configuration.shouldBePinned, opener: parent ?? self
        )
        copy?.readerModeRequested = configuration.shouldReaderModeBeActive
        if configuration.shouldBeMuted { copy?.setMuted(true) }
        completionHandler(copy, nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        // A PDF with changes still asks the user to keep them.
        browser?.close(self, force: pdf?.hasUnsavedChanges != true)
        completionHandler(nil)
    }

    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool { true }

    // Reader mode (`tabs.toggleReaderMode`, `isArticle`, `isInReaderMode`).
    func isReaderModeAvailable(for context: WKWebExtensionContext) -> Bool { reader != nil || canUseReader }

    func isReaderModeActive(for context: WKWebExtensionContext) -> Bool { reader != nil }

    func setReaderModeActive(_ active: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        readerModeRequested = active
        if active { openReader() } else { closeReader() }
        completionHandler(nil)
    }
}

// MARK: - The browser window as seen by extensions (browser.windows.*)

final class BrowserWindowAdapter: NSObject {
    weak var browserRef: BrowserState?
    var browser: BrowserState { browserRef ?? .shared }

    init(browser: BrowserState? = nil) {
        self.browserRef = browser
    }
}

extension BrowserWindowAdapter: WKWebExtensionWindow {
    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        if browser.isPrivate && !context.hasAccessToPrivateData { return [] }
        return browser.allTabs
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        if browser.isPrivate && !context.hasAccessToPrivateData { return nil }
        return browser.selectedTab
    }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { browser.isPopup ? .popup : .normal }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window = browser.window else { return .normal }
        if window.styleMask.contains(.fullScreen) { return .fullscreen }
        if window.isMiniaturized { return .minimized }
        return .normal
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { browser.isPrivate }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        browser.window?.screen?.frame ?? NSScreen.main?.frame ?? .zero
    }

    func frame(for context: WKWebExtensionContext) -> CGRect { browser.window?.frame ?? .zero }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        completionHandler(nil)
    }

    func setWindowState(_ state: WKWebExtension.WindowState, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let window = browser.window else { completionHandler(nil); return }
        switch state {
        case .minimized:
            window.miniaturize(nil)
        case .maximized:
            if !window.isZoomed { window.zoom(nil) }
        case .fullscreen:
            if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        case .normal:
            if window.isMiniaturized { window.deminiaturize(nil) }
            if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            else if window.isZoomed { window.zoom(nil) }
        @unknown default:
            break
        }
        completionHandler(nil)
    }

    func setFrame(_ frame: CGRect, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let window = browser.window, !frame.isNull {
            var result = window.frame
            if frame.origin.x.isFinite { result.origin.x = frame.origin.x }
            if frame.origin.y.isFinite { result.origin.y = frame.origin.y }
            if frame.width.isFinite && frame.width > 0 { result.size.width = max(window.minSize.width, frame.width) }
            if frame.height.isFinite && frame.height > 0 { result.size.height = max(window.minSize.height, frame.height) }
            if result != window.frame { window.setFrame(window.constrainFrameRect(result, to: nil), display: true) }
        }
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        browser.window?.performClose(nil)
        completionHandler(nil)
    }
}
