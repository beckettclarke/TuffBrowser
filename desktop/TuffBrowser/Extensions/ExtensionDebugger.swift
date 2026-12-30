import AppKit
import WebKit

/// `chrome.debugger`: the part of Chrome's DevTools protocol that extensions drive pages with
/// (browser agents such as TuffAgent, test recorders, automation). WebKit has no DevTools protocol
/// for extensions, so Tuff answers the commands itself, for tabs:
///
/// - `Input.*`: real AppKit mouse and key events handed to the tab's web view, so the page gets
///   trusted events as it does from Chrome. Text and editing commands (`insertText`, a key's
///   `commands`) go through WebKit's own editing commands.
/// - `Runtime.evaluate`: runs in the page's world. Script from the browser isn't bound by the
///   page's CSP, as in Chrome.
/// - `Page.*`: the page's dialogs (`javascriptDialogOpening`, `handleJavaScriptDialog`), load
///   events, navigation and screenshots.
/// - `Network.*`: requests as WebKit's resource-load delegate reports them (private API, the one
///   Safari's own tools use), only while an extension has the domain enabled.
/// - Drags: with `Input.setInterceptDrags`, a drag the page starts is handed to the extension
///   (`Input.dragIntercepted`) and played back with `Input.dispatchDragEvent`. Without it, a drag
///   begun by synthetic input is called off, as CDP mouse events never start a native drag in Chrome.
///
/// Typing needs the keyboard, so while an extension sends input the tab's page is the window's
/// first responder; the keyboard goes back where it was when the extension detaches. Anything
/// else is answered as Chrome answers an unknown method.
final class ExtensionDebugger {
    static let shared = ExtensionDebugger()

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }

        /// A protocol error, which Chrome reports as JSON with a code.
        static func protocolError(_ code: Int, _ message: String, data: String? = nil) -> Failure {
            var object: [String: Any] = ["code": code, "message": message]
            if let data { object["data"] = data }
            let json = (try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) }
            return Failure(json ?? message)
        }
        static func notFound(_ method: String) -> Failure { protocolError(-32601, "'\(method)' wasn't found") }
        static func invalid(_ detail: String) -> Failure { protocolError(-32602, "Invalid parameters", data: detail) }
        static func server(_ message: String) -> Failure { protocolError(-32000, message) }
    }

    final class Session {
        let extensionID: String
        /// The extension's id for the tab (WebKit's), which events carry.
        let tabID: Int
        weak var tab: Tab?
        var pageEvents = false
        /// Watches the tab's requests; `networkEvents` says whether they're sent on.
        var network: NetworkObserver?
        var networkEvents = false
        var runtimeEvents = false
        var console: ConsoleWatch?
        var trace: DebuggerTrace?
        /// See `ScriptContext`; number 1 is the page's own.
        var contexts: [Int: ScriptContext] = [:]
        var nextContext = 2
        /// Set for a session that isn't an extension's: where its events go, and who says whether a file may be uploaded.
        var sink: ((String, [String: Any]) -> Void)?
        var approveUpload: (([URL], String) async -> Bool)?
        var lastUse = Date()
        var waitsForIdle = false
        var interceptDrags = false
        /// Enter was pressed with `rawKeyDown`, which did what Enter does: the `char` that follows is the same press.
        var enterIsDown = false
        /// The `rawKeyDown` being handled, which takes a few steps, and the input that came after it, which waits its turn.
        var rawKey: NSEvent?
        var inputWaiting: [() -> Void] = []
        /// Whether `Target.setDiscoverTargets` is enabled.
        var discoverTargets = false
        /// Active `Fetch.enable` script message handler for this session.
        var fetchHandler: FetchMessageHandler?
        /// Active JS `Debugger.enable` state backed by WebKit's headless `_WKInspector` frontend.
        var jsDebuggerEnabled = false
        var jsDebuggerOpenedInspector = false
        var jsDebuggerEnabledExtras = false
        var jsDebuggerHandler: FetchMessageHandler?
        weak var jsDebuggerFrontend: WKWebView?
        /// Whether `Emulation.setFocusEmulationEnabled` is turned on for this session.
        var focusEmulation = false
        /// Off-screen window keeping a background tab's web view alive, unthrottled and able to
        /// take real AppKit mouse / key / drag events without activating the tab or stealing focus.
        var backingWindow: DebuggerBackingWindow?
        /// The keyboard's owner before the page took it, to give it back on detach.
        weak var keyboardBefore: NSResponder?
        var tookKeyboard = false
        /// Answers the page's open dialog (`Page.handleJavaScriptDialog`).
        var answerDialog: ((Bool, String?) -> Void)?

        init(extensionID: String, tabID: Int, tab: Tab) {
            self.extensionID = extensionID
            self.tabID = tabID
            self.tab = tab
        }
    }

    private var sessions: [Session] = []
    /// Extensions whose control of tabs was shown this launch.
    private var announced: Set<String> = []
    /// Most recently observed full content-area size of the main browser window, used to size
    /// off-screen backing windows so CSS viewport coordinates match 1:1.
    private var lastViewportSize: NSSize = .zero

    // MARK: Synthetic events

    /// Key-downs Tuff made, until WebKit is done with them. WebKit hands a key the page didn't
    /// handle back to the app (`NSApp.sendEvent`); those are kept from Tuff's menus and noted here.
    private static var pendingKeys: [NSEvent] = []
    private static var unhandledKeys: [NSEvent] = []
    /// The latest mouse-downs Tuff made, to tell its own clicks from the user's.
    private static var recentMouseDowns: [NSEvent] = []
    private static var eventNumber = 1

    /// From `TuffApplication.sendEvent`: true for a synthetic key the page didn't handle, which
    /// must not reach Tuff's menus (⌘T, ⌘W…) as Chrome's CDP keys never reach Chrome's.
    static func swallowsReturnedKey(_ event: NSEvent) -> Bool {
        guard !pendingKeys.isEmpty, event.type == .keyDown, let index = pendingKeys.firstIndex(where: { $0 === event }) else { return false }
        unhandledKeys.append(pendingKeys.remove(at: index))
        return true
    }

    /// When the context menu a synthetic right-click asks for is expected by (WebKit opens it a
    /// moment later, with an event of its own).
    private static var contextMenuDue: TimeInterval = 0

    /// From `TuffWebView.willOpenMenu`: true for the menu of an extension's right-click, which
    /// isn't shown (the page still gets its `contextmenu` event); it would wait on screen for the
    /// user and hold up every event after it.
    static func takesContextMenu() -> Bool {
        guard contextMenuDue > ProcessInfo.processInfo.systemUptime else { return false }
        contextMenuDue = 0
        return true
    }

    /// Whether `event` is a mouse-down Tuff made for an extension (a native drag it starts goes
    /// to the extension or is called off).
    static func isSynthetic(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return recentMouseDowns.contains { $0 === event }
    }

    var isActive: Bool { !sessions.isEmpty }
    func isDebugging(_ tab: Tab) -> Bool { sessions.contains { $0.tab === tab } }
    func isDebugging(extensionID: String) -> Bool { sessions.contains { $0.extensionID == extensionID } }
    var backingWindowCount: Int { sessions.compactMap(\.backingWindow).count }

    // MARK: attach / detach / getTargets

    /// Whether `context` may debug `url` in `tab`. Internal pages (`tuff://`) and other
    /// extensions' pages are never debuggable; normal web URLs require host access.
    static func canAccess(url: URL?, tab: Tab?, context: WKWebExtensionContext) -> Bool {
        if InternalPage.isInternal(url) { return false }
        if ExtensionManager.isExtensionPage(url) {
            return ExtensionManager.shared.context(forPage: url) === context
        }
        guard let url else { return true }
        if url.scheme?.lowercased() == "about" { return true }
        return context.hasAccess(to: url, in: tab)
    }

    /// Schemes `Page.navigate` may load: web pages and `about:blank` only (never `tuff://`,
    /// `file://`, `javascript:`, or extension schemes).
    static func isNavigableURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "http" || scheme == "https" { return true }
        return url.absoluteString.lowercased() == "about:blank"
    }

    private func verifyAccess(for session: Session, context: WKWebExtensionContext) throws {
        guard let tab = session.tab else { throw Failure.server("The tab isn’t loaded.") }
        for candidate in [tab.webView?.url, tab.url, tab.pendingURL].compactMap({ $0 }) {
            guard Self.canAccess(url: candidate, tab: tab, context: context) else {
                end(session, reason: "target_closed")
                throw Failure("Cannot access contents of url \"\(candidate.absoluteString)\".")
            }
        }
    }

    func attach(_ args: [String: Any], tab: Tab?, context: WKWebExtensionContext) throws {
        let extensionID = context.uniqueIdentifier
        guard let tabID = args["tabId"] as? Int else { throw Failure("A tab id is required.") }
        if let version = args["version"] as? String, version.split(separator: ".").first != "1" {
            throw Failure("Requested protocol version is not supported: \(version).")
        }
        guard let tab, let browser = tab.browser, !browser.isPrivate else { throw Failure("No tab with given id \(tabID).") }
        if sessions.contains(where: { $0.tab === tab }) {
            throw Failure("Another debugger is already attached to the tab with id: \(tabID).")
        }
        for candidate in [tab.webView?.url, tab.url, tab.pendingURL].compactMap({ $0 }) {
            if InternalPage.isInternal(candidate) || (ExtensionManager.isExtensionPage(candidate) && ExtensionManager.shared.context(forPage: candidate) !== context) {
                throw Failure("Cannot access a \(candidate.scheme ?? "browser"):// URL.")
            }
            guard Self.canAccess(url: candidate, tab: tab, context: context) else {
                throw Failure("Cannot access contents of url \"\(candidate.absoluteString)\". Extension manifest must request permission to access this host.")
            }
        }
        let session = Session(extensionID: extensionID, tabID: tabID, tab: tab)
        sessions.append(session)
        if let webView = tab.webView { ensureHosted(session, webView: webView) }
        if announced.insert(extensionID).inserted {
            let name = ExtensionManager.shared.records.first { $0.id == extensionID }?.name ?? "An extension"
            browser.show(Toast(symbol: "cursorarrow.rays", text: "\(name) is controlling this tab"))
        }
    }

    func detach(_ args: [String: Any], context: WKWebExtensionContext) throws {
        let session = try session(args, context: context)
        end(session)
    }

    /// A window's tabs, for an extension; one it has hold of itself carries its ID, so it can tell a hold of its own from before
    /// (its panel was opened again, say) from another extension's.
    func targets(for context: WKWebExtensionContext, in browser: BrowserState) -> [[String: Any]] {
        guard !browser.isPrivate else { return [] }
        return browser.allTabs.enumerated().map { index, tab in
            let session = sessions.first { $0.tab === tab }
            var target: [String: Any] = [
                "type": "page", "id": tab.id.uuidString, "tabIndex": index, "title": tab.title,
                "url": tab.url?.absoluteString ?? "", "attached": session != nil,
            ]
            if let session, session.extensionID == context.uniqueIdentifier { target["extensionId"] = session.extensionID }
            return target
        }
    }

    private func session(_ args: [String: Any], context: WKWebExtensionContext) throws -> Session {
        let tabID = args["tabId"] as? Int ?? -1
        return try session(tabID: tabID, extensionID: context.uniqueIdentifier)
    }

    private func session(tabID: Int, extensionID: String) throws -> Session {
        guard let session = sessions.first(where: { $0.extensionID == extensionID && $0.tabID == tabID }) else {
            throw Failure("Debugger is not attached to the tab with id: \(tabID).")
        }
        return session
    }

    func session(for webView: WKWebView) -> Session? {
        sessions.first { $0.tab?.webView === webView }
    }

    private func end(_ session: Session, reason: String? = nil) {
        sessions.removeAll { $0 === session }
        session.answerDialog = nil
        let webView = session.tab?.webView
        if let webView, session.network != nil { TabResourceLoadHub.setDebuggerObserver(nil, on: webView) }
        session.network = nil
        session.console?.stop()
        session.console = nil
        session.trace = nil
        if session.fetchHandler != nil { disableFetchInterception(session: session, webView: webView) }
        if session.jsDebuggerEnabled || session.jsDebuggerOpenedInspector || session.jsDebuggerHandler != nil {
            disableJSDebugger(session: session, webView: webView)
        }
        session.discoverTargets = false
        session.focusEmulation = false
        releaseBackingWindow(for: session, webView: webView, restoreOcclusion: true)
        if let webView { giveKeyboardBack(session, webView) }
        if let reason {
            ExtensionEventPush.shared.emit("debugger.onDetach", args: [["tabId": session.tabID], reason], to: session.extensionID)
        }
    }

    func tabClosed(_ tab: Tab) {
        for session in sessions where session.discoverTargets {
            sendEvent(session, "Target.targetDestroyed", ["targetId": tab.id.uuidString])
        }
        for session in sessions where session.tab === tab || session.tab == nil { end(session, reason: "target_closed") }
    }

    func extensionUnloaded(_ id: String) {
        for session in sessions where session.extensionID == id { end(session) }
        announced.remove(id)
    }

    /// Test-only entrypoints so unit tests can drive `ExtensionDebugger` without a live
    /// `WKWebExtensionContext`.
    func attachForTesting(tab: Tab, tabID: Int, extensionID: String = "test-ext") throws {
        if sessions.contains(where: { $0.tab === tab }) {
            throw Failure("Another debugger is already attached to the tab with id: \(tabID).")
        }
        let session = Session(extensionID: extensionID, tabID: tabID, tab: tab)
        sessions.append(session)
        if let webView = tab.webView { ensureHosted(session, webView: webView) }
    }

    func detachForTesting(tabID: Int, extensionID: String = "test-ext") throws {
        let session = try session(tabID: tabID, extensionID: extensionID)
        end(session)
    }

    func sendCommandForTesting(
        tabID: Int, extensionID: String = "test-ext", method: String, params: [String: Any] = [:],
        finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void
    ) throws {
        let session = try session(tabID: tabID, extensionID: extensionID)
        try executeCommand(method: method, params: params, session: session, finish: finish, fail: fail)
    }

    // MARK: Programs (`tuff`)

    /// A program's hold on a tab, made as it's first needed. It ends when unused for a while. `limited`: no Incognito, nor Tuff's own pages.
    @MainActor private func programSession(for tab: Tab, program: ControlProgram, limited: Bool) throws -> Session {
        let owner = "program " + program.id
        if limited, tab.browser?.isPrivate == true || InternalPage.isInternal(tab.webView?.url ?? tab.url) { throw Failure("That takes full access.") }
        let session: Session
        if let own = sessions.first(where: { $0.tab === tab && $0.extensionID == owner }) {
            session = own
        } else {
            if let other = sessions.first(where: { $0.tab === tab }) {
                let name = ExtensionManager.shared.records.first { $0.id == other.extensionID }?.name ?? "Something else"
                throw Failure("\(name) is using that tab.")
            }
            let webView = tab.wake()
            session = Session(extensionID: owner, tabID: -1, tab: tab)
            session.sink = { _, _ in }
            // The program's access was asked about already, with the files' names.
            session.approveUpload = { _, _ in true }
            sessions.append(session)
            ensureHosted(session, webView: webView)
            if !TestCopy.isActive, announced.insert(owner).inserted {
                tab.browser?.show(Toast(symbol: "terminal", text: "\(program.name) is controlling Tuff"))
            }
        }
        session.lastUse = Date()
        endWhenIdle(session)
        return session
    }

    private func endWhenIdle(_ session: Session) {
        guard !session.waitsForIdle else { return }
        session.waitsForIdle = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self, weak session] in
            guard let self, let session, self.sessions.contains(where: { $0 === session }) else { return }
            session.waitsForIdle = false
            let patience: TimeInterval = session.trace != nil || session.runtimeEvents ? 1800 : 60
            if Date().timeIntervalSince(session.lastUse) >= patience { self.end(session) } else { self.endWhenIdle(session) }
        }
    }

    @MainActor
    func run(_ method: String, _ params: [String: Any], in tab: Tab, program: ControlProgram, limited: Bool) async throws -> Any? {
        // A picture of a tab an extension is using doesn't get in its way.
        let lends = ["Page.captureScreenshot", "Runtime.evaluate", "Tuff.waitForSettled"].contains(method)
        let other = lends && !limited ? sessions.first { $0.tab === tab && $0.sink == nil } : nil
        let session = try other ?? programSession(for: tab, program: program, limited: limited)
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try executeCommand(method: method, params: params, session: session, finish: { continuation.resume(returning: $0) }, fail: { continuation.resume(throwing: $0) })
            } catch { continuation.resume(throwing: error) }
        }
    }

    /// Passes on what a page writes to its console, its errors and its failed requests. True if it wasn't already.
    @MainActor
    func listen(to tab: Tab, program: ControlProgram, _ hear: @escaping (String, String) -> Void) async throws -> Bool {
        let session = try programSession(for: tab, program: program, limited: InternalPage.isInternal(tab.url))
        guard !session.runtimeEvents, let webView = tab.webView else { return false }
        session.networkEvents = true
        var addresses: [String: String] = [:]
        session.sink = { method, params in
            let id = params["requestId"] as? String ?? ""
            switch method {
            case "Runtime.consoleAPICalled":
                let words = (params["args"] as? [[String: Any]] ?? []).map { ControlCommands.written($0["value"]) }
                hear(words.joined(separator: " "), params["type"] as? String ?? "log")
            case "Runtime.exceptionThrown":
                let details = params["exceptionDetails"] as? [String: Any]
                hear("\((details?["exception"] as? [String: Any])?["description"] as? String ?? "") at \(details?["url"] as? String ?? "")", "error")
            case "Network.requestWillBeSent": addresses[id] = (params["request"] as? [String: Any])?["url"] as? String
            case "Network.responseReceived":
                let response = params["response"] as? [String: Any]
                if let status = response?["status"] as? Int, status >= 400 { hear("\(status) \(response?["url"] as? String ?? "")", "request") }
            case "Network.loadingFinished": addresses[id] = nil
            case "Network.loadingFailed": hear("\(params["errorText"] as? String ?? "failed") \(addresses.removeValue(forKey: id) ?? "")", "request")
            default: break
            }
        }
        watchNetwork(session, webView: webView)
        await withCheckedContinuation { continuation in enableRuntime(session, webView: webView) { continuation.resume() } }
        return true
    }

    func endProgramSessions(of id: String? = nil) {
        for session in sessions where session.sink != nil && (id == nil || session.extensionID == "program " + (id ?? "")) { end(session) }
    }

    // MARK: Background tab hosting

    /// True when `webView` belongs to a debugger-attached tab that is not currently showing on
    /// screen in its browser window and therefore should live in an off-screen backing window.
    func needsBackgroundHost(_ webView: WKWebView) -> Bool {
        guard let session = session(for: webView), let tab = session.tab else { return false }
        return !(tab.browser?.isOnScreen(tab) ?? false)
    }

    /// Called by `WebStackView` when an outgoing debugger-attached web view leaves the browser
    /// window, moving it straight into its off-screen backing window without going windowless.
    func hostInBackground(_ webView: WKWebView, viewportSize: NSSize? = nil) {
        guard let session = session(for: webView) else { return }
        hostInBackground(session, webView: webView, viewportSize: viewportSize)
    }

    /// Called by `WebStackView` when a tab comes back onto screen: brackets reparenting into the
    /// browser window so WebKit doesn't report a transient windowless state, then tears down the
    /// temporary backing window.
    func returningToScreen(_ webView: WKWebView, attach: () -> Void) {
        guard let session = session(for: webView), let backing = session.backingWindow else {
            attach()
            return
        }
        session.backingWindow = nil
        if webView.window === backing {
            Self.deferWindowChange(webView) {
                attach()
            }
            if !session.focusEmulation {
                Self.setWindowOcclusionDetectionEnabled(true, on: webView)
            }
            backing.tearDown(detaching: nil)
        } else {
            attach()
            backing.tearDown(detaching: webView)
        }
    }

    /// Called from `Tab.tearDownWebView()` so a tab sleeping or recreating its web view never
    /// leaves an orphaned backing window behind.
    func webViewWillTearDown(_ webView: WKWebView) {
        for session in sessions where session.backingWindow != nil && (session.tab?.webView === webView || webView.window === session.backingWindow) {
            releaseBackingWindow(for: session, webView: webView, restoreOcclusion: true)
        }
    }

    /// Keeps the backing windows of a browser window's background tabs matched to its content area size.
    func updateViewportSize(_ size: NSSize, of browser: BrowserState) {
        guard size.width > 0, size.height > 0 else { return }
        if browser === BrowserState.shared { lastViewportSize = size }
        for session in sessions where session.tab?.browser === browser {
            guard let backing = session.backingWindow else { continue }
            backing.resize(to: size)
            if let webView = session.tab?.webView, webView.superview === backing.contentView {
                webView.frame = NSRect(origin: .zero, size: size)
            }
        }
    }

    private func ensureHosted(_ session: Session, webView: WKWebView) {
        guard let tab = session.tab else { return }
        let onScreen = tab.browser?.isOnScreen(tab) ?? false
        if !onScreen || webView.window == nil {
            hostInBackground(session, webView: webView)
        }
    }

    private func hostInBackground(_ session: Session, webView: WKWebView, viewportSize: NSSize? = nil) {
        let size = resolvedViewportSize(explicit: viewportSize, webView: webView, tab: session.tab)
        let backing: DebuggerBackingWindow
        if let existing = session.backingWindow {
            backing = existing
            backing.resize(to: size)
        } else {
            backing = DebuggerBackingWindow(size: size)
            session.backingWindow = backing
        }
        // Any saved main-window responder belonged to the browser window before the tab left it.
        if session.tookKeyboard {
            session.tookKeyboard = false
            session.keyboardBefore = nil
        }
        Self.setWindowOcclusionDetectionEnabled(false, on: webView)
        if webView.superview !== backing.contentView {
            Self.deferWindowChange(webView) {
                webView.frame = NSRect(origin: .zero, size: size)
                webView.autoresizingMask = [.width, .height]
                webView.appearance = NSApp.effectiveAppearance
                webView.isHidden = false
                webView.alphaValue = 1
                backing.contentView?.addSubview(webView)
                backing.pretendKey = true
                backing.makeFirstResponder(session.focusEmulation ? webView : nil)
            }
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: backing)
            backing.needsActivitySync = true
        } else {
            if webView.frame.size != size { webView.frame = NSRect(origin: .zero, size: size) }
            webView.isHidden = false
            webView.alphaValue = 1
            if !backing.pretendKey {
                backing.pretendKey = true
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: backing)
                backing.needsActivitySync = true
            }
            if session.focusEmulation, backing.firstResponder !== webView {
                backing.makeFirstResponder(webView)
                backing.needsActivitySync = true
            }
        }
    }

    private func releaseBackingWindow(for session: Session, webView: WKWebView?, restoreOcclusion: Bool) {
        if restoreOcclusion, let webView {
            Self.setWindowOcclusionDetectionEnabled(true, on: webView)
        }
        guard let backing = session.backingWindow else { return }
        session.backingWindow = nil
        backing.tearDown(detaching: webView)
    }

    private func resolvedViewportSize(explicit: NSSize?, webView: WKWebView, tab: Tab?) -> NSSize {
        if let explicit, explicit.width > 0, explicit.height > 0 { return explicit }
        if let live = WebStackView.viewportSize(for: tab?.browser) { return live }
        if lastViewportSize.width > 0, lastViewportSize.height > 0 { return lastViewportSize }
        if webView.bounds.width > 0, webView.bounds.height > 0 { return webView.bounds.size }
        return NSSize(width: 1024, height: 768)
    }

    private static func backingScaleFactor(for webView: WKWebView, tab: Tab?) -> Double {
        if webView.window is DebuggerBackingWindow {
            return Double(tab?.browser?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        }
        return Double(webView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    private func withSyncedActivity(_ webView: WKWebView, _ body: @escaping () -> Void) {
        if let backing = webView.window as? DebuggerBackingWindow, backing.needsActivitySync {
            backing.needsActivitySync = false
            Self.afterActivityStateUpdate(webView, body)
        } else {
            body()
        }
    }

    /// Optional test hook to observe CDP events emitted by `ExtensionDebugger`.
    var testEventSink: ((Int, String, [String: Any]) -> Void)?

    func sendEvent(_ session: Session, _ method: String, _ params: [String: Any]) {
        if let sink = testEventSink {
            sink(session.tabID, method, params)
            return
        }
        if let sink = session.sink { return sink(method, params) }
        ExtensionEventPush.shared.emit("debugger.onEvent", args: [["tabId": session.tabID], method, params], to: session.extensionID)
    }

    private func send(_ session: Session, _ method: String, _ params: [String: Any]) {
        sendEvent(session, method, params)
    }

    // MARK: sendCommand

    func sendCommand(_ args: [String: Any], context: WKWebExtensionContext, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) throws {
        let session = try session(args, context: context)
        try verifyAccess(for: session, context: context)
        let method = args["method"] as? String ?? ""
        let params = args["params"] as? [String: Any] ?? [:]
        try executeCommand(method: method, params: params, session: session, context: context, finish: finish, fail: fail)
    }

    private func executeCommand(
        method: String, params: [String: Any], session: Session, context: WKWebExtensionContext? = nil,
        finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void
    ) throws {
        guard let tab = session.tab, let webView = tab.webView else { throw Failure.server("The tab isn’t loaded.") }
        if method != "Page.bringToFront" {
            ensureHosted(session, webView: webView)
        }
        let finish = traced(method, params, session: session, webView: webView, finish)
        let done: () -> Void = { finish([String: Any]()) }
        switch method {
        case "Input.dispatchMouseEvent":
            try inTurn(session, fail) { try self.dispatchMouse(params, session: session, webView: webView, done: done) }
        case "Input.dispatchKeyEvent":
            try inTurn(session, fail) { try self.dispatchKey(params, session: session, webView: webView, done: done) }
        case "Input.insertText":
            guard let text = params["text"] as? String else { throw Failure.invalid("text: string value expected") }
            try inTurn(session, fail) {
                self.takeKeyboard(session, webView)
                Self.editCommand(webView, "InsertText", text, done)
            }
        case "Input.setInterceptDrags":
            session.interceptDrags = params["enabled"] as? Bool ?? false
            done()
        case "Input.dispatchDragEvent":
            try dispatchDrag(params, webView: webView, done: done)
        case "Input.setIgnoreInputEvents":
            done()

        case "Runtime.evaluate":
            try evaluate(params, webView: webView, finish: finish, fail: fail)
        case "Runtime.enable":
            enableRuntime(session, webView: webView, done: done)
        case "Runtime.disable":
            session.runtimeEvents = false
            if session.trace == nil {
                session.console?.stop()
                session.console = nil
            }
            done()
        case "Runtime.runIfWaitingForDebugger", "Log.enable", "Log.disable",
             "DOM.enable", "DOM.disable", "Page.setLifecycleEventsEnabled":
            done()

        case "Emulation.setFocusEmulationEnabled":
            setFocusEmulation(params["enabled"] as? Bool ?? false, session: session, webView: webView, done: done)

        case "Page.enable":
            session.pageEvents = true
            done()
        case "Page.disable":
            session.pageEvents = false
            done()
        case "Page.handleJavaScriptDialog":
            guard let answer = session.answerDialog else { throw Failure.server("No dialog is showing") }
            session.answerDialog = nil
            answer(params["accept"] as? Bool ?? false, params["promptText"] as? String)
            done()
        case "Page.navigate":
            guard let string = params["url"] as? String, let url = URL(string: string), url.scheme != nil else {
                throw Failure.invalid("url: a URL is required")
            }
            guard Self.isNavigableURL(url) else {
                throw Failure("Cannot navigate to a \(url.scheme ?? "non-web"):// URL.")
            }
            if let context, !Self.canAccess(url: url, tab: tab, context: context) {
                throw Failure("Cannot access contents of url \"\(url.absoluteString)\". Extension manifest must request permission to access this host.")
            }
            tab.load(url, byExtension: true)
            finish(["frameId": Self.mainFrameID, "loaderId": UUID().uuidString])
        case "Page.reload":
            tab.reload(fromOrigin: params["ignoreCache"] as? Bool == true)
            done()
        case "Page.bringToFront":
            (tab.browser ?? BrowserState.shared).select(tab)
            done()
        case "Page.captureScreenshot":
            if params["captureBeyondViewport"] as? Bool == true {
                Task { @MainActor in
                    do {
                        let (image, scale) = try await captureBeyondViewport(params, session: session, webView: webView, scale: Self.backingScaleFactor(for: webView, tab: tab))
                        let jpeg = ["jpeg", "webp"].contains(params["format"] as? String ?? "png")
                        guard let data = ExtensionPageCapture.encode(image, scale: scale, jpeg: jpeg, quality: (params["quality"] as? NSNumber)?.doubleValue ?? 80) else {
                            throw Failure.server("Unable to capture screenshot")
                        }
                        finish(["data": data.base64EncodedString()])
                    } catch { fail(error) }
                }
            } else {
                captureScreenshot(params, session: session, webView: webView, finish: finish, fail: fail)
            }
        case "Tuff.waitForSettled":
            Task { @MainActor in
                do { finish(try await waitForSettled(params, session: session, webView: webView)) } catch { fail(error) }
            }
        case "Tuff.startTrace":
            startTrace(params, session: session, webView: webView, done: done)
        case "Tuff.stopTrace":
            guard let trace = session.trace else { throw Failure.server("No trace was started") }
            session.trace = nil
            finish(["events": trace.finished()])
        case "Page.createIsolatedWorld":
            createIsolatedWorld(params, session: session, webView: webView, finish: finish, fail: fail)
        case "Page.getLayoutMetrics":
            layoutMetrics(webView, finish: finish, fail: fail)
        case "Page.getFrameTree":
            frameTree(for: webView, finish: finish)
        // Nothing to turn off or cancel: no service worker is bypassed (WebKit has no such switch),
        // screencasts are only a keep-alive Claude uses for background tabs outside macOS, and
        // synthetic input never starts a native drag.
        case "Network.setBypassServiceWorker", "Input.cancelDragging", "Page.startScreencast", "Page.stopScreencast":
            done()

        case "Network.enable":
            session.networkEvents = true
            watchNetwork(session, webView: webView)
            done()
        case "Network.disable":
            session.networkEvents = false
            if session.trace == nil {
                if session.network != nil { TabResourceLoadHub.setDebuggerObserver(nil, on: webView) }
                session.network = nil
            }
            done()

        case "Browser.getVersion":
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            finish([
                "protocolVersion": "1.3", "product": "Tuff/\(version)", "revision": "",
                "userAgent": webView.customUserAgent ?? "", "jsVersion": "",
            ])

        default:
            if try executeExtendedCommand(method: method, params: params, session: session, tab: tab, webView: webView, finish: finish, fail: fail) {
                return
            }
            throw Failure.notFound(method)
        }
    }

    static let mainFrameID = "main"

    // MARK: Focus & keyboard

    private func setFocusEmulation(_ enabled: Bool, session: Session, webView: WKWebView, done: @escaping () -> Void) {
        session.focusEmulation = enabled
        if enabled { Self.setWindowOcclusionDetectionEnabled(false, on: webView) }
        if let backing = session.backingWindow, webView.window === backing {
            if !backing.pretendKey {
                backing.pretendKey = true
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: backing)
            }
            backing.makeFirstResponder(enabled ? webView : nil)
            backing.needsActivitySync = false
            Self.afterActivityStateUpdate(webView, done)
            return
        }
        if enabled {
            takeKeyboard(session, webView)
        } else {
            Self.setWindowOcclusionDetectionEnabled(true, on: webView)
            giveKeyboardBack(session, webView)
        }
        Self.afterActivityStateUpdate(webView, done)
    }

    /// The page takes the keyboard, as a click on it would. For a background tab in a backing
    /// window, only the backing window's first responder changes — the user's browser window and
    /// active tab keep their keyboard focus untouched.
    func takeKeyboard(_ session: Session, _ webView: WKWebView) {
        guard let window = webView.window else { return }
        if let backing = window as? DebuggerBackingWindow {
            let responder = backing.firstResponder
            if let view = responder as? NSView, view === webView || view.isDescendant(of: webView) { return }
            backing.makeFirstResponder(webView)
            return
        }
        // In a split view, never steal the browser window's first responder from the user's active side.
        if let tab = session.tab, let browser = tab.browser, window === browser.window, tab !== browser.selectedTab {
            return
        }
        let responder = window.firstResponder
        if let view = responder as? NSView, view === webView || view.isDescendant(of: webView) { return }
        if !session.tookKeyboard {
            session.keyboardBefore = responder
            session.tookKeyboard = true
        }
        window.makeFirstResponder(webView)
    }

    /// On detach: the keyboard goes back where it was, unless the user has moved it since.
    private func giveKeyboardBack(_ session: Session, _ webView: WKWebView) {
        guard session.tookKeyboard, let window = webView.window, !(window is DebuggerBackingWindow),
              let before = session.keyboardBefore,
              let view = window.firstResponder as? NSView, view === webView || view.isDescendant(of: webView) else {
            session.tookKeyboard = false
            session.keyboardBefore = nil
            return
        }
        session.tookKeyboard = false
        session.keyboardBefore = nil
        window.makeFirstResponder(before)
    }

    private func dispatchKey(_ params: [String: Any], session: Session, webView: WKWebView, done: @escaping () -> Void) throws {
        guard let window = webView.window else { throw Failure.server("The tab isn’t showing, so it can’t take input.") }
        let type = params["type"] as? String ?? ""
        guard ["keyDown", "rawKeyDown", "keyUp", "char"].contains(type) else { throw Failure.invalid("type: unknown key event type \(type)") }
        takeKeyboard(session, webView)
        let key = params["key"] as? String ?? ""
        let text = (params["text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if type == "char" {
            guard let text, !(session.enterIsDown && ["\r", "\n"].contains(text)) else { return done() }
            return Self.editCommand(webView, "InsertText", text, done)
        }
        let code = (params["code"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? CDPKeys.code(forKey: key)
        let keyCode = CDPKeys.macKeyCodes[code] ?? 0
        var flags = CDPKeys.modifierFlags(params["modifiers"])

        // A modifier key on its own changes the flags.
        if let modifier = CDPKeys.modifierKeys[key] {
            if type == "keyUp" { flags.remove(modifier) } else { flags.insert(modifier) }
            guard let event = NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode
            ) else { return done() }
            webView.flagsChanged(with: event)
            return Self.afterEvents(webView, keys: true, done)
        }

        let characters = text ?? CDPKeys.characters(forKey: key)
        let unmodified = (params["unmodifiedText"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? characters
        guard let event = NSEvent.keyEvent(
            with: type == "keyUp" ? .keyUp : .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: unmodified,
            isARepeat: params["autoRepeat"] as? Bool ?? false, keyCode: keyCode
        ) else { throw Failure.invalid("key: no key event could be made") }

        if key == "Enter" { session.enterIsDown = type == "rawKeyDown" }
        if type == "keyUp" {
            webView.keyUp(with: event)
            return Self.afterEvents(webView, keys: true, done)
        }
        let commands = params["commands"] as? [String] ?? []
        // As in Chrome, a `rawKeyDown` without text is the key alone: any text comes in a `char` of its own.
        if type == "rawKeyDown", text == nil, key.count == 1 {
            session.rawKey = event
            Self.setTyping(false, in: webView) {
                self.press(event, commands: commands, in: webView) {
                    Self.setTyping(true, in: webView) {
                        self.finishRawKey(event, session)
                        done()
                    }
                }
            }
            // A page that stops at the key (with an `alert`, say) doesn't hold up the rest for good.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.finishRawKey(event, session) }
        } else {
            press(event, commands: commands, in: webView, done: done)
        }
    }

    /// Extensions may send input without waiting for the answers; it still happens in the order it came.
    private func inTurn(_ session: Session, _ fail: @escaping (Error) -> Void, _ work: @escaping () throws -> Void) throws {
        guard session.rawKey != nil else { return try work() }
        session.inputWaiting.append { do { try work() } catch { fail(error) } }
    }

    private func finishRawKey(_ event: NSEvent, _ session: Session) {
        guard session.rawKey === event else { return }
        session.rawKey = nil
        while session.rawKey == nil, !session.inputWaiting.isEmpty { session.inputWaiting.removeFirst()() }
    }

    /// Whether keys type in a page. They're stopped in the page, in every frame: WebKit doesn't always ask the web view what a key types
    /// (not in a field that got the focus a moment ago).
    private static func setTyping(_ types: Bool, in webView: WKWebView, _ done: @escaping () -> Void) {
        let script = types
            ? "if (window.__tuffStopTyping) { removeEventListener('keypress', __tuffStopTyping, true); delete window.__tuffStopTyping; } 0"
            : "if (!window.__tuffStopTyping) { window.__tuffStopTyping = (e) => { e.preventDefault(); e.stopImmediatePropagation(); }; addEventListener('keypress', __tuffStopTyping, true); } 0"
        webView.allFrames { frames in
            let group = DispatchGroup()
            for frame in frames.map({ $0.map(Optional.some) }) ?? [nil] {
                group.enter()
                webView.evaluateJavaScript(script, in: frame, in: .defaultClient) { _ in group.leave() }
            }
            group.notify(queue: .main, execute: done)
        }
    }

    private func press(_ event: NSEvent, commands: [String], in webView: WKWebView, done: @escaping () -> Void) {
        let sendKey = {
            Self.pendingKeys.append(event)
            webView.keyDown(with: event)
            Self.afterEvents(webView, keys: true) {
                Self.pendingKeys.removeAll { $0 === event }
                let unhandled = Self.unhandledKeys.contains { $0 === event }
                Self.unhandledKeys.removeAll { $0 === event }
                // Chrome runs a key's editing commands (⌘A's selectAll on a Mac) unless the page
                // handled the key itself.
                guard !commands.isEmpty else { return done() }
                let runCommands = {
                    Self.editCommands(webView, commands.map { $0.prefix(1).uppercased() + $0.dropFirst() }, done)
                }
                if unhandled { return runCommands() }
                // On macOS 26 WebKit doesn't always repost an unhandled ⌘-key from a backing window
                // back to NSApp.sendEvent; check the DOM event's own defaultPrevented flag instead.
                webView.evaluateJavaScript(
                    "(() => { const fn = window.__tuffKeyNotPrevented; delete window.__tuffKeyNotPrevented; return fn ? fn() : false; })()",
                    in: nil, in: .defaultClient
                ) { result in
                    if case .success(let value) = result, (value as? NSNumber)?.boolValue == true {
                        runCommands()
                    } else {
                        done()
                    }
                }
            }
        }
        guard !commands.isEmpty else { return sendKey() }
        webView.evaluateJavaScript(
            "(() => { let ev = null; window.addEventListener('keydown', e => { ev = e; }, { capture: true, once: true }); window.__tuffKeyNotPrevented = () => ev !== null && !ev.defaultPrevented; })()",
            in: nil, in: .defaultClient
        ) { _ in sendKey() }
    }

    // MARK: Mouse

    private func dispatchMouse(_ params: [String: Any], session: Session, webView: WKWebView, done: @escaping () -> Void) throws {
        guard let window = webView.window else { throw Failure.server("The tab isn’t showing, so it can’t take input.") }
        guard let x = (params["x"] as? NSNumber)?.doubleValue, let y = (params["y"] as? NSNumber)?.doubleValue else {
            throw Failure.invalid("x, y: numbers are required")
        }
        let type = params["type"] as? String ?? ""
        let button = params["button"] as? String ?? "none"
        let buttons = params["buttons"] as? Int ?? 0
        let flags = CDPKeys.modifierFlags(params["modifiers"])
        let clickCount = max(params["clickCount"] as? Int ?? 1, 1)
        let location = Self.windowPoint(x: x, y: y, in: webView)
        let make = { (kind: NSEvent.EventType, pressure: Float) -> NSEvent? in
            Self.eventNumber += 1
            return NSEvent.mouseEvent(
                with: kind, location: location, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: Self.eventNumber,
                clickCount: kind == .mouseMoved || kind.isDrag ? 0 : clickCount, pressure: pressure
            )
        }
        switch type {
        case "mousePressed":
            takeKeyboard(session, webView)
            let kind: NSEvent.EventType = button == "right" ? .rightMouseDown : button == "left" ? .leftMouseDown : .otherMouseDown
            guard let event = make(kind, 1) else { break }
            if kind == .rightMouseDown || flags.contains(.control) { Self.contextMenuDue = ProcessInfo.processInfo.systemUptime + 2 }
            Self.recentMouseDowns.append(event)
            if Self.recentMouseDowns.count > 4 { Self.recentMouseDowns.removeFirst() }
            switch kind {
            case .rightMouseDown: webView.rightMouseDown(with: event)
            case .leftMouseDown: webView.mouseDown(with: event)
            default: webView.otherMouseDown(with: event)
            }
        case "mouseReleased":
            // A drag the page began and the extension didn't play back ends here, dropped nowhere.
            if let drag = pendingDrag, drag.webView === webView { endDrag(operation: []) }
            let kind: NSEvent.EventType = button == "right" ? .rightMouseUp : button == "left" ? .leftMouseUp : .otherMouseUp
            guard let event = make(kind, 0) else { break }
            switch kind {
            case .rightMouseUp: webView.rightMouseUp(with: event)
            case .leftMouseUp: webView.mouseUp(with: event)
            default: webView.otherMouseUp(with: event)
            }
        case "mouseMoved":
            let left = buttons & 1 != 0 || (buttons == 0 && button == "left")
            let right = buttons & 2 != 0 || (buttons == 0 && button == "right")
            let other = buttons & 4 != 0 || (buttons == 0 && button == "middle")
            let kind: NSEvent.EventType = left ? .leftMouseDragged : right ? .rightMouseDragged : other ? .otherMouseDragged : .mouseMoved
            guard let event = make(kind, left || right || other ? 1 : 0) else { break }
            switch kind {
            case .leftMouseDragged: webView.mouseDragged(with: event)
            case .rightMouseDragged: webView.rightMouseDragged(with: event)
            case .otherMouseDragged: webView.otherMouseDragged(with: event)
            default:
                withSyncedActivity(webView) {
                    Self.simulateMouseMove(event, in: webView)
                    Self.settled(webView, done)
                }
                return
            }
        case "mouseWheel":
            let deltaX = (params["deltaX"] as? NSNumber)?.doubleValue ?? 0, deltaY = (params["deltaY"] as? NSNumber)?.doubleValue ?? 0
            guard let event = Self.wheelEvent(deltaX: deltaX, deltaY: deltaY, modifiers: flags, at: location) else { break }
            webView.scrollWheel(with: event)
        default:
            throw Failure.invalid("type: unknown mouse event type \(type)")
        }
        Self.settled(webView, done)
    }

    /// CSS pixels in the page's viewport to the window's coordinates.
    static func windowPoint(x: Double, y: Double, in webView: WKWebView) -> NSPoint {
        let zoom = webView.pageZoom * webView.magnification
        let inView = NSPoint(x: x * zoom, y: webView.isFlipped ? y * zoom : webView.bounds.height - y * zoom)
        return webView.convert(inView, to: nil)
    }

    /// A pixel-precise scroll (what a trackpad sends), as CDP's `mouseWheel` deltas are pixels.
    private static func wheelEvent(deltaX: Double, deltaY: Double, modifiers: NSEvent.ModifierFlags, at location: NSPoint) -> NSEvent? {
        guard let cgEvent = CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(-deltaY.rounded()), wheel2: Int32(-deltaX.rounded()), wheel3: 0
        ) else { return nil }
        // With no target window number on the CGEvent, AppKit derives `locationInWindow` directly
        // from `cgEvent.location` flipped against the primary screen's height — giving WKWebView
        // the exact window-local point for both on-screen and off-screen windows.
        let height = NSScreen.screens.first?.frame.height ?? 0
        cgEvent.location = CGPoint(x: location.x, y: height - location.y)
        var cgFlags: CGEventFlags = []
        if modifiers.contains(.option) { cgFlags.insert(.maskAlternate) }
        if modifiers.contains(.control) { cgFlags.insert(.maskControl) }
        if modifiers.contains(.command) { cgFlags.insert(.maskCommand) }
        if modifiers.contains(.shift) { cgFlags.insert(.maskShift) }
        if !cgFlags.isEmpty { cgEvent.flags = cgFlags }
        return NSEvent(cgEvent: cgEvent)
    }

    // MARK: Drags

    /// A native drag the page began from synthetic input, held until the extension drops or
    /// cancels it (or the mouse is let go).
    private var pendingDrag: (webView: WKWebView, source: NSDraggingSource, session: NSDraggingSession, location: NSPoint)?

    /// From `TuffWebView.beginDraggingSession`, for a drag begun by an extension's synthetic
    /// mouse. AppKit would track the real mouse (whose button is up) and drop wherever the pointer
    /// happens to be, so no native drag is started: with `Input.setInterceptDrags` the extension is
    /// handed the data to play the drag back, otherwise the drag is called off.
    func syntheticDragBegan(in tab: Tab, webView: WKWebView, event: NSEvent, source: NSDraggingSource) -> NSDraggingSession {
        let session = ExtensionDebuggerDrag.placeholderSession()
        if let drag = pendingDrag { pendingDrag = nil; ExtensionDebuggerDrag.end(drag.source, drag.session, at: drag.location, operation: []) }
        let screen = event.window?.convertPoint(toScreen: event.locationInWindow) ?? .zero
        guard let debugging = sessions.first(where: { $0.tab === tab && $0.interceptDrags }) else {
            DispatchQueue.main.async { ExtensionDebuggerDrag.end(source, session, at: screen, operation: []) }
            return session
        }
        pendingDrag = (webView, source, session, screen)
        let mask = source.draggingSession(session, sourceOperationMaskFor: .withinApplication)
        send(debugging, "Input.dragIntercepted", ["data": ExtensionDebuggerDrag.dragData(from: NSPasteboard(name: .drag), mask: mask)])
        return session
    }

    private func endDrag(operation: NSDragOperation) {
        guard let drag = pendingDrag else { return }
        pendingDrag = nil
        ExtensionDebuggerDrag.end(drag.source, drag.session, at: drag.location, operation: operation)
    }

    private func dispatchDrag(_ params: [String: Any], webView: WKWebView, done: @escaping () -> Void) throws {
        guard let window = webView.window else { throw Failure.server("The tab isn’t showing, so it can’t take input.") }
        guard let x = (params["x"] as? NSNumber)?.doubleValue, let y = (params["y"] as? NSNumber)?.doubleValue,
              let data = params["data"] as? [String: Any] else { throw Failure.invalid("x, y and data are required") }
        let info = ExtensionDebuggerDrag.DraggingInfo(
            pasteboard: ExtensionDebuggerDrag.pasteboard(with: data), location: Self.windowPoint(x: x, y: y, in: webView),
            window: window, mask: NSDragOperation(rawValue: UInt(data["dragOperationsMask"] as? Int ?? 1))
        )
        switch params["type"] as? String ?? "" {
        case "dragEnter":
            _ = webView.draggingEntered(info)
        case "dragOver":
            _ = webView.draggingUpdated(info)
        case "drop":
            let accepted = webView.prepareForDragOperation(info) && webView.performDragOperation(info)
            webView.concludeDragOperation(info)
            let mask = info.draggingSourceOperationMask
            endDrag(operation: accepted ? (mask.contains(.move) ? .move : mask.contains(.copy) ? .copy : mask) : [])
        case "dragCancel":
            webView.draggingExited(info)
            endDrag(operation: [])
        default:
            throw Failure.invalid("type: unknown drag event type")
        }
        Self.settled(webView, done)
    }

    // MARK: Runtime.evaluate

    private func evaluate(_ params: [String: Any], webView: WKWebView, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) throws {
        guard let expression = params["expression"] as? String else { throw Failure.invalid("expression: string value expected") }
        let answer = { (result: Result<Any?, Error>) in
            switch result {
            case .success(let value): finish(["result": Self.remoteObject(value)])
            case .failure(let error): finish(["exceptionDetails": Self.exceptionDetails(error)])
            }
        }
        // Unless only its value is wanted, an object comes with a handle for later commands.
        let byValue = params["returnByValue"] as? Bool == true
        let script = byValue ? "return (\n\(expression)\n);" : Self.withPageObjects("return remoteObject(await (\n\(expression)\n));")
        // As an expression first, so a promise it gives is awaited (`awaitPromise`); a script with
        // statements doesn't parse that way and runs as a script instead.
        run(script, arguments: [:], at: params, webView: webView) { [weak self] result in
            switch result {
            case .success(let value) where !byValue: finish(["result": value ?? ["type": "undefined"]])
            case .success(let value): answer(.success(value))
            case .failure(let error) where Self.exceptionMessage(error).hasPrefix("SyntaxError"):
                self?.runPlainScript(expression, at: params, webView: webView, answer)
            case .failure(let error as Failure): fail(error)
            case .failure(let error): answer(.failure(error))
            }
        }
    }

    private static func exceptionMessage(_ error: Error) -> String {
        (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
    }

    private static func exceptionDetails(_ error: Error) -> [String: Any] {
        let message = exceptionMessage(error)
        let info = (error as NSError).userInfo
        return [
            "exceptionId": 1, "text": "Uncaught",
            "lineNumber": info["WKJavaScriptExceptionLineNumber"] as? Int ?? 0,
            "columnNumber": info["WKJavaScriptExceptionColumnNumber"] as? Int ?? 0,
            "exception": [
                "type": "object", "subtype": "error",
                "className": message.split(separator: ":").first.map(String.init) ?? "Error", "description": message,
            ],
        ]
    }

    /// A CDP RemoteObject. Values always come by value: WebKit hands back no object handles.
    static func remoteObject(_ value: Any?) -> [String: Any] {
        switch value {
        case nil: return ["type": "undefined"]
        case is NSNull: return ["type": "object", "subtype": "null", "value": NSNull()]
        case let string as String: return ["type": "string", "value": string]
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
            return ["type": "boolean", "value": number.boolValue]
        case let number as NSNumber: return ["type": "number", "value": number, "description": number.stringValue]
        case let list as [Any]:
            return ["type": "object", "subtype": "array", "className": "Array", "description": "Array(\(list.count))", "value": plain(list)]
        case let date as Date:
            return ["type": "object", "subtype": "date", "className": "Date", "description": "\(date)"]
        case let object as [String: Any]:
            return ["type": "object", "className": "Object", "description": "Object", "value": plain(object)]
        default: return ["type": "object", "className": "Object", "description": "\(value!)"]
        }
    }

    /// Only what JSON can carry (dates as ISO strings).
    private static func plain(_ value: Any) -> Any {
        switch value {
        case let list as [Any]: return list.map(plain)
        case let object as [String: Any]: return object.mapValues(plain)
        case let date as Date: return ISO8601DateFormatter().string(from: date)
        case is String, is NSNumber, is NSNull: return value
        default: return "\(value)"
        }
    }

    // MARK: Page

    private func captureScreenshot(_ params: [String: Any], session: Session, webView: WKWebView, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        var scale = Self.backingScaleFactor(for: webView, tab: session.tab)
        if let clip = params["clip"] as? [String: Any] {
            let number = { (key: String) in (clip[key] as? NSNumber)?.doubleValue ?? 0 }
            let zoom = webView.pageZoom * webView.magnification
            configuration.rect = CGRect(x: number("x") * zoom, y: number("y") * zoom, width: number("width") * zoom, height: number("height") * zoom)
            if let s = (clip["scale"] as? NSNumber)?.doubleValue, s > 0 { scale *= s }
        }
        let jpeg = ["jpeg", "webp"].contains(params["format"] as? String ?? "png")
        let quality = (params["quality"] as? NSNumber)?.doubleValue ?? 80
        let encodeAndFinish: (NSImage?, (any Error)?) -> Void = { image, error in
            guard let image, let data = ExtensionPageCapture.encode(image, scale: scale, jpeg: jpeg, quality: quality) else {
                return fail(error ?? Failure.server("Unable to capture screenshot"))
            }
            finish(["data": data.base64EncodedString()])
        }
        if let tab = session.tab, tab.pdf?.isReady == true {
            tab.captureSnapshot(configuration: configuration, backingScale: scale, completion: encodeAndFinish)
            return
        }
        withSyncedActivity(webView) {
            webView.takeSnapshot(with: configuration, completionHandler: encodeAndFinish)
        }
    }

    private func layoutMetrics(_ webView: WKWebView, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        let script = """
        const v = window.visualViewport, d = document.documentElement;
        const layout = { pageX: scrollX, pageY: scrollY, clientWidth: d.clientWidth, clientHeight: d.clientHeight };
        const visual = { offsetX: v ? v.offsetLeft : 0, offsetY: v ? v.offsetTop : 0, pageX: v ? v.pageLeft : scrollX, pageY: v ? v.pageTop : scrollY,
          clientWidth: v ? v.width : innerWidth, clientHeight: v ? v.height : innerHeight, scale: v ? v.scale : 1, zoom: 1 };
        const content = { x: 0, y: 0, width: d.scrollWidth, height: d.scrollHeight };
        return { layoutViewport: layout, visualViewport: visual, contentSize: content,
          cssLayoutViewport: layout, cssVisualViewport: visual, cssContentSize: content };
        """
        webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .defaultClient) { result in
            switch result {
            case .success(let value): finish(value)
            case .failure(let error): fail(error)
            }
        }
    }

    /// The page committed a new document (`Page.frameNavigated`). Detaches any session that no
    /// longer has host access to the committed URL (or if the tab navigated to an internal page).
    func pageCommitted(_ tab: Tab) {
        guard !sessions.isEmpty, let url = tab.webView?.url ?? tab.url else { return }
        for session in sessions where session.tab === tab {
            if InternalPage.isInternal(url) {
                end(session, reason: "target_closed")
                continue
            }
            if let context = ExtensionManager.shared.contexts[session.extensionID],
               !Self.canAccess(url: url, tab: tab, context: context) {
                end(session, reason: "target_closed")
                continue
            }
            session.trace?.add("page", url.absoluteString)
            if let webView = tab.webView { contextsCleared(session, webView: webView) }
            if session.pageEvents {
                send(session, "Page.frameNavigated", [
                    "frame": [
                        "id": Self.mainFrameID, "loaderId": "", "url": url.absoluteString, "domainAndRegistry": "",
                        "securityOrigin": Self.origin(url), "mimeType": "text/html",
                    ],
                    "type": "Navigation",
                ])
            }
        }
    }

    /// The page finished loading (`Page.loadEventFired`).
    func pageLoaded(_ tab: Tab) {
        guard !sessions.isEmpty else { return }
        for session in sessions where session.tab === tab {
            session.trace?.add("loaded", tab.url?.absoluteString ?? "")
            guard session.pageEvents else { continue }
            send(session, "Page.loadEventFired", ["timestamp": ProcessInfo.processInfo.systemUptime])
        }
    }

    private static func origin(_ url: URL) -> String {
        guard let scheme = url.scheme, let host = url.host else { return "null" }
        return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
    }

    /// The page opened alert() / confirm() / prompt() or asks before it's left. With the Page
    /// domain on, the extension hears of it and may answer it (`Page.handleJavaScriptDialog`);
    /// the card is shown all the same, and whichever answers first wins.
    @MainActor
    func pageDialog(
        in tab: Tab, type: String, message: String, defaultPrompt: String = "", url: URL?, prompt: Prompt,
        show: @escaping @MainActor () async -> PromptResult?
    ) async -> PromptResult? {
        guard let session = sessions.first(where: { $0.tab === tab && $0.pageEvents }) else { return await show() }
        send(session, "Page.javascriptDialogOpening", [
            "url": url?.absoluteString ?? "", "frameId": Self.mainFrameID, "message": message, "type": type,
            "hasBrowserHandler": true, "defaultPrompt": defaultPrompt,
        ])
        let result: PromptResult? = await withCheckedContinuation { continuation in
            var answered = false
            let respond = { (result: PromptResult?) in
                guard !answered else { return }
                answered = true
                continuation.resume(returning: result)
            }
            let showing = Task { @MainActor in await show() }
            session.answerDialog = { accept, text in
                showing.cancel()
                PromptPresenter.withdraw(prompt.id)
                respond(PromptResult(confirmed: accept, fields: [text ?? defaultPrompt], checked: false))
            }
            Task { @MainActor in respond(await showing.value) }
        }
        session.answerDialog = nil
        if sessions.contains(where: { $0 === session }) {
            send(session, "Page.javascriptDialogClosed", ["result": result?.confirmed ?? false, "userInput": result?.fields.first ?? ""])
        }
        return result
    }

    // MARK: WebKit's private calls

    /// Runs `done` once the page has handled what was sent to it before: the page takes its
    /// messages in order, so a script's answer comes after them.
    static func settled(_ webView: WKWebView, _ done: @escaping () -> Void) {
        webView.evaluateJavaScript("0", in: nil, in: .defaultClient) { _ in done() }
    }

    /// Runs `done` once WebKit has handed every queued key or mouse event to the page.
    private static func afterEvents(_ webView: WKWebView, keys: Bool, _ done: @escaping () -> Void) {
        let selector = NSSelectorFromString(keys ? "_doAfterProcessingAllPendingKeyEvents:" : "_doAfterProcessingAllPendingMouseEvents:")
        guard webView.responds(to: selector) else { return DispatchQueue.main.async(execute: done) }
        typealias After = @convention(c) (AnyObject, Selector, @escaping @convention(block) () -> Void) -> Void
        let after = unsafeBitCast(webView.method(for: selector), to: After.self)
        after(webView, selector, { DispatchQueue.main.async(execute: done) })
    }

    /// One of WebCore's editing commands ("InsertText", "SelectAll", "Paste"…), as the page's
    /// own menu items and key bindings run them.
    static func editCommand(_ webView: WKWebView, _ command: String, _ argument: String? = nil, _ done: @escaping () -> Void) {
        let selector = NSSelectorFromString("_executeEditCommand:argument:completion:")
        guard webView.responds(to: selector) else { return done() }
        typealias Execute = @convention(c) (AnyObject, Selector, NSString, NSString?, @escaping @convention(block) (Bool) -> Void) -> Void
        let execute = unsafeBitCast(webView.method(for: selector), to: Execute.self)
        execute(webView, selector, command as NSString, argument as NSString?, { _ in DispatchQueue.main.async(execute: done) })
    }

    private static func editCommands(_ webView: WKWebView, _ commands: [String], _ done: @escaping () -> Void) {
        guard let first = commands.first else { return done() }
        editCommand(webView, first) { editCommands(webView, Array(commands.dropFirst()), done) }
    }

    /// Defers WebKit's in-window activity-state transition while reparenting `webView` between the
    /// browser window and its off-screen backing window, so the page never sees a transient hidden
    /// state.
    static func deferWindowChange(_ webView: WKWebView, _ body: () -> Void) {
        let begin = NSSelectorFromString("_beginDeferringViewInWindowChanges")
        let endSync = NSSelectorFromString("_endDeferringViewInWindowChangesSync")
        let end = NSSelectorFromString("_endDeferringViewInWindowChanges")
        let endSelector = webView.responds(to: endSync) ? endSync : end
        let canDefer = webView.responds(to: begin) && webView.responds(to: endSelector)
        if canDefer { webView.perform(begin) }
        body()
        if canDefer { webView.perform(endSelector) }
    }

    static func setWindowOcclusionDetectionEnabled(_ enabled: Bool, on webView: WKWebView) {
        guard webView.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")) else { return }
        webView.setValue(enabled, forKey: "windowOcclusionDetectionEnabled")
    }

    /// Runs `done` once WebKit has sent any pending activity-state update (focus, key window,
    /// visibility) to the web content process.
    private static func afterActivityStateUpdate(_ webView: WKWebView, _ done: @escaping () -> Void) {
        let selector = NSSelectorFromString("_doAfterActivityStateUpdate:")
        guard webView.responds(to: selector) else { return settled(webView, done) }
        typealias After = @convention(c) (AnyObject, Selector, @escaping @convention(block) () -> Void) -> Void
        let after = unsafeBitCast(webView.method(for: selector), to: After.self)
        after(webView, selector, { DispatchQueue.main.async(execute: done) })
    }

    /// Delivers a synthetic `mouseMoved` event into WebKit (`WKWebView` does not override
    /// `NSResponder.mouseMoved(with:)`, receiving real moves via its tracking area instead).
    private static func simulateMouseMove(_ event: NSEvent, in webView: WKWebView) {
        let selector = NSSelectorFromString("_simulateMouseMove:")
        if webView.responds(to: selector) {
            webView.perform(selector, with: event)
        } else {
            webView.mouseMoved(with: event)
        }
    }
}

/// Off-screen, non-activating window that hosts a debugger-attached background tab's `WKWebView`.
/// Because `canBecomeKey` and `canBecomeMain` are false, macOS never steals focus from the user's
/// active browser window or tab; overriding `isKeyWindow` lets WebKit treat the hosted page as an
/// active window so trusted `NSEvent`s (including `mouseMoved`) work and `makeFirstResponder`
/// toggles `document.hasFocus()` cleanly.
final class DebuggerBackingWindow: NSWindow {
    var pretendKey = false
    /// Set after attaching or toggling key state so the first mouse move / snapshot waits for
    /// WebKit's activity state update to reach the web content process.
    var needsActivitySync = false

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var isKeyWindow: Bool { pretendKey ? true : super.isKeyWindow }

    init(size: NSSize) {
        let clamped = NSSize(width: max(1, size.width), height: max(1, size.height))
        super.init(
            contentRect: NSRect(origin: Self.offscreenOrigin(for: clamped), size: clamped),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        ignoresMouseEvents = true
        isExcludedFromWindowsMenu = true
        acceptsMouseMovedEvents = true
        hasShadow = false
        isReleasedWhenClosed = false
        collectionBehavior = [.ignoresCycle, .stationary, .transient]
        alphaValue = 0
        orderBack(nil)
    }

    func resize(to size: NSSize) {
        let clamped = NSSize(width: max(1, size.width), height: max(1, size.height))
        guard frame.size != clamped else { return }
        setFrame(NSRect(origin: Self.offscreenOrigin(for: clamped), size: clamped), display: false)
    }

    func tearDown(detaching webView: WKWebView?) {
        pretendKey = false
        needsActivitySync = false
        makeFirstResponder(nil)
        if let webView, webView.superview === contentView {
            webView.removeFromSuperview()
        }
        orderOut(nil)
        close()
    }

    private static func offscreenOrigin(for size: NSSize) -> NSPoint {
        let minX = NSScreen.screens.map(\.frame.minX).min() ?? 0
        let minY = NSScreen.screens.map(\.frame.minY).min() ?? 0
        return NSPoint(x: minX - size.width - 10_000, y: minY - size.height - 10_000)
    }
}

private extension NSEvent.EventType {
    var isDrag: Bool { self == .leftMouseDragged || self == .rightMouseDragged || self == .otherMouseDragged }
}

// MARK: - Network

/// WebKit's resource-load delegate (`_WKResourceLoadDelegate`) as CDP `Network` events.
final class NetworkObserver: NSObject {
    private let send: (String, [String: Any]) -> Void

    init(send: @escaping (String, [String: Any]) -> Void) {
        self.send = send
    }

    /// `_WKResourceLoadInfoResourceType`, in its order.
    private static let types = [
        "Manifest", "Ping", "CSPViolationReport", "Document", "Image", "Fetch", "Font", "Media", "Other",
        "Ping", "Script", "Stylesheet", "XHR", "Other",
    ]

    private static func describe(_ load: NSObject) -> (id: String, type: String, frameID: String) {
        let id = (load.value(forKey: "resourceLoadID") as? NSNumber)?.stringValue ?? "0"
        let raw = (load.value(forKey: "resourceType") as? NSNumber)?.intValue ?? -1
        let type = types.indices.contains(raw) ? types[raw] : "Other"
        let frame = load.value(forKey: "frame") as? NSObject
        let isMain = frame.flatMap { $0.responds(to: NSSelectorFromString("isMainFrame")) ? $0.value(forKey: "isMainFrame") as? Bool : nil } ?? true
        return (id, type, isMain ? ExtensionDebugger.mainFrameID : "frame")
    }

    private static func headers(_ fields: [AnyHashable: Any]?) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in fields ?? [:] { result["\(key)"] = "\(value)" }
        return result
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    struct Request {
        let id: String
        let url: String
        let type: String
        let start: Double
        var streams = false
    }

    private(set) var open: [String: Request] = [:]
    /// Addresses that took too long to wait for, and until when they're left out.
    private var slow: [String: Double] = [:]

    /// The requests a page isn't done without. Not one that has been open for longer than any ordinary one, and no stream or beacon.
    func waitingFor(since: Double) -> [Request] {
        let now = Self.now
        return open.values.filter {
            !$0.streams && $0.start >= since && now - $0.start < 10 && !["Ping", "Media", "CSPViolationReport"].contains($0.type) && (slow[Self.key($0.url)] ?? 0) < now
        }
    }

    func leaveOut(_ requests: [Request]) {
        for request in requests where request.type != "Document" { slow[Self.key(request.url)] = Self.now + 60 }
    }

    private static func key(_ url: String) -> String { String(url.prefix { $0 != "?" && $0 != "#" }) }

    @objc(webView:resourceLoad:didSendRequest:)
    func webView(_ webView: WKWebView, resourceLoad: NSObject, didSendRequest request: NSURLRequest) {
        let load = Self.describe(resourceLoad)
        open[load.id] = Request(id: load.id, url: request.url?.absoluteString ?? "", type: load.type, start: Self.now)
        send("Network.requestWillBeSent", [
            "requestId": load.id, "loaderId": "", "documentURL": webView.url?.absoluteString ?? "",
            "request": [
                "url": request.url?.absoluteString ?? "", "method": request.httpMethod ?? "GET",
                "headers": Self.headers(request.allHTTPHeaderFields), "initialPriority": "Medium", "referrerPolicy": "",
            ],
            "timestamp": Self.now, "wallTime": Date().timeIntervalSince1970, "initiator": ["type": "other"],
            "type": load.type, "frameId": load.frameID, "redirectHasExtraInfo": false,
        ])
    }

    @objc(webView:resourceLoad:didReceiveResponse:)
    func webView(_ webView: WKWebView, resourceLoad: NSObject, didReceiveResponse response: URLResponse) {
        let load = Self.describe(resourceLoad)
        let http = response as? HTTPURLResponse
        if response.mimeType == "text/event-stream" { open[load.id]?.streams = true }
        send("Network.responseReceived", [
            "requestId": load.id, "loaderId": "", "timestamp": Self.now, "type": load.type, "frameId": load.frameID,
            "response": [
                "url": response.url?.absoluteString ?? "", "status": http?.statusCode ?? 200,
                "statusText": http.map { HTTPURLResponse.localizedString(forStatusCode: $0.statusCode) } ?? "",
                "headers": Self.headers(http?.allHeaderFields), "mimeType": response.mimeType ?? "",
                "connectionReused": false, "connectionId": 0, "encodedDataLength": 0, "securityState": "unknown",
            ],
            "hasExtraInfo": false,
        ])
    }

    @objc(webView:resourceLoad:didCompleteWithError:response:)
    func webView(_ webView: WKWebView, resourceLoad: NSObject, didCompleteWithError error: NSError?, response: URLResponse?) {
        let load = Self.describe(resourceLoad)
        open[load.id] = nil
        if let error {
            send("Network.loadingFailed", [
                "requestId": load.id, "timestamp": Self.now, "type": load.type, "errorText": error.localizedDescription,
                "canceled": error.code == NSURLErrorCancelled,
            ])
        } else {
            send("Network.loadingFinished", ["requestId": load.id, "timestamp": Self.now, "encodedDataLength": response?.expectedContentLength ?? 0])
        }
    }
}

// MARK: - Keys

/// What CDP's key events name (DOM `key` / `code`, its modifier bits) as AppKit has it.
enum CDPKeys {
    /// CDP modifier bits: Alt 1, Ctrl 2, Meta / Command 4, Shift 8.
    static func modifierFlags(_ value: Any?) -> NSEvent.ModifierFlags {
        let bits = value as? Int ?? 0
        var flags: NSEvent.ModifierFlags = []
        if bits & 1 != 0 { flags.insert(.option) }
        if bits & 2 != 0 { flags.insert(.control) }
        if bits & 4 != 0 { flags.insert(.command) }
        if bits & 8 != 0 { flags.insert(.shift) }
        return flags
    }

    static let modifierKeys: [String: NSEvent.ModifierFlags] = [
        "Shift": .shift, "Control": .control, "Alt": .option, "Meta": .command, "CapsLock": .capsLock,
    ]

    /// DOM `code` -> macOS virtual key code (Carbon's kVK_…).
    static let macKeyCodes: [String: UInt16] = [
        "KeyA": 0x00, "KeyS": 0x01, "KeyD": 0x02, "KeyF": 0x03, "KeyH": 0x04, "KeyG": 0x05, "KeyZ": 0x06, "KeyX": 0x07,
        "KeyC": 0x08, "KeyV": 0x09, "KeyB": 0x0B, "KeyQ": 0x0C, "KeyW": 0x0D, "KeyE": 0x0E, "KeyR": 0x0F, "KeyY": 0x10,
        "KeyT": 0x11, "Digit1": 0x12, "Digit2": 0x13, "Digit3": 0x14, "Digit4": 0x15, "Digit6": 0x16, "Digit5": 0x17,
        "Equal": 0x18, "Digit9": 0x19, "Digit7": 0x1A, "Minus": 0x1B, "Digit8": 0x1C, "Digit0": 0x1D, "BracketRight": 0x1E,
        "KeyO": 0x1F, "KeyU": 0x20, "BracketLeft": 0x21, "KeyI": 0x22, "KeyP": 0x23, "Enter": 0x24, "KeyL": 0x25,
        "KeyJ": 0x26, "Quote": 0x27, "KeyK": 0x28, "Semicolon": 0x29, "Backslash": 0x2A, "Comma": 0x2B, "Slash": 0x2C,
        "KeyN": 0x2D, "KeyM": 0x2E, "Period": 0x2F, "Tab": 0x30, "Space": 0x31, "Backquote": 0x32, "Backspace": 0x33,
        "Escape": 0x35, "MetaRight": 0x36, "MetaLeft": 0x37, "ShiftLeft": 0x38, "CapsLock": 0x39, "AltLeft": 0x3A,
        "ControlLeft": 0x3B, "ShiftRight": 0x3C, "AltRight": 0x3D, "ControlRight": 0x3E, "NumpadEnter": 0x4C,
        "F5": 0x60, "F6": 0x61, "F7": 0x62, "F3": 0x63, "F8": 0x64, "F9": 0x65, "F11": 0x67, "F10": 0x6D, "F12": 0x6F,
        "Home": 0x73, "PageUp": 0x74, "Delete": 0x75, "F4": 0x76, "End": 0x77, "F2": 0x78, "PageDown": 0x79, "F1": 0x7A,
        "ArrowLeft": 0x7B, "ArrowRight": 0x7C, "ArrowDown": 0x7D, "ArrowUp": 0x7E,
    ]

    private static let punctuation: [Character: String] = [
        ",": "Comma", ".": "Period", "/": "Slash", ";": "Semicolon", "'": "Quote", "[": "BracketLeft", "]": "BracketRight",
        "\\": "Backslash", "-": "Minus", "=": "Equal", "`": "Backquote", " ": "Space",
        "<": "Comma", ">": "Period", "?": "Slash", ":": "Semicolon", "\"": "Quote", "{": "BracketLeft", "}": "BracketRight",
        "|": "Backslash", "_": "Minus", "+": "Equal", "~": "Backquote",
        "!": "Digit1", "@": "Digit2", "#": "Digit3", "$": "Digit4", "%": "Digit5", "^": "Digit6", "&": "Digit7", "*": "Digit8",
        "(": "Digit9", ")": "Digit0",
    ]

    /// The `code` for a `key` when the caller gave none (a US layout).
    static func code(forKey key: String) -> String {
        if key.count == 1, let character = key.first {
            if character.isASCII, character.isLetter { return "Key" + character.uppercased() }
            if character.isASCII, character.isNumber { return "Digit\(character)" }
            if let name = punctuation[character] { return name }
        }
        if let modifier = ["Shift": "ShiftLeft", "Control": "ControlLeft", "Alt": "AltLeft", "Meta": "MetaLeft"][key] { return modifier }
        return key
    }

    /// The characters AppKit puts in a key event for `key` (function keys use its private-use
    /// characters, as a real keyboard's do).
    static func characters(forKey key: String) -> String {
        if key.count == 1 { return key }
        let function = { (code: Int) in UnicodeScalar(code).map { String(Character($0)) } ?? "" }
        switch key {
        case "Enter": return "\r"
        case "Tab": return "\t"
        case "Backspace": return "\u{7F}"
        case "Escape": return "\u{1B}"
        case "Delete": return function(NSDeleteFunctionKey)
        case "ArrowUp": return function(NSUpArrowFunctionKey)
        case "ArrowDown": return function(NSDownArrowFunctionKey)
        case "ArrowLeft": return function(NSLeftArrowFunctionKey)
        case "ArrowRight": return function(NSRightArrowFunctionKey)
        case "Home": return function(NSHomeFunctionKey)
        case "End": return function(NSEndFunctionKey)
        case "PageUp": return function(NSPageUpFunctionKey)
        case "PageDown": return function(NSPageDownFunctionKey)
        default:
            if key.hasPrefix("F"), let number = Int(key.dropFirst()), (1...12).contains(number) { return function(NSF1FunctionKey + number - 1) }
            return ""
        }
    }
}
