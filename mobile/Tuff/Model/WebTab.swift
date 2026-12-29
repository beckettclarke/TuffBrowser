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
    /// Its web view hasn't drawn anything yet: the loading backdrop shows in its place.
    private(set) var awaitingFirstPaint = false
    /// The colour along the top of the page as it's drawn, for the strip under the status bar.
    /// Not `themeColor`: sites declare one that often isn't their page's (Google's
    /// is black over a grey page).
    var topColor: UIColor? {
        didSet { if topColor != oldValue { browser?.sessionChanged() } }
    }
    /// Why the last page couldn't be opened, shown over the page until the next load starts.
    private(set) var failure: LoadProblem?
    /// A picture of the page for the tab view and the bar's tabs button. Kept on disk too (`TabPictures`): a
    /// tab from the last session, or one not used for a while, has it read from there when it's needed.
    private(set) var snapshot: UIImage?
    var lastActive: Date
    /// Set as the browser takes the tab in.
    var spaceID = UUID()
    /// For a phone's own tab, which is in no space to have one from: the profile it's on. Nil is the first.
    var ownProfileID: UUID?
    /// Nothing of it may reach the disk.
    var isPrivate: Bool { spaceID == Browser.incognitoID }
    var favicons: Favicons { isPrivate ? .incognito : .shared }
    /// What the user chose for its site.
    var siteOptions: SiteOptions { isPrivate ? browser?.privateOptions ?? .shared : .shared }
    /// The pinned tab or favourite this is the open tab of; nil for an ordinary tab, which is a card in the tab view.
    var savedID: UUID? { didSet { if savedID != oldValue { savedLanding = nil } } }
    /// Where opening its pinned page last ended up, when the site sent it on (a sign-in, an added `/edit`). That's
    /// still being on the page.
    var savedLanding: URL?
    /// The pinned page is what's being opened.
    @ObservationIgnored var openingSaved = false
    /// Only looked at from a link's menu: no tab yet, and not in the history.
    var isPreview = false

    @ObservationIgnored weak var browser: Browser?
    @ObservationIgnored private var pendingState: History?
    @ObservationIgnored private var pendingURL: URL?
    @ObservationIgnored private(set) var loadedWebView: WKWebView?
    /// Counts how often the web view was let go of, so that whatever shows it gets the new one.
    private var unloads = 0
    /// What extensions know it as.
    @ObservationIgnored private(set) lazy var extensionTab = ExtensionTab(self)
    /// The extension whose pages the web view is for: they open only in one made the extension's way, and nothing else opens in that.
    @ObservationIgnored private(set) weak var hostExtension: WKWebExtensionContext?
    /// It's on an extension's page, and that extension isn't running (yet).
    @ObservationIgnored private var awaitsExtension = false
    @ObservationIgnored private let navigation = ExtensionNavigation()
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var handler: WebTabHandler?
    @ObservationIgnored private var pictureSaved = false
    @ObservationIgnored private var pictureAsked = false
    @ObservationIgnored private var lastScrollY: CGFloat = 0
    /// The http address being tried over https, with no quiet way back ("Always use https").
    @ObservationIgnored fileprivate var upgradingURL: URL?
    /// What can be filled into the sign-in field that has the keyboard (`LoginBar`).
    var passwordSuggestions: PasswordSuggestions?
    /// The same for an address or card field (`FormBar`).
    var formSuggestions: FormSuggestions?
    /// The page's frames inside it, as they came, for a card form spread over several (`PageForms`).
    @ObservationIgnored fileprivate(set) var frames: [WKFrameInfo?] = []
    /// A sign-in the page sent, to be offered for saving (`PagePasswords`).
    @ObservationIgnored var pendingLogin: CapturedLogin?
    var video = TabVideo()
    /// The extension that has hold of the page, by name (`ExtensionDebugger`).
    var debugger: String?
    /// The page's article, shown in its place (`openReader`).
    private(set) var reader: Reader?
    /// Its page is being translated, or has been (`TranslatableTab`).
    var translation: PageTranslation?
    @ObservationIgnored var keepTranslating: (source: Locale.Language, target: Locale.Language, engine: PageTranslation.Engine, site: String?)?
    @ObservationIgnored var translationRun: Task<Void, Never>?
    @ObservationIgnored var translationMore: AsyncStream<Void>.Continuation?
    @ObservationIgnored var translationPageGeneration = 0
    @ObservationIgnored var translationStarting = false
    @ObservationIgnored private let topColorSampler = Debouncer(delay: 0.25)

    /// A tab to load `url`, or to bring back the back / forward list `state` saved last session.
    init(id: UUID = UUID(), url: URL?, title: String = "", restoring state: Data? = nil, lastActive: Date = Date()) {
        self.id = id
        self.url = url
        self.title = title
        self.lastActive = lastActive
        pendingURL = url
        pendingState = state.map(History.memory)
    }

    /// The file may not exist. Only look for it if we need the back / forward list.
    convenience init(restoring record: SessionFile.TabRecord) {
        self.init(id: record.id, url: record.url, title: record.title, lastActive: record.lastActive)
        pendingState = .file(record.id)
    }

    /// A tab WebKit asked for (a link to a new window, `window.open`). Its web view has to be made
    /// with WebKit's configuration, and WebKit loads it itself.
    init(popupConfiguration: WKWebViewConfiguration) {
        id = UUID()
        title = ""
        lastActive = Date()
        // Its scripts and lists are its opener's.
        ContentBlocker.shared.share(popupConfiguration.userContentController)
        _ = makeWebView(configuration: popupConfiguration)
    }

    var webView: WKWebView {
        _ = unloads
        if let loadedWebView { return loadedWebView }
        let page = pendingURL ?? url, host = ExtensionManager.shared.context(forPage: page)
        hostExtension = host
        let own = host?.webViewConfiguration.map { ExtensionManager.extensionPageConfiguration($0) }
        let view = makeWebView(configuration: own ?? WebEngine.makeConfiguration(store: browser?.dataStore(for: self) ?? .default()))
        if host == nil, !isPrivate { ExtensionTabRules.shared.webViewMade(view, for: extensionTab) }
        if host == nil, let page, ExtensionManager.isExtensionPage(page) {
            awaitsExtension = true
            if ExtensionManager.shared.record(page.host())?.enabled != true {
                failure = LoadProblem(message: "This page belongs to an extension that’s turned off or was removed.", url: page)
            }
            return view
        }
        let state = host == nil ? pendingState?.data : nil
        awaitingFirstPaint = state != nil || pendingURL != nil
        if let state {
            view.interactionState = state
        } else if let pendingURL {
            view.load(URLRequest(url: pendingURL))
        }
        pendingState = nil
        pendingURL = nil
        return view
    }

    var isLoaded: Bool { loadedWebView != nil }

    /// The web view on screen: the page's, or the reader's over it.
    var shownWebView: WKWebView? { reader?.view ?? loadedWebView }

    /// The colour the bars take.
    var pageColor: UIColor? { reader == nil ? topColor : Reader.background }

    func toggleReader() {
        if reader != nil { return closeReader() }
        guard let view = loadedWebView, let url = view.url else { return }
        Task {
            let found = try? await view.callAsyncJavaScript(ReaderScript.extract, contentWorld: .defaultClient)
            guard loadedWebView === view, reader == nil, let now = view.url, now.isSamePage(as: url) else { return }
            guard let article = ReaderArticle(found ?? nil) else {
                browser?.tell("doc.plaintext", "There’s no article on this page to show")
                return
            }
            reader = Reader(article: article, url: now, tab: self, store: view.configuration.websiteDataStore, uiDelegate: handler)
            browser?.setBarCollapsed(false)
        }
    }

    func closeReader() {
        guard let reader else { return }
        reader.close()
        self.reader = nil
        lastScrollY = loadedWebView?.scrollView.contentOffset.y ?? 0
        browser?.setBarCollapsed(false)
    }

    /// Lets go of the web view. The page loads again, where it was, when the tab next shows.
    func unload() {
        guard let view = loadedWebView else { return }
        stopStayingBehind(view)
        video = TabVideo()
        closeReader()
        pendingState = awaitsExtension || hostExtension != nil ? nil : history
        pendingURL = url
        awaitsExtension = false
        hostExtension = nil
        observations = []
        view.stopLoading()
        ExtensionDebugger.shared.webViewGone(self)
        ExtensionContentScripts.shared.pageGone(view)
        ExtensionExternalMessaging.shared.pageGone(view)
        loadedWebView = nil
        awaitingFirstPaint = false
        passwordSuggestions = nil
        formSuggestions = nil
        translationPageDidCommit()
        handler = nil
        isLoading = false
        unloads += 1
    }

    /// The back / forward list, to bring the tab back next launch (`SessionHistory`).
    enum History {
        case file(UUID)
        case memory(Data)

        var data: Data? {
            switch self {
            case .file(let id): SessionHistory.read(id)
            case .memory(let data): data
            }
        }
    }

    /// Closing an unopened tab can pass the file along to Undo without reading it.
    var history: History? {
        if let loadedWebView { return (loadedWebView.interactionState as? Data).map(History.memory) }
        return pendingState
    }

    var interactionState: Data? { history?.data }

    var displayTitle: String {
        if !title.isEmpty { return title }
        return url.map(ExtensionManager.shared.owner) ?? "New Tab"
    }

    func load(_ url: URL) {
        failure = nil
        openingSaved = browser?.site(of: self)?.url.isSamePage(as: url) == true
        if needsOtherWebView(for: url) {
            changeWebView(toLoad: url)
        } else if let loadedWebView {
            loadedWebView.load(URLRequest(url: url))
        } else {
            pendingState = nil
            pendingURL = url
            self.url = url
        }
    }

    /// Whether the page can't open in the web view there is: an extension's page needs its extension's, and a website can't be in that.
    func needsOtherWebView(for url: URL) -> Bool {
        guard loadedWebView != nil else { return false }
        if ExtensionManager.isExtensionPage(url) {
            guard let owner = ExtensionManager.shared.context(forPage: url) else { return true }
            return owner !== hostExtension
        }
        return (hostExtension != nil || awaitsExtension) && ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    /// Starts over in another web view. The back / forward list goes with the old one.
    private func changeWebView(toLoad url: URL) {
        unload()
        failure = nil
        pendingState = nil
        pendingURL = url
        self.url = url
        // On screen, whatever shows it takes the new one. In the background nothing would.
        if browser?.isShowing(self) != true { _ = webView }
    }

    /// The extension whose page this is runs now, or again: the page is loaded anew.
    func extensionStarted() {
        if loadedWebView != nil, let url { changeWebView(toLoad: url) }
    }

    func extensionStopped() {
        guard loadedWebView != nil else { return }
        unload()
    }

    /// Another device took it to `url` while its page wasn't loaded here.
    func move(to url: URL, title: String) {
        guard loadedWebView == nil else { return }
        load(url)
        self.title = title
    }

    func reloadOrStop() {
        guard let loadedWebView else { return }
        if loadedWebView.isLoading { loadedWebView.stopLoading() } else { loadedWebView.reload() }
    }

    /// Tries again to open what couldn't be opened.
    func retry() {
        // Not a reload: the page before it may still be there.
        if let url = failure?.url ?? url { load(url) }
    }

    /// Back to the page that was there before the one that couldn't be opened.
    func dismissFailure() {
        failure = nil
        if let current = loadedWebView?.url { url = current }
    }

    /// Loads the page again from its address, so a changed desktop / mobile choice takes effect.
    func reloadFromOrigin() {
        loadedWebView?.reloadFromOrigin()
    }

    func applyZoom() { setZoom(siteOptions.zoom(for: url)) }

    /// The page's zoom as it is now: the site's, or what an extension set until the next page.
    private(set) var zoom = 1.0

    func setZoom(_ value: Double) {
        guard let loadedWebView else { return }
        zoom = value
        PageZoom.apply(value, to: loadedWebView, desktop: siteOptions.wantsDesktop(url))
    }

    /// Takes a new picture of the page and saves it. `leaving`: the page is about to go off screen, so it's
    /// taken as it's drawn now. `completion` runs once it's on disk, or there was none to take.
    func takeSnapshot(leaving: Bool = false, completion: @escaping @MainActor () -> Void = {}) {
        guard let loadedWebView, loadedWebView.window != nil, loadedWebView.bounds.width > 0, url != nil else {
            completion()
            return
        }
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = 360
        configuration.afterScreenUpdates = !leaving
        loadedWebView.takeSnapshot(with: configuration) { [weak self] image, _ in
            MainActor.assumeIsolated {
                // Closed meanwhile: its picture has been deleted, and stays so.
                guard let self, let image, self.browser?.allTabs.contains(where: { $0 === self }) == true else {
                    completion()
                    return
                }
                self.snapshot = image
                self.pictureSaved = false
                guard !self.isPrivate else {
                    completion()
                    return
                }
                TabPictures.write(image, for: self.id) { [weak self] saved in
                    if let self, self.snapshot === image { self.pictureSaved = saved }
                    completion()
                }
            }
        }
    }

    /// Gets the saved picture, if there's none in memory.
    func loadPicture() {
        guard snapshot == nil, !pictureAsked else { return }
        pictureAsked = true
        Task {
            guard let image = await TabPictures.read(id), snapshot == nil else { return }
            snapshot = image
            pictureSaved = true
        }
    }

    /// Lets go of the picture until it's needed again: each takes about 10 MB in memory.
    func releasePicture() {
        guard snapshot != nil, pictureSaved else { return }
        snapshot = nil
        pictureAsked = false
    }

    /// Looks at the top of the page again shortly (after loads, scrolling and switching to it).
    func sampleTopColor() {
        topColorSampler.schedule { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.sampleTopColorNow() }
            }
        }
    }

    /// A strip two points tall across the top of what's showing, 32 pixels wide: cheap to take.
    private func sampleTopColorNow() async {
        guard let view = loadedWebView, view.window != nil, view.bounds.width > 0 else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(x: 0, y: 0, width: view.bounds.width, height: 2)
        configuration.snapshotWidth = 32
        configuration.afterScreenUpdates = false
        guard let image = try? await view.takeSnapshot(configuration: configuration),
              let color = PageColor.dominant(in: image) else { return }
        if topColor.map({ !PageColor.same($0, color) }) ?? true { topColor = color }
    }

    // MARK: Web view

    private func makeWebView(configuration: WKWebViewConfiguration) -> WKWebView {
        let view = PageWebView(frame: .zero, configuration: configuration)
        view.tab = self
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
        refresh.addAction(UIAction { [weak view] _ in
            Haptics.thud()
            view?.reload()
        }, for: .valueChanged)
        view.scrollView.refreshControl = refresh
        view.scrollView.panGestureRecognizer.addTarget(self, action: #selector(scrollPanned))
        loadedWebView = view
        observe(view)
        ExtensionManager.shared.changed([.URL, .loading], of: self)
        if debugger != nil { ExtensionDebugger.shared.webViewMade(view, for: self) }
        return view
    }

    private func observe(_ view: WKWebView) {
        navigation.tab = self
        observations = [
            view.observe(\.title) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.titleChanged(view.title ?? "") }
            },
            view.observe(\.url) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, let url = view.url else { return }
                    self.url = url
                    ExtensionManager.shared.changed(.URL, of: self)
                    self.navigation.changed(view)
                    if self.debugger != nil { ExtensionDebugger.shared.addressChanged(self, to: url) }
                    // A page that moves on by itself, without loading another.
                    if let reader = self.reader, !url.isSamePage(as: reader.url) { self.closeReader() }
                    self.browser?.sessionChanged()
                }
            },
            view.observe(\.estimatedProgress) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.progress = view.estimatedProgress }
            },
            view.observe(\.isLoading) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isLoading = view.isLoading
                    ExtensionManager.shared.changed(.loading, of: self)
                    if !view.isLoading { self.navigation.changed(view) }
                }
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
        ExtensionManager.shared.changed(.title, of: self)
        if let url, !newTitle.isEmpty, browser?.recordsHistory(of: self) == true {
            HistoryStore.shared.updateTitle(url: url, title: newTitle, profileID: browser?.profileID(of: self))
        }
        browser?.sessionChanged()
    }

    /// Scrolling down tucks the bar away and scrolling up brings it back, as far as the finger moves
    /// the page. Only the user's own scrolling counts, not a page scrolling itself.
    func scrolled(_ scroll: UIScrollView) {
        let y = scroll.contentOffset.y
        let delta = y - lastScrollY
        lastScrollY = y
        guard scroll.isDragging || scroll.isDecelerating, let browser, browser.selectedID == id else { return }
        let top = -scroll.adjustedContentInset.top
        // Not counting what the bar covers, which changes as it comes and goes: near the end that
        // would send it back and forth.
        let bottom = scroll.contentSize.height - scroll.bounds.height
        if y <= top + 4 || y >= bottom - 4 {
            browser.setBarCollapsed(false)
            return
        }
        sampleTopColor()
        if scroll.isTracking {
            browser.bottomBar?.follow(delta, speed: -scroll.panGestureRecognizer.velocity(in: scroll).y)
        }
    }

    /// The finger that was scrolling lifted: the bar finishes what it started.
    @objc func scrollPanned(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .ended || pan.state == .cancelled, browser?.selectedID == id else { return }
        browser?.bottomBar?.release(speed: -pan.velocity(in: pan.view).y)
    }

    // MARK: Navigation events (from `WebTabHandler`)

    fileprivate func started() {
        failure = nil
        navigation.started()
        if debugger != nil { ExtensionDebugger.shared.started(self) }
    }

    /// Asks the page, once, to say when it has drawn. (WebKit's own way of telling is private.)
    private func watchFirstPaint(_ view: WKWebView) {
        guard awaitingFirstPaint else { return }
        Task { [weak self] in
            _ = try? await view.callAsyncJavaScript("""
                await new Promise(done => {
                    const drawn = 'first-contentful-paint';
                    if (performance.getEntriesByName(drawn).length) return done();
                    new PerformanceObserver((list, observer) => {
                        if (list.getEntriesByName(drawn).length) { observer.disconnect(); done(); }
                    }).observe({ type: 'paint', buffered: true });
                });
                """, contentWorld: WebEngine.scriptWorld)
            self?.awaitingFirstPaint = false
        }
        // Some pages never draw "content" (a bare canvas).
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.awaitingFirstPaint = false
        }
    }

    fileprivate func committed(_ view: WKWebView) {
        watchFirstPaint(view)
        url = view.url
        navigation.committed(view)
        frames = []
        video = TabVideo()
        passwordSuggestions = nil
        formSuggestions = nil
        failure = nil
        translationPageDidCommit()
        closeReader()
        applyZoom()
        if debugger != nil { ExtensionDebugger.shared.committed(self) }
        view.scrollView.refreshControl?.endRefreshing()
        if let url = view.url, hostExtension == nil, browser?.recordsHistory(of: self) == true {
            HistoryStore.shared.record(url: url, title: view.title ?? "", profileID: browser?.profileID(of: self))
        }
        browser?.sessionChanged()
        // The new page's colour, once it has had a moment to draw.
        sampleTopColor()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.sampleTopColor()
        }
    }

    fileprivate func finished(_ view: WKWebView) {
        awaitingFirstPaint = false
        if debugger != nil { ExtensionDebugger.shared.finished(self) }
        if openingSaved {
            openingSaved = false
            if let url = view.url, let site = browser?.site(of: self), !url.isSamePage(as: site.url) { savedLanding = url }
        }
        view.scrollView.refreshControl?.endRefreshing()
        favicons.learn(from: view)
        sampleTopColor()
        offerPendingLogin()
        translationPageDidFinish()
        browser?.historyChanged()
        ExtensionManager.shared.firstPageDidFinish()
        // A fresh picture for the tabs button and the tab view, if the page is on screen.
        takeSnapshot()
    }

    fileprivate func failed(_ error: Error, _ view: WKWebView) {
        view.scrollView.refreshControl?.endRefreshing()
        awaitingFirstPaint = false
        navigation.failed()
        if debugger != nil { ExtensionDebugger.shared.failed(self, error) }
        let error = error as NSError
        // Stopped, or replaced by another load: nothing went wrong.
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        // A download or a page WebKit hands elsewhere ("frame load interrupted").
        if error.domain == "WebKitErrorDomain" && error.code == 102 { return }
        openingSaved = false
        if let insecure = upgradingURL, !HTTPSUpgrade.isUnreachable(error) {
            failure = LoadProblem(message: "\(insecure.displayHost) has no secure version. If you continue, anyone on your network could see or change what you send to it, such as passwords or card numbers.",
                                  url: insecure,
                                  insecureURL: insecure)
        } else {
            failure = LoadProblem(message: error.localizedDescription, url: error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
        }
        upgradingURL = nil
    }

    /// Opens a site without https after all, as it was asked for.
    func continueInsecurely(to url: URL) {
        guard let host = url.host(percentEncoded: false) else { return }
        HTTPSUpgrade.allowHTTP(host: host, incognito: isPrivate)
        load(url)
    }
}

/// Shows a page in the preview of a link's menu.
private final class PreviewController: UIViewController {
    init(page: WKWebView) {
        super.init(nibName: nil, bundle: nil)
        // Under a view of this controller's: the page may move on into a tab.
        page.frame = view.bounds
        page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(page)
        preferredContentSize = CGSize(width: 400, height: 560)
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}

/// Why a page couldn't be opened.
struct LoadProblem: Equatable {
    var message: String
    /// The address that couldn't be opened.
    var url: URL?
    /// The address, when it's that the site can only be opened without a secure connection.
    var insecureURL: URL?
}

/// The tab's navigation and UI delegate. Separate from `WebTab` so the tab needn't be an NSObject.
@MainActor
private final class WebTabHandler: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var tab: WebTab?

    init(tab: WebTab) {
        self.tab = tab
    }

    /// Schemes the web view opens itself; anything else (tel:, mailto:, maps:, other apps) is for iOS.
    private static let webSchemes: Set<String> = ["http", "https", "about", "data", "blob", "file", "javascript",
                                                  "chrome-extension", "webkit-extension"]

    /// The address its tracking parameters have just been taken off.
    private var lastCleaned: URL?
    /// Another page is on its way in; the one being left is still there.
    private var goingElsewhere = false

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        guard let url = action.request.url else { return (.allow, preferences) }
        if action.shouldPerformDownload { return (.download, preferences) }
        if let scheme = url.scheme?.lowercased(), !Self.webSchemes.contains(scheme) {
            // Only a link the user tapped may leave for another app; a page can't send them off by itself.
            if action.navigationType == .linkActivated {
                await UIApplication.shared.open(url)
            }
            return (.cancel, preferences)
        }
        if let tab, action.targetFrame?.isMainFrame == true, tab.needsOtherWebView(for: url) {
            // A website can only open the pages an extension has for websites.
            let site = action.sourceFrame.request.url
            let allowed = !ExtensionManager.isExtensionPage(url) || tab.hostExtension != nil || ExtensionManager.shared.isWebAccessible(url, from: site)
            // Not from in here, where WebKit is still busy with the web view this lets go of.
            if allowed { Task { tab.load(url) } }
            return (.cancel, preferences)
        }
        // Tuff leaves extensions' own pages as they are.
        if tab?.hostExtension != nil { return (.allow, preferences) }
        let blocker = ContentBlocker.shared, controller = webView.configuration.userContentController
        guard action.targetFrame?.isMainFrame ?? true else {
            // Not while the tab is on its way elsewhere: the page being left would hand its frames' scripts on.
            if !goingElsewhere {
                blocker.prepareFrame(controller, for: url, in: webView.url)
                if let tab, let frame = action.targetFrame, tab.frames.count < 60 {
                    tab.frames.append(frame)
                    if tab.debugger != nil { ExtensionDebugger.shared.framesChanged(tab) }
                }
            }
            return (.allow, preferences)
        }
        // A new window: the page it opens comes through here again, as that tab's own.
        guard action.targetFrame != nil else { return (.allow, preferences) }
        // The user goes on before their pinned page has finished: what comes next isn't where it led.
        if action.navigationType != .other { tab?.openingSaved = false }
        // The end of signing in to a Mozilla account: an address only Tuff knows what to do with.
        if let tab, SyncManager.shared.handleRedirect(url, tab: tab.id) { return (.cancel, preferences) }
        if let tab, !tab.isPrivate, let goal = ExtensionPageRedirects.shared.destination(for: action.request, in: tab.extensionTab) {
            Task { tab.load(goal) }
            return (.cancel, preferences)
        }
        let settings = AppSettings.shared
        if settings.stripTrackingParameters, action.navigationType == .linkActivated, lastCleaned != url,
           let cleaned = TrackingParameters.strip(from: url) {
            // Only once: the site may put them back.
            lastCleaned = cleaned
            webView.load(URLRequest(url: cleaned))
            return (.cancel, preferences)
        }
        lastCleaned = nil
        goingElsewhere = true
        let options = tab?.siteOptions ?? .shared
        preferences.preferredContentMode = options.wantsDesktop(url) ? .desktop : .mobile
        let policy = HTTPSUpgrade.policy(for: url, incognito: tab?.isPrivate ?? false,
                                         upgrades: settings.upgradeToHTTPS, only: settings.httpsOnly)
        preferences.preferredHTTPSNavigationPolicy = policy
        // WebKit asks again about the https address it makes of an http one.
        if url.scheme?.lowercased() == "http" {
            tab?.upgradingURL = policy == .errorOnFailure ? url : nil
        } else if tab?.upgradingURL?.host() != url.host() {
            tab?.upgradingURL = nil
        }
        blocker.prepare(controller, for: url, allowingAds: !options.blocks(.ads, on: url),
                        allowingTrackers: !options.blocks(.trackers, on: url))
        return (.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if response.isForMainFrame, let tab, !tab.isPrivate, let goal = ExtensionPageRedirects.shared.destination(for: response.response, in: tab.extensionTab) {
            Task { tab.load(goal) }
            return .cancel
        }
        if response.isForMainFrame, let tab, tab.debugger != nil { ExtensionDebugger.shared.received(response.response, for: tab) }
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        return !response.canShowMIMEType || disposition.hasPrefix("attachment") ? .download : .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { became(download, webView) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { became(download, webView) }

    private func became(_ download: WKDownload, _ webView: WKWebView) {
        goingElsewhere = false
        guard let tab else { return download.cancel { _ in } }
        Downloads.shared.take(download, from: tab)
        // Opened only for that: there's no page in it.
        if webView.backForwardList.currentItem == nil, tab.browser?.selectedTab === tab { tab.browser?.close(tab) }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        tab?.started()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        pageDialogs = 0
        pageDialogsBlocked = false
        goingElsewhere = false
        tab?.upgradingURL = nil
        ExtensionContentScripts.shared.pageGone(webView)
        ExtensionExternalMessaging.shared.pageGone(webView)
        tab?.committed(webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        tab?.finished(webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        goingElsewhere = false
        tab?.failed(error, webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        goingElsewhere = false
        tab?.failed(error, webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let tab, !tab.isPreview, let browser = tab.browser else { return nil }
        // A website doesn't open in a web view made like this one.
        if tab.hostExtension != nil {
            if let url = action.request.url, !url.absoluteString.isEmpty { browser.showPage(browser.openLink(url, from: tab)) }
            return nil
        }
        if tab.debugger != nil { ExtensionDebugger.shared.openedWindow(action.request.url, from: tab) }
        let opened = browser.openPopup(configuration: configuration, from: tab)
        ExtensionNavigation.opened(opened, by: tab, for: action)
        return opened.loadedWebView
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let tab, let browser = tab.browser else { return }
        browser.close(tab)
    }

    // MARK: Touching and holding a link

    /// The page being looked at from the menu of a link.
    private var previewed: WebTab?

    /// iOS's own menu, with a preview of the page the link goes to. For an image that isn't one WebKit's menu is right.
    func webView(_ webView: WKWebView, contextMenuConfigurationFor element: WKContextMenuElementInfo) async -> UIContextMenuConfiguration? {
        guard let url = element.linkURL, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let tab, let browser = tab.browser else { return nil }
        let preview = browser.preview(of: url, from: tab)
        previewed = preview
        return UIContextMenuConfiguration(identifier: nil, previewProvider: { PreviewController(page: preview.webView) }) { suggested in
            let spare = ["WKElementActionTypeOpen", "WKElementActionTypeAddToReadingList"]
            var opening = [
                UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in browser.showPage(browser.openLink(url, from: tab)) },
                UIAction(title: "Open in Background", image: UIImage(systemName: "square.stack")) { _ in
                    browser.openLink(url, from: tab)
                    Haptics.success()
                },
            ]
            if browser.isWide, browser.isShowing(tab) {
                opening.append(UIAction(title: "Open in Split View", image: UIImage(systemName: "rectangle.split.2x1")) { _ in
                    // Beside this page, whichever of two it is.
                    browser.select(tab)
                    browser.openInSplit(browser.openLink(url, from: tab), leading: browser.split(of: tab.id)?.trailing == tab.id)
                })
            }
            opening.append(UIAction(title: "Download", image: UIImage(systemName: "arrow.down.circle")) { _ in Downloads.shared.start(url, from: tab) })
            if !tab.isPrivate {
                opening.insert(UIAction(title: "Open in Incognito", image: UIImage(systemName: "sunglasses")) { _ in
                    browser.setIncognito(true)
                    browser.showPage(url)
                }, at: 2)
            }
            let extensions = ExtensionMenus.shared.elements(for: .init(context: "link", link: url), in: tab)
            return UIMenu(children: [UIMenu(options: .displayInline, children: opening)] + suggested.filter { item in
                !spare.contains((item as? UIAction)?.identifier.rawValue ?? "")
            } + (extensions.isEmpty ? [] : [UIMenu(options: .displayInline, children: extensions)]))
        }
    }

    /// The preview was tapped: that page, as it is, becomes a tab.
    func webView(_ webView: WKWebView, contextMenuForElement element: WKContextMenuElementInfo,
                 willCommitWithAnimator animator: any UIContextMenuInteractionCommitAnimating) {
        guard let preview = previewed, let tab, let browser = tab.browser else { return }
        previewed = nil
        animator.addCompletion { browser.keep(preview, from: tab) }
    }

    func webView(_ webView: WKWebView, contextMenuDidEndForElement element: WKContextMenuElementInfo) {
        previewed?.loadedWebView?.stopLoading()
        previewed = nil
    }

    // MARK: The page's own dialogs

    /// How many cards this page has shown, and whether the user has had enough of them.
    private var pageDialogs = 0
    private var pageDialogsBlocked = false

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = await ask(message, as: "alert", from: frame, cancel: nil)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await ask(message, as: "confirm", from: frame)?.confirmed ?? false
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        let result = await ask(prompt, as: "prompt", from: frame, fields: [Prompt.Field(placeholder: "", text: defaultText ?? "")])
        return result?.confirmed == true ? result?.fields.first ?? "" : nil
    }

    /// A page's question, on Tuff's card. One in the background can't ask (nil, as if cancelled): it would
    /// look like the showing page's. Unless an extension has hold of the page, which may answer.
    private func ask(_ message: String, as type: String, from frame: WKFrameInfo, cancel: String? = "Cancel",
                     fields: [Prompt.Field] = []) async -> PromptResult? {
        guard let tab, let browser = tab.browser else { return nil }
        let debugged = ExtensionDebugger.shared.hearsDialogs(tab), shows = browser.isShowing(tab)
        guard shows || debugged, !pageDialogsBlocked else { return nil }
        pageDialogs += 1
        // Who's asking comes from WebKit, never from the page.
        let host = frame.securityOrigin.host
        let prompt = Prompt(
            icon: tab.favicons.icon(for: tab.url), symbol: "globe",
            title: host.isEmpty ? "This page says" : "\(host) says", message: message, confirmTitle: "OK", cancelTitle: cancel,
            fields: fields, checkbox: pageDialogs > 1 ? "Don’t let this page ask again" : nil)
        if debugged { return await ExtensionDebugger.shared.dialog(type, message: message, text: fields.first?.text ?? "", in: tab, prompt: prompt, shows: shows) }
        let result = await PromptPresenter.ask(prompt)
        if result.checked { pageDialogsBlocked = true }
        return result
    }

    // MARK: Camera and microphone

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
                 type: WKMediaCaptureType) async -> WKPermissionDecision {
        let kinds: [SiteOptions.Capture] = switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        default: [.camera, .microphone]
        }
        guard let tab, let site = URL(string: "\(origin.protocol)://\(origin.host)") else { return .deny }
        let options = tab.siteOptions, answers = kinds.map { options.allows($0, on: site) }
        if answers.contains(false) { return .deny }
        if answers.allSatisfy({ $0 == true }) { return .grant }
        guard tab.browser?.isShowing(tab) == true else { return .deny }
        let what = kinds.count > 1 ? "camera and microphone" : kinds == [.camera] ? "camera" : "microphone"
        let result = await PromptPresenter.ask(Prompt(
            symbol: kinds.contains(.camera) ? "video.fill" : "mic.fill", title: "Let \(origin.host) use the \(what)?",
            confirmTitle: "Allow", cancelTitle: "Don’t Allow", checkbox: "Remember for this site"))
        if result.checked { for kind in kinds { options.setAllows(kind, result.confirmed, for: site) } }
        return result.confirmed ? .grant : .deny
    }

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        let methods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM]
        guard methods.contains(space.authenticationMethod), let tab else { return (.performDefaultHandling, nil) }
        // Not again with what didn't work.
        if challenge.previousFailureCount < 2 {
            switch await ExtensionPasswordRequests.shared.answer(challenge, for: webView.url ?? tab.url, in: tab) {
            case .cancel: return (.cancelAuthenticationChallenge, nil)
            case .credential(let credential): return (.useCredential, credential)
            case nil: break
            }
        }
        guard tab.browser?.isShowing(tab) == true else { return (.performDefaultHandling, nil) }
        let result = await PromptPresenter.ask(Prompt(
            symbol: "lock.fill", title: "Sign in to \(space.host)",
            message: challenge.previousFailureCount > 0 ? "That username or password didn’t work. Try again." : space.realm,
            note: space.receivesCredentialSecurely ? nil
                : "This connection isn’t secure, so your password could be seen by others on the network.",
            confirmTitle: "Sign In",
            fields: [Prompt.Field(placeholder: "Username", text: challenge.proposedCredential?.user ?? ""),
                     Prompt.Field(placeholder: "Password", secure: true)]))
        guard result.confirmed else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(user: result.fields[0], password: result.fields[1], persistence: .forSession))
    }
}

/// The colour most of a strip of page is.
enum PageColor {
    static func hex(_ color: UIColor) -> String {
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "%02X%02X%02X", byte(r), byte(g), byte(b))
    }

    /// With or without its #.
    static func color(hex: String) -> UIColor? {
        let hex = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard hex.count == 6, let value = Int(hex, radix: 16) else { return nil }
        return UIColor(red: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    /// As the eye takes it, of the gamma-encoded components: 0 for black, 1 for white.
    static func brightness(_ color: UIColor) -> CGFloat {
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return 0.299 * r + 0.587 * g + 0.114 * b
    }

    static func dominant(in image: UIImage) -> UIColor? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width, height = max(1, min(cgImage.height, 4))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        // Pixels grouped by colour, roughly (16 levels a channel); the biggest group, averaged.
        var groups: [Int: (count: Int, r: Int, g: Int, b: Int)] = [:]
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[index]), g = Int(pixels[index + 1]), b = Int(pixels[index + 2])
            let key = (r >> 4) << 8 | (g >> 4) << 4 | (b >> 4)
            let group = groups[key] ?? (0, 0, 0, 0)
            groups[key] = (group.count + 1, group.r + r, group.g + g, group.b + b)
        }
        guard let best = groups.values.max(by: { $0.count < $1.count }), best.count > 0 else { return nil }
        let n = CGFloat(best.count) * 255
        return UIColor(red: CGFloat(best.r) / n, green: CGFloat(best.g) / n, blue: CGFloat(best.b) / n, alpha: 1)
    }

    static func same(_ a: UIColor, _ b: UIColor) -> Bool {
        var (r1, g1, b1, a1, r2, g2, b2, a2): (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0, 0, 0, 0, 0)
        a.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        b.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return abs(r1 - r2) < 0.01 && abs(g1 - g2) < 0.01 && abs(b1 - b2) < 0.01
    }
}
