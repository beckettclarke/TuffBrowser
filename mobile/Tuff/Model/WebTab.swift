import Observation
import UIKit
import WebKit

/// One tab: its page and what the bars show about it. The web view is made the first time the
/// tab is shown, so tabs from the last session cost nothing until they're opened.
@MainActor
@Observable
final class WebTab: Identifiable {
    let id: UUID
    private(set) var title: String
    private(set) var url: URL?
    private(set) var progress: Double = 0
    private(set) var isLoading = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isSecure = false
    private(set) var themeColor: UIColor?
    /// Why the last page couldn't be opened, shown over the page until the next load starts.
    private(set) var failure: String?
    /// A picture of the page for the tab grid and the bar's tab button.
    var snapshot: UIImage?
    var lastActive: Date

    @ObservationIgnored weak var browser: Browser?
    @ObservationIgnored private var pendingState: Data?
    @ObservationIgnored private var pendingURL: URL?
    @ObservationIgnored private(set) var loadedWebView: WKWebView?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var handler: WebTabHandler?
    @ObservationIgnored private var lastScrollY: CGFloat = 0

    /// A tab to load `url`, or to bring back the back / forward list `state` saved last session.
    init(id: UUID = UUID(), url: URL?, title: String = "", restoring state: Data? = nil, lastActive: Date = Date()) {
        self.id = id
        self.url = url
        self.title = title
        self.lastActive = lastActive
        pendingURL = url
        pendingState = state
    }

    /// A tab WebKit asked for (a link to a new window, `window.open`). Its web view has to be made
    /// with WebKit's configuration, and WebKit loads it itself.
    init(popupConfiguration: WKWebViewConfiguration) {
        id = UUID()
        title = ""
        lastActive = Date()
        _ = makeWebView(configuration: popupConfiguration)
    }

    var webView: WKWebView {
        if let loadedWebView { return loadedWebView }
        let view = makeWebView(configuration: WebEngine.makeConfiguration())
        if let pendingState {
            view.interactionState = pendingState
        } else if let pendingURL {
            view.load(URLRequest(url: pendingURL))
        }
        pendingState = nil
        pendingURL = nil
        return view
    }

    var isLoaded: Bool { loadedWebView != nil }

    /// The back / forward list, to bring the tab back next launch (`SessionHistory`).
    var interactionState: Data? {
        if let loadedWebView { return loadedWebView.interactionState as? Data }
        return pendingState
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        return url?.displayHost ?? "New Tab"
    }

    func load(_ url: URL) {
        failure = nil
        if let loadedWebView {
            loadedWebView.load(URLRequest(url: url))
        } else {
            pendingState = nil
            pendingURL = url
            self.url = url
        }
    }

    func reloadOrStop() {
        guard let loadedWebView else { return }
        if loadedWebView.isLoading { loadedWebView.stopLoading() } else { loadedWebView.reload() }
    }

    /// Loads the page again from its address, so a changed desktop / mobile choice takes effect.
    func reloadFromOrigin() {
        loadedWebView?.reloadFromOrigin()
    }

    func applyZoom() {
        loadedWebView?.pageZoom = SiteOptions.shared.zoom(for: url)
    }

    func takeSnapshot() async {
        guard let loadedWebView, loadedWebView.window != nil, loadedWebView.bounds.width > 0 else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = 360
        if let image = try? await loadedWebView.takeSnapshot(configuration: configuration) {
            snapshot = image
        }
    }

    // MARK: Web view

    private func makeWebView(configuration: WKWebViewConfiguration) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: configuration)
        let handler = WebTabHandler(tab: self)
        self.handler = handler
        view.navigationDelegate = handler
        view.uiDelegate = handler
        view.allowsBackForwardNavigationGestures = true
        view.isFindInteractionEnabled = true
        #if DEBUG
        view.isInspectable = true
        #endif
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak view] _ in view?.reload() }, for: .valueChanged)
        view.scrollView.refreshControl = refresh
        loadedWebView = view
        observe(view)
        return view
    }

    private func observe(_ view: WKWebView) {
        observations = [
            view.observe(\.title) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.titleChanged(view.title ?? "") }
            },
            view.observe(\.url) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, let url = view.url else { return }
                    self.url = url
                    self.browser?.sessionChanged()
                }
            },
            view.observe(\.estimatedProgress) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.progress = view.estimatedProgress }
            },
            view.observe(\.isLoading) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.isLoading = view.isLoading }
            },
            view.observe(\.canGoBack) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoBack = view.canGoBack }
            },
            view.observe(\.canGoForward) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.canGoForward = view.canGoForward }
            },
            view.observe(\.hasOnlySecureContent) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.isSecure = view.hasOnlySecureContent }
            },
            view.observe(\.themeColor) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.themeColor = view.themeColor }
            },
            view.scrollView.observe(\.contentOffset) { [weak self] scroll, _ in
                MainActor.assumeIsolated { self?.scrolled(scroll) }
            },
        ]
    }

    private func titleChanged(_ newTitle: String) {
        guard newTitle != title else { return }
        title = newTitle
        if let url, !newTitle.isEmpty, browser?.recordsHistory == true {
            HistoryStore.shared.updateTitle(url: url, title: newTitle, profileID: AppSettings.shared.profileID)
        }
        browser?.sessionChanged()
    }

    /// Scrolling down tucks the bar away and scrolling up brings it back, as in Safari. Only the
    /// user's own scrolling counts, not a page scrolling itself.
    private func scrolled(_ scroll: UIScrollView) {
        let y = scroll.contentOffset.y
        defer { lastScrollY = y }
        guard scroll.isDragging || scroll.isDecelerating else { return }
        let top = -scroll.adjustedContentInset.top
        let bottom = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
        if y <= top + 4 || y >= bottom - 4 {
            browser?.setBarCollapsed(false, by: self)
            return
        }
        let delta = y - lastScrollY
        if delta > 6 {
            browser?.setBarCollapsed(true, by: self)
        } else if delta < -6 {
            browser?.setBarCollapsed(false, by: self)
        }
    }

    // MARK: Navigation events (from `WebTabHandler`)

    fileprivate func started() {
        failure = nil
    }

    fileprivate func committed(_ view: WKWebView) {
        url = view.url
        failure = nil
        applyZoom()
        view.scrollView.refreshControl?.endRefreshing()
        if let url = view.url, browser?.recordsHistory == true {
            HistoryStore.shared.record(url: url, title: view.title ?? "", profileID: AppSettings.shared.profileID)
        }
        browser?.sessionChanged()
    }

    fileprivate func finished(_ view: WKWebView) {
        view.scrollView.refreshControl?.endRefreshing()
        Favicons.shared.learn(from: view)
        browser?.historyChanged()
        // A fresh picture for the tabs button and the tab view, if the page is on screen.
        Task { await takeSnapshot() }
    }

    fileprivate func failed(_ error: Error, _ view: WKWebView) {
        view.scrollView.refreshControl?.endRefreshing()
        let error = error as NSError
        // Stopped, or replaced by another load: nothing went wrong.
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        // A download or a page WebKit hands elsewhere ("frame load interrupted").
        if error.domain == "WebKitErrorDomain" && error.code == 102 { return }
        failure = error.localizedDescription
    }
}

/// The tab's navigation and UI delegate. Separate from `WebTab` so the tab needn't be an NSObject.
@MainActor
private final class WebTabHandler: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var tab: WebTab?

    init(tab: WebTab) {
        self.tab = tab
    }

    /// Schemes the web view opens itself; anything else (tel:, mailto:, maps:, other apps) is for iOS.
    private static let webSchemes: Set<String> = ["http", "https", "about", "data", "blob", "file", "javascript"]

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        guard let url = action.request.url else { return (.allow, preferences) }
        if let scheme = url.scheme?.lowercased(), !Self.webSchemes.contains(scheme) {
            // Only a link the user tapped may leave for another app; a page can't send them off by itself.
            if action.navigationType == .linkActivated {
                await UIApplication.shared.open(url)
            }
            return (.cancel, preferences)
        }
        if action.targetFrame?.isMainFrame ?? true {
            preferences.preferredContentMode = SiteOptions.shared.wantsDesktop(url) ? .desktop : .recommended
        }
        return (.allow, preferences)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        tab?.started()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        tab?.committed(webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        tab?.finished(webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        tab?.failed(error, webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        tab?.failed(error, webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let tab, let browser = tab.browser else { return nil }
        return browser.openPopup(configuration: configuration, from: tab).loadedWebView
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let tab, let browser = tab.browser else { return }
        browser.close(tab)
    }
}
