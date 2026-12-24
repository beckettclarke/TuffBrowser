import UIKit
import WebKit

/// Extensions' side panels: Chrome's `side_panel` and `chrome.sidePanel`, and Firefox's `sidebar_action` and
/// `browser.sidebarAction`. WebKit has neither, so Tuff shows the panel's page itself: in a sheet with the page still usable
/// above it on a phone, and in a popover beside it in a wide window. The calls come from `ExtensionCompat`, by the
/// same way as the others (`ExtensionAPIBridge.answer`).
///
/// One panel shows at a time, and what it shows can differ by tab, so it follows the selected one. One that's closed, or
/// not for this tab, goes on working behind everything in the window (`kept`) unless the user turned that off: extensions
/// that browse for you often run in their panel. What ends it is the extension, its tab closing, "Quit Side Panel" or little memory.
@MainActor
final class ExtensionSidePanel: NSObject {
    static let shared = ExtensionSidePanel()
    nonisolated static let scheme = "tuff-sidepanel"
    /// What the message of the error that carries an answer starts with.
    private static let replyMarker = "__tuff_sidepanel__:"

    /// The extension whose panel is open. It may not be showing, on a tab the extension turned it off for.
    private(set) var openID: String?
    private(set) var page: SidePanelPage?
    /// Pages that go on without showing.
    private var kept: [SidePanelPage] = []
    private var keepsWorking: Bool { AppSettings.shared.panelsKeepWorking }

    override init() {
        super.init()
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ExtensionSidePanel.shared.endKept { !ExtensionDebugger.shared.isWorking($0.extensionID) } }
        }
    }

    /// What an extension set as it ran. Chrome keeps the ones for every tab across launches (`SidePanelPrefs`).
    private struct Options {
        var path: String?
        var enabled: Bool?
        var title: String?
    }
    private var options: [String: Options] = [:]
    private var tabOptions: [String: [UUID: Options]] = [:]

    private var extensions: ExtensionManager { .shared }
    private var selectedTab: WebTab? { extensions.browser?.selectedTab }

    // MARK: What an extension has

    private struct Declared {
        var path: String?
        var title: String?
    }

    private func declared(_ id: String) -> Declared? {
        guard let manifest = extensions.contexts[id]?.webExtension.manifest else { return nil }
        if let panel = manifest["sidebar_action"] as? [String: Any] {
            return Declared(path: panel["default_panel"] as? String, title: panel["default_title"] as? String)
        }
        if let panel = manifest["side_panel"] as? [String: Any] { return Declared(path: panel["default_path"] as? String) }
        // It may name its page later (`setOptions`).
        return (manifest["permissions"] as? [Any] ?? []).contains { $0 as? String == "sidePanel" } ? Declared() : nil
    }

    private func path(_ id: String, for tab: WebTab?) -> String? {
        tab.flatMap { tabOptions[id]?[$0.id]?.path } ?? options[id]?.path ?? extensions.record(id)?.sidePanel?.path ?? declared(id)?.path
    }

    private func isEnabled(_ id: String, for tab: WebTab?) -> Bool {
        tab.flatMap { tabOptions[id]?[$0.id]?.enabled } ?? options[id]?.enabled ?? extensions.record(id)?.sidePanel?.enabled ?? true
    }

    func title(_ id: String, for tab: WebTab? = nil) -> String {
        if let title = (tab ?? selectedTab).flatMap({ tabOptions[id]?[$0.id]?.title }) ?? options[id]?.title { return title }
        if let title = declared(id)?.title, !title.isEmpty, !title.hasPrefix("__MSG_") { return title }
        return extensions.record(id)?.name ?? "Extension"
    }

    /// One of the extension's own pages, or nil: a panel shows nothing else.
    private func ownPage(_ path: String, of context: WKWebExtensionContext) -> URL? {
        guard !path.isEmpty, let url = URL(string: path, relativeTo: context.baseURL)?.absoluteURL,
              extensions.context(forPage: url) === context else { return nil }
        return url
    }

    /// The panel's page for a tab, if the extension has one there.
    private func url(_ id: String, for tab: WebTab?) -> URL? {
        guard let context = extensions.contexts[id], isEnabled(id, for: tab), let path = path(id, for: tab),
              tab?.isPrivate != true || context.hasAccessToPrivateData else { return nil }
        return ownPage(path, of: context)
    }

    func hasPanel(_ id: String) -> Bool { declared(id) != nil && url(id, for: selectedTab) != nil }

    /// Whether the extension's button is for its panel: it asked for that (`openPanelOnActionClick`), or has no other use.
    func opensFromButton(_ id: String) -> Bool {
        guard hasPanel(id), let manifest = extensions.contexts[id]?.webExtension.manifest else { return false }
        return extensions.record(id)?.sidePanel?.openOnActionClick == true
            || !["action", "browser_action", "page_action"].contains { manifest[$0] != nil }
    }

    // MARK: Opening and closing

    @discardableResult
    func open(_ id: String) -> Bool {
        // One for another tab may be opened too, and shows with that tab.
        let elsewhere = extensions.window.tabs.contains { tabOptions[id]?[$0.id] != nil && url(id, for: $0) != nil }
        guard url(id, for: selectedTab) != nil || elsewhere else { return false }
        if openID != id { takeDown(animated: false) }
        openID = id
        refresh()
        return true
    }

    /// `animated` is false when something else is about to take its place on screen: a sheet can't open over it.
    /// `ending`: it isn't to go on out of sight.
    func close(_ id: String? = nil, animated: Bool = true, ending: Bool = false) {
        guard openID != nil, id == nil || id == openID else { return }
        openID = nil
        takeDown(animated: animated, ending: ending)
    }

    /// The pages there are of an extension's panel, showing or not.
    func pages(of id: String) -> [SidePanelPage] { ([page].compactMap { $0 } + kept).filter { $0.extensionID == id } }

    /// Closes it and ends whatever it was doing.
    func quit(_ id: String) {
        close(id, ending: true)
        endKept { $0.extensionID == id }
    }

    /// The page closed itself.
    fileprivate func closed(_ closing: SidePanelPage) {
        if closing === page { close(ending: true) } else { endKept { $0 === closing } }
    }

    /// The user wants panels to stop when closed from now on.
    func settingChanged() { if !keepsWorking { endKept { _ in true } } }

    private func endKept(where matches: (SidePanelPage) -> Bool) {
        let ending = kept.filter(matches)
        kept.removeAll { page in ending.contains { $0 === page } }
        ending.forEach { $0.end() }
    }

    /// Off screen now: it goes on out of sight, or ends. Nothing seen in Incognito stays.
    private func setAside(_ page: SidePanelPage, ending: Bool = false) -> Bool {
        let tabIsThere = page.tabID.map { id in extensions.browser?.allTabs.contains { $0.id == id } == true } ?? true
        guard !ending, keepsWorking, tabIsThere, !page.sawIncognito, extensions.contexts[page.extensionID] != nil else {
            page.end()
            return false
        }
        kept.append(page)
        return true
    }

    /// Puts it behind everything in the window, if it's still to be there once the sheet it was in has gone.
    private func hide(_ page: SidePanelPage) { if kept.contains(where: { $0 === page }) { page.goBehind() } }

    func toggle(_ id: String) {
        if openID == id, page != nil { close(id) } else { open(id) }
    }

    private func takeDown(animated: Bool, ending: Bool = false) {
        guard let page else { return }
        self.page = nil
        let goesOn = setAside(page, ending: ending)
        guard let presenter = page.navigationController?.presentingViewController else {
            if goesOn { hide(page) }
            return
        }
        presenter.dismiss(animated: animated) { [weak self] in if goesOn { self?.hide(page) } }
    }

    /// Shows, changes or hides the panel, as the selected tab has it.
    private func refresh() {
        guard let id = openID, let browser = extensions.browser else { return }
        guard let url = url(id, for: selectedTab), let base = extensions.contexts[id]?.webViewConfiguration else { return takeDown(animated: true) }
        // As the profile of the page beside it is signed in: Claude's panel, say, is claude.ai in a frame.
        let store = browser.dataStore(profile: browser.shownProfileID)
        // A panel of one tab's own is another page than the one the other tabs share, as in Chrome.
        let tabID = selectedTab.flatMap { tabOptions[id]?[$0.id]?.path == nil ? nil : $0.id }
        func fits(_ page: SidePanelPage) -> Bool {
            page.extensionID == id && page.webView.configuration.websiteDataStore === store && (page.tabID == tabID || !keepsWorking)
        }
        func ready(_ page: SidePanelPage) {
            page.tabID = tabID
            if selectedTab?.isPrivate == true { page.sawIncognito = true }
            page.navigationItem.title = title(id)
            if page.address != url { page.load(url) }
        }
        if let page, fits(page) { return ready(page) }
        let old = page
        if old?.extensionID != id || old?.navigationController == nil { takeDown(animated: false) }
        guard let presenter = UIApplication.shared.topController else { return }
        let page: SidePanelPage
        if let index = kept.firstIndex(where: fits) {
            page = kept.remove(at: index)
            page.comeBack()
        } else {
            page = SidePanelPage(extensionID: id, address: url, configuration: ExtensionManager.extensionPageConfiguration(base, store: store))
        }
        ready(page)
        if let old = self.page, let controller = old.navigationController {
            // In the same sheet.
            self.page = page
            controller.setViewControllers([page], animated: false)
            if setAside(old) { hide(old) }
            return
        }
        browser.closePanel()
        self.page = page
        let controller = UINavigationController(rootViewController: page)
        controller.modalPresentationStyle = .popover
        if let popover = controller.popoverPresentationController {
            let bounds = presenter.view.bounds
            popover.delegate = self
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: bounds.maxX - 60, y: presenter.view.safeAreaInsets.top + 44, width: 1, height: 1)
            popover.permittedArrowDirections = .up
            // The page beside it can still be used.
            popover.passthroughViews = [presenter.view]
            let sheet = popover.adaptiveSheetPresentationController
            sheet.detents = [.medium(), .large()]
            sheet.largestUndimmedDetentIdentifier = .medium
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
            sheet.prefersGrabberVisible = true
        }
        controller.preferredContentSize = CGSize(width: 400, height: 900)
        presenter.present(controller, animated: true)
    }

    // MARK: What happens in the browser

    func selectionChanged() { if openID != nil { refresh() } }

    func tabClosed(_ id: UUID) {
        for key in tabOptions.keys { tabOptions[key]?[id] = nil }
        endKept { $0.tabID == id }
    }

    func extensionUnloaded(_ id: String) {
        quit(id)
        options[id] = nil
        tabOptions[id] = nil
    }

    // MARK: What extensions ask

    private struct CallError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// The answer to a call is always an error, with the value or what went wrong in its message.
    func answer(_ url: URL, context: WKWebExtensionContext) -> Error {
        let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "d" }?.value ?? "{}"
        let args = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        extensions.trace("sidepanel \(url.host() ?? "") \(args.keys.sorted())")
        var reply: [String: Any] = [:]
        do { reply["value"] = try perform(url.host() ?? "", args, id: context.uniqueIdentifier, context: context) ?? NSNull() }
        catch { reply["error"] = error.localizedDescription }
        let json = (try? JSONSerialization.data(withJSONObject: reply)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return NSError(domain: "Tuff.SidePanel", code: 0, userInfo: [NSLocalizedDescriptionKey: Self.replyMarker + json])
    }

    private func change(_ id: String, for tab: WebTab?, _ change: (inout Options) -> Void) {
        if let tab {
            change(&tabOptions[id, default: [:]][tab.id, default: Options()])
        } else {
            change(&options[id, default: Options()])
        }
        refresh()
        extensions.badgesChanged()
    }

    private func perform(_ call: String, _ args: [String: Any], id: String, context: WKWebExtensionContext) throws -> Any? {
        // The shim offers both APIs to every extension.
        guard declared(id) != nil else { throw CallError("This extension has no side panel: it needs the “sidePanel” permission.") }
        var tab: WebTab?
        if args["tabIndex"] != nil { tab = try ExtensionAPIBridge.shared.tab(args["tabIndex"]) }
        switch call {
        case "open":
            if let tab, tab !== selectedTab {
                guard url(id, for: tab) != nil else { throw CallError("No active side panel for this extension.") }
                extensions.browser?.showPage(tab)
            }
            guard open(id) else { throw CallError("No active side panel for this extension.") }
        case "close": close(id, ending: true)
        case "toggle": toggle(id)
        case "isOpen": return openID == id && page != nil

        case "setOptions":
            let path = args["path"] as? String, enabled = args["enabled"] as? Bool
            try check(path, context: context)
            if tab == nil {
                extensions.update(id) {
                    var prefs = $0.sidePanel ?? SidePanelPrefs()
                    if let path { prefs.path = path }
                    if let enabled { prefs.enabled = enabled }
                    $0.sidePanel = prefs
                }
            }
            change(id, for: tab) {
                if let path { $0.path = path }
                if let enabled { $0.enabled = enabled }
            }
            if tab == nil, enabled == false {
                if !isEnabled(id, for: selectedTab) { close(id, ending: true) }
                endKept { $0.extensionID == id && $0.tabID == nil }
            }
        case "getOptions":
            var answer: [String: Any] = ["enabled": isEnabled(id, for: tab)]
            answer["path"] = path(id, for: tab)
            answer["tabId"] = args["tabId"]
            return answer
        case "setPanelBehavior":
            guard let opens = args["openPanelOnActionClick"] as? Bool else { return nil }
            extensions.update(id) {
                var prefs = $0.sidePanel ?? SidePanelPrefs()
                prefs.openOnActionClick = opens
                $0.sidePanel = prefs
            }
        case "getPanelBehavior": return ["openPanelOnActionClick": extensions.record(id)?.sidePanel?.openOnActionClick ?? false]

        case "setPanel":
            let path = args["panel"] as? String
            try check(path, context: context)
            change(id, for: tab) { $0.path = path }
        case "getPanel": return url(id, for: tab ?? selectedTab)?.absoluteString ?? ""
        case "setTitle": change(id, for: tab) { $0.title = args["title"] as? String }
        case "getTitle": return title(id, for: tab)
        default: throw CallError("Unsupported side panel call: \(call)")
        }
        return nil
    }

    private func check(_ path: String?, context: WKWebExtensionContext) throws {
        guard let path, ownPage(path, of: context) == nil else { return }
        throw CallError("Invalid path: \(path). A side panel must be one of the extension’s own pages.")
    }
}

extension ExtensionSidePanel: UIPopoverPresentationControllerDelegate {
    nonisolated func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        MainActor.assumeIsolated {
            // Swiped away. Another may have opened by now.
            guard let page, page.navigationController === presentationController.presentedViewController else { return }
            self.page = nil
            openID = nil
            if setAside(page) { hide(page) }
        }
    }
}

/// The page of the open panel.
@MainActor
final class SidePanelPage: UIViewController {
    let extensionID: String
    let webView: WKWebView
    /// The page asked for last. It may have gone on to another by itself.
    private(set) var address: URL
    /// The tab it's for, when it isn't for all.
    var tabID: UUID?
    var sawIncognito = false
    /// How far down it was, until it's back on screen.
    private var scrolled: CGFloat?
    /// What the user said to it about the camera and the microphone, while it's open.
    private var captureAnswers: [WKMediaCaptureType: Bool] = [:]

    init(extensionID: String, address: URL, configuration: WKWebViewConfiguration) {
        self.extensionID = extensionID
        self.address = address
        ExtensionExternalMessaging.shared.attach(configuration.userContentController)
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(nibName: nil, bundle: nil)
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.load(URLRequest(url: address))
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        setContentScrollView(webView.scrollView)
        comeBack()
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { _ in ExtensionSidePanel.shared.close() })
    }

    func load(_ url: URL) {
        address = url
        webView.load(URLRequest(url: url))
    }

    /// Goes on out of sight, in the window behind everything: off it, WebKit takes the page for hidden and slows it down.
    func goBehind() {
        guard let root = (webView.window ?? UIApplication.shared.mainWindow)?.rootViewController?.view else { return }
        webView.endEditing(true)
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        // Nobody would know it's still listening.
        webView.setMicrophoneCaptureState(.none)
        webView.setCameraCaptureState(.none)
        let size = webView.bounds.size
        webView.autoresizingMask = []
        root.insertSubview(webView, at: 0)
        webView.frame = CGRect(origin: CGPoint(x: 0, y: root.safeAreaInsets.top), size: size.width > 0 ? size : CGSize(width: root.bounds.width, height: root.bounds.height / 2))
    }

    /// Back in its own view, scrolled to where it was: the bar over it takes room it didn't out of sight.
    func comeBack() {
        let scroller = webView.scrollView
        scrolled = webView.superview == nil ? nil : scroller.contentOffset.y + scroller.adjustedContentInset.top
        webView.isUserInteractionEnabled = true
        webView.accessibilityElementsHidden = false
        webView.frame = view.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(webView)
    }

    private func keepPlace() {
        guard let scrolled else { return }
        webView.scrollView.contentOffset.y = scrolled - webView.scrollView.adjustedContentInset.top
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        keepPlace()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        keepPlace()
        scrolled = nil
    }

    /// Nothing of it goes on.
    func end() {
        if webView.superview !== viewIfLoaded { webView.removeFromSuperview() }
        ExtensionExternalMessaging.shared.pageGone(webView)
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    private var isOnScreen: Bool { ExtensionSidePanel.shared.page === self && view.window != nil }

    private func openTab(_ url: URL) {
        // The page is behind the sheet if that's all the way up.
        if let sheet = navigationController?.popoverPresentationController?.adaptiveSheetPresentationController {
            sheet.animateChanges { sheet.selectedDetentIdentifier = .medium }
        }
        ExtensionManager.shared.browser?.showPage(url)
    }
}

extension SidePanelPage: WKNavigationDelegate, WKUIDelegate {
    /// Only its extension's own pages, as in Chrome. A link to a website opens in a tab.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, action.targetFrame?.isMainFrame ?? true else { return .allow }
        let manager = ExtensionManager.shared
        if ExtensionManager.isExtensionPage(url) {
            guard let own = manager.contexts[extensionID] else { return .cancel }
            return manager.context(forPage: url) === own ? .allow : .cancel
        }
        if ["about", "blob", "data"].contains(url.scheme ?? "") { return .allow }
        // With no frame to go to, `createWebViewWith` is asked next.
        if action.targetFrame != nil, ["http", "https"].contains(url.scheme ?? "") { openTab(url) }
        return action.targetFrame == nil ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["http", "https"].contains(url.scheme ?? "") || ExtensionManager.shared.context(forPage: url)?.uniqueIdentifier == extensionID {
            openTab(url)
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { load(address) }

    func webViewDidClose(_ webView: WKWebView) { ExtensionSidePanel.shared.closed(self) }

    private func ask(_ message: String, cancel: String? = "Cancel", fields: [Prompt.Field] = []) async -> PromptResult? {
        guard isOnScreen else { return nil }
        let manager = ExtensionManager.shared
        return await PromptPresenter.ask(Prompt(
            icon: manager.record(extensionID).flatMap(manager.icon), symbol: "puzzlepiece.extension.fill",
            title: "\(manager.record(extensionID)?.name ?? "The extension") says", message: message, confirmTitle: "OK", cancelTitle: cancel, fields: fields))
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        _ = await ask(message, cancel: nil)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await ask(message)?.confirmed ?? false
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        let result = await ask(prompt, fields: [Prompt.Field(placeholder: "", text: defaultText ?? "")])
        return result?.confirmed == true ? result?.fields.first ?? "" : nil
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
                 type: WKMediaCaptureType) async -> WKPermissionDecision {
        // A website in a frame of the panel isn't the extension, and the card names that.
        guard isOnScreen, let base = ExtensionManager.shared.contexts[extensionID]?.baseURL, origin.host == base.host() else { return .deny }
        if let answer = captureAnswers[type] { return answer ? .grant : .deny }
        let manager = ExtensionManager.shared
        let what = switch type {
        case .camera: "camera"
        case .microphone: "microphone"
        default: "camera and microphone"
        }
        let allowed = await PromptPresenter.present(Prompt(
            icon: manager.record(extensionID).flatMap(manager.icon), symbol: type == .microphone ? "mic.fill" : "video.fill",
            title: "Let \(manager.record(extensionID)?.name ?? "the extension") use the \(what)?",
            message: "Its side panel is asking.", confirmTitle: "Allow", cancelTitle: "Don’t Allow"))
        captureAnswers[type] = allowed
        return allowed ? .grant : .deny
    }
}
