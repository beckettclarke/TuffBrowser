import UIKit
import WebKit

/// `chrome.debugger`: the part of Chrome's DevTools protocol that extensions drive pages with (browser agents, test
/// recorders, automation). Desktop's answers it with real key presses and WebKit's private inspector. An iOS app has neither, so
/// the commands are answered from inside the page (`DebuggerPage`) and with WebKit's public API:
///
/// - `Input.*` are events of the page's own making (`isTrusted` is false), with what a browser does about them done too.
/// - `Runtime.*`, `DOM.*`, `Accessibility.*`: scripts in the page's own world. There's one, so an "isolated world" is it again.
/// - `Network.*` and `Fetch.*` see the page's own requests as they're made, and others once they're in. Only the page's own can
///   be held up or answered.
///
/// A page being debugged stays in the window, behind everything when it isn't on screen: off it, WebKit puts it to sleep.
@MainActor
final class ExtensionDebugger {
    static let shared = ExtensionDebugger()

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }

        /// A protocol error, which Chrome reports as JSON with a code.
        static func coded(_ code: Int, _ message: String, data: String? = nil) -> Failure {
            var object: [String: Any] = ["code": code, "message": message]
            if let data { object["data"] = data }
            let json = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) }
            return Failure(json ?? message)
        }
        static func notFound(_ method: String) -> Failure { coded(-32601, "'\(method)' wasn't found") }
        static func invalid(_ detail: String) -> Failure { coded(-32602, "Invalid parameters", data: detail) }
        static func server(_ message: String) -> Failure { coded(-32000, message) }
        static var gone: Failure { server("Inspected target navigated or closed") }
    }

    /// A document in the tab: the page itself, or one in a frame of it.
    struct Document {
        /// What its engine calls itself; also the number of its script context.
        let context: Int
        /// Which of its parent's frames it is, from the top.
        let path: [Int]
        let frame: WKFrameInfo?
        let frameID: String
        var url: String
        let origin: String
        let name: String
        let secure: Bool

        var parentPath: [Int]? { path.isEmpty ? nil : Array(path.dropLast()) }
    }

    /// One extension's hold on one tab.
    final class Session {
        let extensionID: String
        /// The extension's number for the tab (WebKit's), which events carry.
        let tabID: Int
        weak var tab: WebTab?
        var documents: [Int: Document] = [:]
        /// Script contexts made to order (`Page.createIsolatedWorld`), and the document each is really in.
        var worlds: [Int: Int] = [:]
        var nextWorld = 9_000_000
        var loader = UUID().uuidString
        /// The load on its way in, which becomes `loader` as it arrives.
        var nextLoader: String?
        var hasLoaded = false
        var hasDocument = false

        var page = false, lifecycle = false, runtime = false, network = false, discovers = false
        var bindings: Set<String> = []
        var patterns: [[String: Any]]?
        /// Scripts for every new document: their number, source and the world's name.
        var newDocumentScripts: [(id: String, source: String, world: String?)] = []
        var installed: [WKUserScript] = []
        var nextScript = 1
        /// What frames sent before Tuff knew of them.
        var early: [(method: String, params: [String: Any], context: Int)] = []

        /// What the page is yet to answer, for when it goes away instead.
        var waiting: [UUID: (Failure) -> Void] = [:]
        var navigation: ((String?) -> Void)?
        /// Input is done in the order it's asked for, whether or not the extension waits; so are events.
        var lastInput: Task<Void, Never>?
        var lastEvent: Task<Void, Never>?
        var answerDialog: ((Bool, String?) -> Void)?
        var userAgent: String??
        /// Files a client asked to be given in parts (`IO.read`), and how far it has got.
        var streams: [String: (data: Data, read: Int)] = [:]
        /// The load whose response the client has been told of.
        var answeredLoader: String?
        var restsAt: Task<Void, Never>?

        init(extensionID: String, tabID: Int, tab: WebTab) {
            self.extensionID = extensionID
            self.tabID = tabID
            self.tab = tab
        }

        var main: Document? { documents.values.first { $0.path.isEmpty } }
        func document(at path: [Int]) -> Document? { documents.values.first { $0.path == path } }
    }

    private var sessions: [Session] = []
    private lazy var receiver = Receiver()
    /// Events as they're sent, for tests.
    var tracer: ((String, [String: Any]) -> Void)?

    func session(of tab: WebTab) -> Session? { sessions.first { $0.tab === tab } }

    /// Whether an extension has hold of any page.
    func isWorking(_ id: String) -> Bool { sessions.contains { $0.extensionID == id } }

    // MARK: Attaching

    /// Whether an extension may debug a page: a website it has access to, or a page of its own.
    static func canAccess(_ url: URL?, tab: WebTab, context: WKWebExtensionContext) -> Bool {
        guard let url else { return true }
        if ExtensionManager.isExtensionPage(url) { return ExtensionManager.shared.context(forPage: url) === context }
        if ["about", "blob", "data"].contains(url.scheme?.lowercased() ?? "") { return true }
        return context.hasAccess(to: url, in: tab.extensionTab)
    }

    func attach(_ args: [String: Any], context: WKWebExtensionContext) throws {
        guard let tabID = args["tabId"] as? Int else { throw Failure("A tab id is required.") }
        if let version = args["version"] as? String, version.split(separator: ".").first != "1" {
            throw Failure("Requested protocol version is not supported: \(version).")
        }
        guard args["tabIndex"] is Int, let tab = try? ExtensionAPIBridge.shared.tab(args["tabIndex"]), !tab.isPrivate else { throw Failure("No tab with given id \(tabID).") }
        guard session(of: tab) == nil else { throw Failure("Another debugger is already attached to the tab with id: \(tabID).") }
        for url in [tab.url, tab.loadedWebView?.url].compactMap({ $0 }) where !Self.canAccess(url, tab: tab, context: context) {
            throw Failure(ExtensionManager.isExtensionPage(url) ? "Cannot access a chrome-extension:// URL of different extension"
                : "Cannot access contents of url \"\(url.absoluteString)\". Extension manifest must request permission to access this host.")
        }
        let session = Session(extensionID: context.uniqueIdentifier, tabID: tabID, tab: tab)
        sessions.append(session)
        tab.debugger = ExtensionManager.shared.record(session.extensionID)?.name ?? "An extension"
        // A tab nobody has looked at yet loads now.
        prepare(tab.webView, session)
        session.hasLoaded = !tab.webView.isLoading
        session.hasDocument = tab.webView.url != nil
        stayInWindow(tab)
        stayAwake(session)
    }

    func detach(_ args: [String: Any], context: WKWebExtensionContext) throws { end(try session(args, context)) }

    /// The tabs, for an extension; one it has hold of itself carries its ID, so it can tell a hold of its own from before
    /// (its panel was opened again, say) from another extension's.
    func targets(for context: WKWebExtensionContext) -> [[String: Any]] {
        ExtensionManager.shared.window.tabs.enumerated().map { index, tab in
            var target: [String: Any] = ["type": "page", "id": tab.id.uuidString, "tabIndex": index, "title": tab.title, "url": tab.url?.absoluteString ?? "", "attached": tab.debugger != nil]
            if let session = session(of: tab), session.extensionID == context.uniqueIdentifier { target["extensionId"] = session.extensionID }
            return target
        }
    }

    private func session(_ args: [String: Any], _ context: WKWebExtensionContext) throws -> Session {
        let tabID = args["tabId"] as? Int ?? -1
        guard let session = sessions.first(where: { $0.extensionID == context.uniqueIdentifier && $0.tabID == tabID }) else {
            throw Failure("Debugger is not attached to the tab with id: \(tabID).")
        }
        return session
    }

    private func end(_ session: Session, reason: String? = nil) {
        guard sessions.contains(where: { $0 === session }) else { return }
        sessions.removeAll { $0 === session }
        session.restsAt?.cancel()
        restIfIdle(session.extensionID)
        letGo(session, Failure("Debugger is not attached to the tab with id: \(session.tabID)."))
        // An open dialog stays the user's to answer; one only the extension could see is answered.
        session.answerDialog?(false, nil)
        session.answerDialog = nil
        if let tab = session.tab {
            tab.debugger = nil
            if let view = tab.loadedWebView {
                let controller = view.configuration.userContentController
                ExtensionContentScripts.remove(session.installed, from: controller)
                for document in session.documents.values {
                    Task { _ = try? await script("E.watchNetwork(false), E.intercept(null)", in: document, of: view) }
                }
                if let agent = session.userAgent { view.customUserAgent = agent }
                view.overrideUserInterfaceStyle = .unspecified
                if tab.browser?.isShowing(tab) != true, !tab.video.isFloating { tab.stopStayingBehind(view) }
            }
        }
        if let reason { ExtensionEventPush.shared.emit("debugger.onDetach", args: [["tabId": session.tabID], reason], to: session.extensionID) }
    }

    /// Brings up the side panel of the extension that has hold of a page, if it has one.
    func openPanel(for tab: WebTab) { if let session = session(of: tab) { ExtensionSidePanel.shared.open(session.extensionID) } }

    /// The user wants an extension to leave a page alone.
    func cancel(_ tab: WebTab) { if let session = session(of: tab) { end(session, reason: "canceled_by_user") } }

    func extensionUnloaded(_ id: String) { for session in sessions where session.extensionID == id { end(session) } }

    func tabClosed(_ tab: WebTab) {
        for session in sessions where session.discovers { emit(session, "Target.targetDestroyed", ["targetId": tab.id.uuidString]) }
        for session in sessions where session.tab === tab || session.tab == nil { end(session, reason: "target_closed") }
    }

    private func letGo(_ session: Session, _ failure: Failure) {
        let waiting = session.waiting
        session.waiting = [:]
        for fail in waiting.values { fail(failure) }
    }

    // MARK: Keeping the page going

    /// Off screen, a debugged page waits behind everything in the window.
    func stayInWindow(_ tab: WebTab) {
        guard tab.debugger != nil, let view = tab.loadedWebView, view.window == nil || tab.browser?.isShowing(tab) != true,
              let root = (view.window ?? UIApplication.shared.mainWindow)?.rootViewController?.view, view.superview !== root else { return }
        // As large as the page on screen, or as it was there.
        let shown = tab.browser?.selectedTab?.loadedWebView.flatMap { $0.window == nil || $0 === view ? nil : $0.convert($0.bounds, to: root) }
        let frame = view.window == nil ? shown ?? root.bounds.inset(by: UIEdgeInsets(top: root.safeAreaInsets.top, left: 0, bottom: 0, right: 0)) : view.convert(view.bounds, to: root)
        root.insertSubview(view, at: 0)
        view.frame = frame
    }

    /// The screen doesn't lock while an extension is at work, which would stop it; a minute after its last command it may.
    private func stayAwake(_ session: Session) {
        ExtensionPresence.shared.keepAwake(true, extensionID: session.extensionID + ".debugger")
        session.restsAt?.cancel()
        session.restsAt = Task { [weak self, weak session] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled, let session else { return }
            session.restsAt = nil
            self?.restIfIdle(session.extensionID)
        }
    }

    private func restIfIdle(_ id: String) {
        guard !sessions.contains(where: { $0.extensionID == id && $0.restsAt != nil }) else { return }
        ExtensionPresence.shared.keepAwake(false, extensionID: id + ".debugger")
    }

    // MARK: Events

    func emit(_ session: Session, _ method: String, _ params: [String: Any]) {
        tracer?(method, params)
        ExtensionEventPush.shared.emit("debugger.onEvent", args: [["tabId": session.tabID], method, params], to: session.extensionID)
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    /// Runs after the events before it: each looks into the page, which takes time.
    private func later(_ session: Session, _ work: @escaping @MainActor () async -> Void) {
        let before = session.lastEvent
        session.lastEvent = Task { [weak self, weak session] in
            await before?.value
            guard let self, let session, self.sessions.contains(where: { $0 === session }) else { return }
            await work()
        }
    }

    private func lifecycle(_ session: Session, _ name: String, frame: String, loader: String) {
        guard session.page, session.lifecycle else { return }
        emit(session, "Page.lifecycleEvent", ["frameId": frame, "loaderId": loader, "name": name, "timestamp": Self.now])
    }

    private func described(_ document: Document, _ session: Session) -> [String: Any] {
        var frame: [String: Any] = [
            "id": document.frameID, "loaderId": session.loader, "url": document.url, "domainAndRegistry": "", "securityOrigin": document.origin,
            "mimeType": "text/html", "secureContextType": document.secure ? "Secure" : "InsecureScheme",
            "crossOriginIsolatedContextType": "NotIsolated", "gatedAPIFeatures": [String](),
        ]
        if let parent = document.parentPath { frame["parentId"] = session.document(at: parent)?.frameID ?? Self.mainFrameID(session) }
        if !document.name.isEmpty { frame["name"] = document.name }
        return frame
    }

    /// Chrome names the main frame as it does the tab, and libraries count on it.
    private static func mainFrameID(_ session: Session) -> String { session.tab?.id.uuidString ?? "" }

    private func announce(_ document: Document, _ session: Session) {
        guard session.runtime else { return }
        emit(session, "Runtime.executionContextCreated", ["context": [
            "id": document.context, "uniqueId": "\(document.context)", "origin": document.origin, "name": "",
            "auxData": ["isDefault": true, "type": "default", "frameId": document.frameID],
        ]])
        var seen: Set<String> = []
        for name in session.newDocumentScripts.compactMap(\.world) where seen.insert(name).inserted { _ = makeWorld(name, in: document, session) }
    }

    private func makeWorld(_ name: String, in document: Document, _ session: Session) -> Int {
        session.nextWorld += 1
        let id = session.nextWorld
        session.worlds[id] = document.context
        if session.runtime {
            emit(session, "Runtime.executionContextCreated", ["context": [
                "id": id, "uniqueId": "\(id)", "origin": document.origin, "name": name,
                "auxData": ["isDefault": false, "type": "isolated", "frameId": document.frameID],
            ]])
        }
        return id
    }

    /// Looks for the tab's documents, and tells of those that came and went.
    private func look(_ session: Session) async {
        guard let tab = session.tab, let view = tab.loadedWebView else { return }
        let loader = session.loader
        var found: [Document] = []
        for frame in [nil] + tab.frames {
            guard let about = try? await script("E.path()", in: nil, frame: frame, of: view, session: session) as? [String: Any],
                  let context = about["context"] as? Int, let path = about["path"] as? [Int], frame == nil || !path.isEmpty,
                  !found.contains(where: { $0.context == context }) else { continue }
            guard session.loader == loader else { return }
            let known = session.documents[context] ?? session.document(at: path)
            found.append(Document(
                context: context, path: path, frame: frame, frameID: path.isEmpty ? Self.mainFrameID(session) : known?.frameID ?? UUID().uuidString,
                url: about["url"] as? String ?? "", origin: about["origin"] as? String ?? "null", name: about["name"] as? String ?? "", secure: about["secure"] as? Bool ?? false))
        }
        guard session.loader == loader, sessions.contains(where: { $0 === session }) else { return }
        let old = session.documents
        session.documents = Dictionary(uniqueKeysWithValues: found.map { ($0.context, $0) })
        for gone in old.values where session.documents[gone.context] == nil {
            if session.runtime { emit(session, "Runtime.executionContextDestroyed", ["executionContextId": gone.context, "executionContextUniqueId": "\(gone.context)"]) }
            session.worlds = session.worlds.filter { $0.value != gone.context }
            if session.page, !found.contains(where: { $0.frameID == gone.frameID }) { emit(session, "Page.frameDetached", ["frameId": gone.frameID, "reason": "remove"]) }
        }
        for document in found.sorted(by: { $0.path.count < $1.path.count }) where old[document.context] == nil {
            if session.page, let parent = document.parentPath {
                if !old.values.contains(where: { $0.frameID == document.frameID }) {
                    emit(session, "Page.frameAttached", ["frameId": document.frameID, "parentFrameId": session.document(at: parent)?.frameID ?? Self.mainFrameID(session)])
                }
                emit(session, "Page.frameNavigated", ["frame": described(document, session), "type": "Navigation"])
                for name in ["init", "DOMContentLoaded", "load", "networkAlmostIdle", "networkIdle"] { lifecycle(session, name, frame: document.frameID, loader: session.loader) }
            }
            announce(document, session)
            // Frames that were there before what's watched for was asked for.
            let watch = watching(session)
            if !watch.isEmpty { _ = try? await script("(() => { \(watch) })()", in: document, of: view) }
        }
        let early = session.early
        session.early = []
        for event in early where session.documents[event.context] != nil { pass(event.method, event.params, from: event.context, session) }
    }

    // MARK: What happens to the page (from `WebTab`)

    func started(_ tab: WebTab) {
        guard let session = session(of: tab) else { return }
        let loader = session.nextLoader ?? UUID().uuidString
        session.nextLoader = loader
        let url = tab.loadedWebView?.url?.absoluteString ?? tab.url?.absoluteString ?? ""
        later(session) { [weak self] in
            guard let self else { return }
            if session.page {
                let main = Self.mainFrameID(session)
                self.emit(session, "Page.frameRequestedNavigation", ["frameId": main, "reason": "scriptInitiated", "url": url, "disposition": "currentTab"])
                self.emit(session, "Page.frameStartedNavigating", ["frameId": main, "url": url, "loaderId": loader, "navigationType": "differentDocument"])
                self.emit(session, "Page.frameStartedLoading", ["frameId": main])
            }
            guard session.network else { return }
            self.emit(session, "Network.requestWillBeSent", [
                "requestId": loader, "loaderId": loader, "documentURL": url, "type": "Document", "frameId": Self.mainFrameID(session), "redirectHasExtraInfo": false,
                "request": ["url": url, "method": "GET", "headers": [String: String](), "initialPriority": "VeryHigh", "referrerPolicy": "strict-origin-when-cross-origin"],
                "timestamp": Self.now, "wallTime": Date().timeIntervalSince1970, "initiator": ["type": "other"],
            ])
        }
    }

    /// The page opened another tab.
    func openedWindow(_ url: URL?, from tab: WebTab) {
        guard let session = session(of: tab), session.page else { return }
        emit(session, "Page.windowOpen", ["url": url?.absoluteString ?? "", "windowName": "", "windowFeatures": [String](), "userGesture": true])
    }

    func received(_ response: URLResponse, for tab: WebTab) {
        guard let session = session(of: tab), session.network else { return }
        let loader = session.nextLoader ?? session.loader, http = response as? HTTPURLResponse
        session.answeredLoader = loader
        var headers: [String: String] = [:]
        for (key, value) in http?.allHeaderFields ?? [:] { headers["\(key)"] = "\(value)" }
        later(session) { [weak self] in
            self?.emit(session, "Network.responseReceived", [
                "requestId": loader, "loaderId": loader, "timestamp": Self.now, "type": "Document", "frameId": Self.mainFrameID(session), "hasExtraInfo": false,
                "response": [
                    "url": response.url?.absoluteString ?? "", "status": http?.statusCode ?? 200, "headers": headers, "mimeType": response.mimeType ?? "",
                    "statusText": http.map { HTTPURLResponse.localizedString(forStatusCode: $0.statusCode) } ?? "", "connectionReused": false, "connectionId": 0,
                    "encodedDataLength": 0, "securityState": response.url?.scheme == "https" ? "secure" : "insecure",
                ],
            ])
        }
    }

    func committed(_ tab: WebTab) {
        guard let session = session(of: tab) else { return }
        if let context = ExtensionManager.shared.contexts[session.extensionID], !Self.canAccess(tab.loadedWebView?.url, tab: tab, context: context) {
            return end(session, reason: "target_closed")
        }
        let loader = session.nextLoader ?? UUID().uuidString
        session.nextLoader = nil
        session.loader = loader
        session.documents = [:]
        session.worlds = [:]
        session.hasLoaded = false
        session.hasDocument = true
        letGo(session, .gone)
        let url = tab.loadedWebView?.url
        // A page WebKit kept, on the way back or forward, has no response of its own, which clients wait for.
        if session.network, session.answeredLoader != loader, let url,
           let kept = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"]) { received(kept, for: tab) }
        later(session) { [weak self] in
            guard let self, session.loader == loader else { return }
            if session.runtime { self.emit(session, "Runtime.executionContextsCleared", [:]) }
            if session.page {
                self.emit(session, "Page.frameNavigated", ["type": "Navigation", "frame": [
                    "id": Self.mainFrameID(session), "loaderId": loader, "url": url?.absoluteString ?? "", "domainAndRegistry": "", "mimeType": "text/html",
                    "securityOrigin": url.map(Self.origin) ?? "", "secureContextType": url?.scheme == "https" ? "Secure" : "InsecureScheme",
                    "crossOriginIsolatedContextType": "NotIsolated", "gatedAPIFeatures": [String](),
                ]])
            }
            self.lifecycle(session, "init", frame: Self.mainFrameID(session), loader: loader)
            self.lifecycle(session, "commit", frame: Self.mainFrameID(session), loader: loader)
            await self.look(session)
            let answer = session.navigation
            session.navigation = nil
            answer?(nil)
            Task { await self.waitForDocument(session, loader) }
        }
    }

    private func waitForDocument(_ session: Session, _ loader: String) async {
        guard let view = session.tab?.loadedWebView else { return }
        _ = try? await script("new Promise(done => document.readyState !== 'loading' ? done() : document.addEventListener('DOMContentLoaded', () => done(), { once: true }))",
                              in: nil, of: view, session: session)
        later(session) { [weak self] in
            guard let self, session.loader == loader else { return }
            if session.page { self.emit(session, "Page.domContentEventFired", ["timestamp": Self.now]) }
            self.lifecycle(session, "DOMContentLoaded", frame: Self.mainFrameID(session), loader: loader)
            if session.runtime || session.page { self.framesChanged(session) }
        }
    }

    func finished(_ tab: WebTab) {
        guard let session = session(of: tab) else { return }
        let loader = session.loader
        session.hasLoaded = true
        later(session) { [weak self] in
            // The document's own event first, which another script is about to tell of.
            try? await Task.sleep(for: .milliseconds(30))
            self?.later(session) {
                guard let self, session.loader == loader else { return }
                await self.look(session)
                let main = Self.mainFrameID(session)
                if session.network { self.emit(session, "Network.loadingFinished", ["requestId": loader, "timestamp": Self.now, "encodedDataLength": 0]) }
                if session.page {
                    self.emit(session, "Page.loadEventFired", ["timestamp": Self.now])
                    self.emit(session, "Page.frameStoppedLoading", ["frameId": main])
                }
                self.lifecycle(session, "load", frame: main, loader: loader)
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard session.loader == loader else { return }
                    for name in ["firstPaint", "firstContentfulPaint", "networkAlmostIdle", "networkIdle"] { self.lifecycle(session, name, frame: main, loader: loader) }
                }
            }
        }
    }

    func failed(_ tab: WebTab, _ error: Error) {
        guard let session = session(of: tab) else { return }
        let error = error as NSError, loader = session.nextLoader
        session.nextLoader = nil
        let text = switch error.code {
        case NSURLErrorCancelled, 102: "net::ERR_ABORTED"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: "net::ERR_NAME_NOT_RESOLVED"
        case NSURLErrorCannotConnectToHost: "net::ERR_CONNECTION_REFUSED"
        case NSURLErrorTimedOut: "net::ERR_TIMED_OUT"
        case NSURLErrorNotConnectedToInternet: "net::ERR_INTERNET_DISCONNECTED"
        default: "net::ERR_FAILED"
        }
        later(session) { [weak self] in
            if let loader, session.network { self?.emit(session, "Network.loadingFailed", ["requestId": loader, "timestamp": Self.now, "type": "Document", "errorText": text, "canceled": text == "net::ERR_ABORTED"]) }
            if session.page { self?.emit(session, "Page.frameStoppedLoading", ["frameId": Self.mainFrameID(session)]) }
        }
        let answer = session.navigation
        session.navigation = nil
        answer?(text)
    }

    /// The page changed its address by itself, without loading another.
    func addressChanged(_ tab: WebTab, to url: URL) {
        guard let session = session(of: tab), session.nextLoader == nil, var main = session.main, main.url != url.absoluteString, tab.loadedWebView?.isLoading == false else { return }
        main.url = url.absoluteString
        session.documents[main.context] = main
        guard session.page else { return }
        later(session) { [weak self] in
            self?.emit(session, "Page.navigatedWithinDocument", ["frameId": main.frameID, "url": main.url, "navigationType": "historyApi"])
        }
    }

    /// A frame of the page is loading something. A page has many, so they're looked at together.
    func framesChanged(_ tab: WebTab) { if let session = session(of: tab), session.runtime || session.page { framesChanged(session) } }

    private func framesChanged(_ session: Session) {
        guard !looksSoon.contains(ObjectIdentifier(session)) else { return }
        looksSoon.insert(ObjectIdentifier(session))
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self else { return }
            self.looksSoon.remove(ObjectIdentifier(session))
            self.later(session) { await self.look(session) }
        }
    }
    private var looksSoon: Set<ObjectIdentifier> = []

    /// The tab has another web view, for another kind of page or after its old one was let go.
    func webViewMade(_ view: WKWebView, for tab: WebTab) {
        guard let session = session(of: tab) else { return }
        prepare(view, session)
        DispatchQueue.main.async { self.stayInWindow(tab) }
    }

    func webViewGone(_ tab: WebTab) {
        guard let session = session(of: tab) else { return }
        session.documents = [:]
        session.worlds = [:]
        session.installed = []
        letGo(session, .gone)
    }

    private static func origin(_ url: URL) -> String {
        guard let scheme = url.scheme, let host = url.host() else { return "null" }
        return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
    }

    // MARK: Scripts of every document

    private func prepare(_ view: WKWebView, _ session: Session) {
        let controller = view.configuration.userContentController
        controller.removeScriptMessageHandler(forName: DebuggerPage.handler)
        controller.add(receiver, name: DebuggerPage.handler)
        session.installed = []
        installScripts(session)
    }

    /// What a document is to watch for, as a script.
    private func watching(_ session: Session) -> String {
        var steps: [String] = []
        if session.runtime { steps.append("E.watchConsole();") }
        if session.network { steps.append("E.watchNetwork(true);") }
        if let patterns = session.patterns { steps.append("E.intercept(\(Self.json(patterns)));") }
        for name in session.bindings.sorted() { steps.append("E.bind(\(Self.json(name)));") }
        return steps.joined(separator: " ")
    }

    private func installScripts(_ session: Session) {
        guard let controller = session.tab?.loadedWebView?.configuration.userContentController else { return }
        ExtensionContentScripts.remove(session.installed, from: controller)
        var scripts: [WKUserScript] = []
        func add(_ source: String) { scripts.append(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)) }
        let watch = watching(session)
        if !watch.isEmpty { add("(() => { \(DebuggerPage.engine) const E = window.__tuffCDP; \(watch) })();") }
        for script in session.newDocumentScripts { add(script.source) }
        scripts.forEach(controller.addUserScript)
        session.installed = scripts
    }

    /// For documents to come, and those that are here.
    private func watchChanged(_ session: Session, now step: String) async {
        installScripts(session)
        guard let view = session.tab?.loadedWebView else { return }
        if session.documents.isEmpty { await look(session) }
        for document in session.documents.values { _ = try? await script(step, in: document, of: view) }
    }

    private final class Receiver: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                guard let view = message.webView, let session = ExtensionDebugger.shared.sessions.first(where: { $0.tab?.loadedWebView === view }),
                      let text = message.body as? String, let body = Self.object(text), let method = body["method"] as? String else { return }
                let params = body["params"] as? [String: Any] ?? [:]
                // Requests are numbered by the document they're from.
                let number = (params["requestId"] as? String)?.replacingOccurrences(of: "interception-", with: "").split(separator: ".").first.flatMap { Int($0) }
                let context = params["executionContextId"] as? Int ?? (params["exceptionDetails"] as? [String: Any])?["executionContextId"] as? Int ?? number ?? 0
                ExtensionDebugger.shared.pass(method, params, from: context, session)
            }
        }

        private static func object(_ text: String) -> [String: Any]? { try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] }
    }

    /// Something a document told of. The page could send it too, so only what's being watched for goes on.
    private func pass(_ method: String, _ params: [String: Any], from context: Int, _ session: Session) {
        guard let document = session.documents[context] else {
            // Its first scripts ran before Tuff got to look at it.
            if session.early.count < 500 { session.early.append((method, params, context)) }
            return framesChanged(session)
        }
        var params = params
        switch method {
        case "Runtime.consoleAPICalled", "Runtime.exceptionThrown":
            guard session.runtime else { return }
        case "Runtime.bindingCalled":
            guard let name = params["name"] as? String, session.bindings.contains(name) else { return }
        case "Network.requestWillBeSent", "Network.responseReceived", "Network.loadingFinished", "Network.loadingFailed":
            guard session.network else { return }
            params["frameId"] = document.frameID
            if params["loaderId"] != nil { params["loaderId"] = session.loader }
        case "Fetch.requestPaused":
            guard session.patterns != nil else { return }
            params["frameId"] = document.frameID
        default: return
        }
        emit(session, method, params)
    }

    // MARK: Running script in a document

    static func json(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    private enum ScriptError: Error {
        /// It isn't one expression, or no script at all.
        case syntax(String)
        case failed(Error)
    }

    /// What `expression` comes to, with `E` for the document's engine and `a` for `arguments`.
    @discardableResult
    func script(_ expression: String, _ arguments: [String: Any] = [:], in document: Document?, frame: WKFrameInfo? = nil, of view: WKWebView, session: Session? = nil) async throws -> Any? {
        let body = """
        const E = window.__tuffCDP;
        if (!E) return '"__missing"';
        try {
          const value = await (\(expression)
          );
          return JSON.stringify(value === undefined ? null : value);
        } catch (error) { return JSON.stringify({ __failure: String(error && error.message || error) }); }
        """
        let target = frame ?? document?.frame
        for attempt in 0..<2 {
            let text = try await call(body, ["a": arguments], in: target, of: view, session: session) as? String ?? "null"
            guard text != "\"__missing\"" else {
                guard attempt == 0 else { break }
                // Another document than the one that was meant.
                if document != nil { throw Failure.gone }
                _ = try await call(DebuggerPage.engine + "return true;", [:], in: target, of: view, session: session)
                continue
            }
            let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
            if let message = (value as? [String: Any])?["__failure"] as? String { throw Failure.server(message) }
            return value is NSNull ? nil : value
        }
        throw Failure.gone
    }

    /// Never left waiting by a page that goes away meanwhile.
    private func call(_ body: String, _ arguments: [String: Any], in frame: WKFrameInfo?, of view: WKWebView, session: Session?) async throws -> Any? {
        let id = UUID()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            var answered = false
            func answer(_ result: Result<Any?, Error>) {
                guard !answered else { return }
                answered = true
                session?.waiting[id] = nil
                continuation.resume(with: result)
            }
            session?.waiting[id] = { answer(.failure($0)) }
            view.callAsyncJavaScript(body, arguments: arguments, in: frame, in: .page) { result in
                switch result {
                case .success(let value): answer(.success(value))
                case .failure(let error):
                    let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                    if let message, message.hasPrefix("SyntaxError") { return answer(.failure(ScriptError.syntax(message))) }
                    answer(.failure(message.map { Failure.server($0) } ?? .gone))
                }
            }
        }
    }

    // MARK: Which document a command is for

    private func main(_ session: Session) async throws -> Document {
        if let main = session.main { return main }
        await look(session)
        guard let main = session.main else { throw Failure.gone }
        return main
    }

    /// The document something the extension holds belongs to: values are "document.number", nodes number in its millions.
    private func document(_ params: [String: Any], _ session: Session) async throws -> Document {
        if let object = params["objectId"] as? String ?? params["promiseObjectId"] as? String ?? params["searchId"] as? String {
            guard let context = object.split(separator: ".").first.flatMap({ Int($0) }), let found = session.documents[context] else {
                throw Failure.server("Could not find object with given id")
            }
            return found
        }
        if let node = [params["nodeId"], params["backendNodeId"]].compactMap({ $0 as? Int }).first(where: { $0 != 0 }) {
            guard let found = session.documents[node / 1_000_000] else { throw Failure.server("Could not find node with given id") }
            return found
        }
        if let context = params["executionContextId"] as? Int ?? params["contextId"] as? Int ?? (params["uniqueContextId"] as? String).flatMap({ Int($0) }) {
            guard let found = session.documents[session.worlds[context] ?? context] else { throw Failure.server("Cannot find context with specified id") }
            return found
        }
        if let id = params["frameId"] as? String, id != Self.mainFrameID(session) {
            if let found = session.documents.values.first(where: { $0.frameID == id }) { return found }
            await look(session)
            guard let found = session.documents.values.first(where: { $0.frameID == id }) else { throw Failure.server("Frame with the given id was not found.") }
            return found
        }
        return try await main(session)
    }

    private func child(_ index: Int, of document: Document, _ session: Session) async -> Document? {
        let path = document.path + [index]
        if let found = session.document(at: path) { return found }
        await look(session)
        return session.document(at: path)
    }

    /// Where a document begins in the page.
    private func offset(of document: Document, _ session: Session, _ view: WKWebView) async -> CGPoint {
        var point = CGPoint.zero, document = document
        while let index = document.path.last, let parent = session.document(at: Array(document.path.dropLast())) {
            guard let owner = try? await script("E.dom('frameOwner', a)", ["index": index], in: parent, of: view, session: session) as? [String: Any] else { break }
            point.x += (owner["x"] as? NSNumber)?.doubleValue ?? 0
            point.y += (owner["y"] as? NSNumber)?.doubleValue ?? 0
            document = parent
        }
        return point
    }

    // MARK: Commands

    func sendCommand(_ args: [String: Any], context: WKWebExtensionContext, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) throws {
        let session = try session(args, context), method = args["method"] as? String ?? "", params = args["params"] as? [String: Any] ?? [:]
        guard let tab = session.tab else { throw Failure.server("The tab is gone.") }
        if let url = tab.loadedWebView?.url, !Self.canAccess(url, tab: tab, context: context) {
            end(session, reason: "target_closed")
            throw Failure("Cannot access contents of url \"\(url.absoluteString)\".")
        }
        stayAwake(session)
        stayInWindow(tab)
        let run = { @MainActor [weak self] in
            guard let self else { return }
            do {
                finish(try await self.run(method, params, session, tab, context))
            } catch ScriptError.syntax(let message) {
                fail(Failure.server(message))
            } catch {
                fail(error)
            }
        }
        guard method.hasPrefix("Input.") else {
            Task { await run() }
            return
        }
        let before = session.lastInput
        session.lastInput = Task {
            await before?.value
            await run()
        }
    }

    private func run(_ method: String, _ params: [String: Any], _ session: Session, _ tab: WebTab, _ context: WKWebExtensionContext) async throws -> [String: Any] {
        let view = tab.webView, parts = method.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw Failure.notFound(method) }
        switch parts[0] {
        case "Input": return try await input(parts[1], params, session, view)
        case "Runtime": return try await runtime(parts[1], params, session, view)
        case "Page": return try await page(parts[1], params, session, tab, view, context)
        case "DOM", "CSS", "Accessibility": return try await dom(parts[0], parts[1], params, session, view)
        case "Network", "Storage", "Fetch": return try await network(parts[0], parts[1], params, session, view, context)
        case "Target": return try target(parts[1], params, session, tab)
        default: break
        }
        switch method {
        case "IO.read":
            guard let handle = params["handle"] as? String, let stream = session.streams[handle] else { throw Failure.server("Invalid stream handle") }
            let from = params["offset"] as? Int ?? stream.read, size = max(params["size"] as? Int ?? 1 << 20, 1)
            let part = stream.data.dropFirst(max(from, 0)).prefix(size)
            session.streams[handle]?.read = max(from, 0) + part.count
            return ["base64Encoded": true, "data": part.base64EncodedString(), "eof": max(from, 0) + part.count >= stream.data.count]
        case "IO.close": session.streams[params["handle"] as? String ?? ""] = nil
        case "Emulation.setUserAgentOverride": setUserAgent(params["userAgent"] as? String, session, view)
        case "Emulation.setEmulatedMedia":
            let scheme = (params["features"] as? [[String: Any]])?.first { $0["name"] as? String == "prefers-color-scheme" }?["value"] as? String
            view.overrideUserInterfaceStyle = scheme == "dark" ? .dark : scheme == "light" ? .light : .unspecified
        case "Browser.getVersion":
            let agent = try? await script("navigator.userAgent", in: nil, of: view, session: session) as? String
            return ["protocolVersion": "1.3", "product": "Chrome/\(BrowserVersions.chromeMajorVersion()).0.0.0", "revision": "", "userAgent": agent ?? "", "jsVersion": ""]
        case "Performance.getMetrics": return ["metrics": [["name": "Timestamp", "value": Self.now]]]
        case "Schema.getDomains": return ["domains": [[String: Any]]()]
        // A phone's page is as large as the screen lets it be, whatever is asked; the rest there's nothing to do for.
        case "Emulation.setDeviceMetricsOverride", "Emulation.clearDeviceMetricsOverride", "Emulation.setFocusEmulationEnabled", "Emulation.setTouchEmulationEnabled",
             "Emulation.setEmitTouchEventsForMouse", "Emulation.setScrollbarsHidden", "Emulation.setDefaultBackgroundColorOverride", "Emulation.setAutoDarkModeOverride",
             "Emulation.setIdleOverride", "Emulation.clearIdleOverride", "Emulation.setCPUThrottlingRate", "Security.setIgnoreCertificateErrors",
             "Performance.enable", "Security.enable", "Inspector.enable", "Audits.enable", "Overlay.enable", "ServiceWorker.enable", "DOMStorage.enable", "HeapProfiler.enable",
             "Profiler.enable", "Performance.setTimeDomain", "Overlay.hideHighlight", "Overlay.highlightNode", "Overlay.setShowViewportSizeOnResize", "Log.enable", "Log.disable", "Log.clear", "Log.startViolationsReport":
            break
        default: guard parts[1] == "disable" else { throw Failure.notFound(method) }
        }
        return [:]
    }

    private func setUserAgent(_ agent: String?, _ session: Session, _ view: WKWebView) {
        if session.userAgent == nil { session.userAgent = .some(view.customUserAgent) }
        view.customUserAgent = agent.flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: Input

    private func input(_ method: String, _ params: [String: Any], _ session: Session, _ view: WKWebView) async throws -> [String: Any] {
        func number(_ key: String) -> Double? { (params[key] as? NSNumber)?.doubleValue }
        switch method {
        case "dispatchMouseEvent", "emulateTouchFromMouseEvent":
            guard number("x") != nil, number("y") != nil else { throw Failure.invalid("x, y: double value expected") }
            // A finger's zoom would put everything elsewhere than the extension takes it for.
            resetZoom(view)
            try await send("mouse", params, session, view)
        case "dispatchTouchEvent":
            resetZoom(view)
            try await send("touch", params, session, view)
        case "dispatchKeyEvent":
            guard ["keyDown", "rawKeyDown", "keyUp", "char"].contains(params["type"] as? String ?? "") else { throw Failure.invalid("type: unknown key event type") }
            try await send("key", params, session, view)
        case "insertText", "imeSetComposition":
            guard let text = params["text"] as? String else { throw Failure.invalid("text: string value expected") }
            // What's being composed comes again, once it's settled.
            if method == "insertText" { try await send("insertText", ["text": text], session, view) }
        case "synthesizeTapGesture":
            guard let x = number("x"), let y = number("y") else { throw Failure.invalid("x, y: double value expected") }
            for _ in 0..<max(1, Int(number("tapCount") ?? 1)) {
                try await send("touch", ["type": "touchStart", "touchPoints": [["x": x, "y": y]]], session, view)
                try await send("touch", ["type": "touchEnd", "touchPoints": [[String: Any]]()], session, view)
            }
        case "synthesizeScrollGesture":
            guard let x = number("x"), let y = number("y") else { throw Failure.invalid("x, y: double value expected") }
            try await send("mouse", ["type": "mouseWheel", "x": x, "y": y, "deltaX": -(number("xDistance") ?? 0), "deltaY": -(number("yDistance") ?? 0)], session, view)
        // What's dragged is dropped by the mouse's own events; nothing is ever handed over to be dropped with these.
        case "dispatchDragEvent": throw Failure.server("Tuff can't drop files on a page")
        case "setIgnoreInputEvents", "setInterceptDrags", "cancelDragging": break
        default: throw Failure.notFound("Input." + method)
        }
        return [:]
    }

    /// To the document it's for: the page, or a frame of another site's at that point or with the keyboard.
    private func send(_ kind: String, _ params: [String: Any], _ session: Session, _ view: WKWebView) async throws {
        var document = try await main(session), params = params
        for _ in 0..<8 {
            let answer: [String: Any]
            do {
                answer = try await script("E.quietly(() => E.\(kind)(a))", params, in: document, of: view, session: session) as? [String: Any] ?? [:]
            } catch where !view.isLoading && session.documents[document.context] != nil {
                throw error
            } catch {
                // It led to another page, which is as it should be.
                return
            }
            guard let index = answer["into"] as? Int, let next = await child(index, of: document, session) else { return }
            document = next
            for key in ["x", "y"] { if let value = answer[key] { params[key] = value } }
            if let points = params["touchPoints"] as? [[String: Any]], let dx = (answer["dx"] as? NSNumber)?.doubleValue, let dy = (answer["dy"] as? NSNumber)?.doubleValue {
                params["touchPoints"] = points.map { point in
                    var point = point
                    point["x"] = ((point["x"] as? NSNumber)?.doubleValue ?? 0) - dx
                    point["y"] = ((point["y"] as? NSNumber)?.doubleValue ?? 0) - dy
                    return point
                }
            }
        }
    }

    private func resetZoom(_ view: WKWebView) {
        let scroll = view.scrollView
        if scroll.zoomScale > scroll.minimumZoomScale + 0.01, scroll.zoomScale > 1.01 { scroll.setZoomScale(max(1, scroll.minimumZoomScale), animated: false) }
    }

    // MARK: Runtime

    private func runtime(_ method: String, _ params: [String: Any], _ session: Session, _ view: WKWebView) async throws -> [String: Any] {
        func result(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
        switch method {
        case "enable":
            let first = !session.runtime
            if session.documents.isEmpty { await look(session) }
            session.runtime = true
            for document in session.documents.values.sorted(by: { $0.path.count < $1.path.count }) { announce(document, session) }
            if first { await watchChanged(session, now: "E.watchConsole()") }
        case "disable":
            session.runtime = false
            installScripts(session)
        case "evaluate":
            guard let source = params["expression"] as? String else { throw Failure.invalid("expression: string value expected") }
            return try await evaluate(source, params, in: try await document(params, session), session, view)
        case "callFunctionOn":
            guard let function = params["functionDeclaration"] as? String else { throw Failure.invalid("functionDeclaration: string value expected") }
            let document = try await document(params, session)
            for argument in params["arguments"] as? [[String: Any]] ?? [] {
                if let id = argument["objectId"] as? String, id.split(separator: ".").first.map(String.init) != "\(document.context)" {
                    throw Failure.server("Argument should belong to the same JavaScript world as target object")
                }
            }
            return result(try await script("E.quietly(() => E.call((\(function)\n), a))", params, in: document, of: view, session: session))
        case "getProperties": return result(try await script("E.properties(a)", params, in: try await document(params, session), of: view, session: session))
        case "awaitPromise": return result(try await script("E.awaitPromise(a)", params, in: try await document(params, session), of: view, session: session))
        case "releaseObject":
            if let document = try? await document(params, session) { _ = try? await script("E.release(a.objectId)", params, in: document, of: view, session: session) }
        case "releaseObjectGroup":
            for document in session.documents.values { _ = try? await script("E.releaseGroup(a.objectGroup)", params, in: document, of: view, session: session) }
        case "addBinding":
            guard let name = params["name"] as? String else { throw Failure.invalid("name: string value expected") }
            session.bindings.insert(name)
            await watchChanged(session, now: "E.bind(\(Self.json(name)))")
        case "removeBinding":
            guard let name = params["name"] as? String else { throw Failure.invalid("name: string value expected") }
            session.bindings.remove(name)
            await watchChanged(session, now: "E.unbind(\(Self.json(name)))")
        case "runIfWaitingForDebugger", "discardConsoleEntries", "setAsyncCallStackDepth", "setMaxCallStackSizeToCapture", "setCustomObjectFormatterEnabled": break
        case "getIsolateId": return ["id": Self.mainFrameID(session)]
        case "getHeapUsage": return ["usedSize": 0, "totalSize": 0]
        default: throw Failure.notFound("Runtime." + method)
        }
        return [:]
    }

    private func evaluate(_ source: String, _ params: [String: Any], in document: Document, _ session: Session, _ view: WKWebView) async throws -> [String: Any] {
        var options = params
        options["expression"] = nil
        let repl = params["replMode"] as? Bool == true
        if repl { options["awaitPromise"] = true }
        // One expression, first of all, which needn't be let by the page's rules for scripts.
        let expression = source.replacing(/[\s;]+$/, with: "")
        do {
            return try await script("E.quietly(() => E.evaluate(\(repl ? "async " : "")function () { return (\(expression)\n); }, a))", options, in: document, of: view, session: session) as? [String: Any] ?? [:]
        } catch ScriptError.syntax {}
        // Then a script, for what its last line comes to.
        if repl, source.contains("await") {
            do {
                return try await script("E.quietly(() => E.evaluate(async function () { \(source)\n }, a))", options, in: document, of: view, session: session) as? [String: Any] ?? [:]
            } catch ScriptError.syntax {}
        }
        let answer = try await script("E.quietly(() => E.script(a.source, a.options))", ["source": source, "options": options], in: document, of: view, session: session) as? [String: Any] ?? [:]
        guard answer["blocked"] as? Bool == true else { return answer }
        return await withCheckedContinuation { continuation in
            view.evaluateJavaScript(source, in: document.frame, in: .page) { result in
                switch result {
                case .success(let value): continuation.resume(returning: ["result": Self.remote(value)])
                case .failure(let error):
                    let info = (error as NSError).userInfo
                    guard let message = info["WKJavaScriptExceptionMessage"] as? String else {
                        // Something that can't leave the page.
                        return continuation.resume(returning: ["result": ["type": "undefined"]])
                    }
                    let exception: [String: Any] = ["type": "object", "subtype": "error", "className": message.split(separator: ":").first.map(String.init) ?? "Error", "description": message]
                    continuation.resume(returning: ["result": exception, "exceptionDetails": [
                        "exceptionId": 1, "text": "Uncaught", "lineNumber": info["WKJavaScriptExceptionLineNumber"] as? Int ?? 0,
                        "columnNumber": info["WKJavaScriptExceptionColumnNumber"] as? Int ?? 0, "exception": exception,
                    ]])
                }
            }
        }
    }

    private static func remote(_ value: Any?) -> [String: Any] {
        switch value {
        case nil: ["type": "undefined"]
        case is NSNull: ["type": "object", "subtype": "null", "value": NSNull()]
        case let text as String: ["type": "string", "value": text]
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): ["type": "boolean", "value": number.boolValue]
        case let number as NSNumber: ["type": "number", "value": number, "description": number.stringValue]
        case let list as [Any] where JSONSerialization.isValidJSONObject(list): ["type": "object", "subtype": "array", "className": "Array", "description": "Array(\(list.count))", "value": list]
        case let object as [String: Any] where JSONSerialization.isValidJSONObject(object): ["type": "object", "className": "Object", "description": "Object", "value": object]
        case let other?: ["type": "object", "className": "Object", "description": "\(other)"]
        }
    }

    // MARK: Page

    private func page(_ method: String, _ params: [String: Any], _ session: Session, _ tab: WebTab, _ view: WKWebView, _ context: WKWebExtensionContext) async throws -> [String: Any] {
        switch method {
        case "enable": session.page = true
        case "disable": session.page = false
        case "setLifecycleEventsEnabled":
            session.lifecycle = params["enabled"] as? Bool ?? true
            // What has happened already is told of again.
            if session.lifecycle, session.hasDocument {
                let main = Self.mainFrameID(session)
                for name in ["init", "commit"] + (session.hasLoaded ? ["DOMContentLoaded", "load", "networkAlmostIdle", "networkIdle"] : []) { lifecycle(session, name, frame: main, loader: session.loader) }
            }
        case "navigate":
            guard let text = params["url"] as? String, let url = URL(string: text), let scheme = url.scheme?.lowercased() else { throw Failure.server("Cannot navigate to invalid URL") }
            guard ["http", "https"].contains(scheme) || text.lowercased() == "about:blank" || ExtensionManager.shared.context(forPage: url) === context else {
                throw Failure.server("Cannot navigate to a \(scheme):// URL.")
            }
            guard Self.canAccess(url, tab: tab, context: context) else {
                throw Failure("Cannot access contents of url \"\(url.absoluteString)\". Extension manifest must request permission to access this host.")
            }
            return try await navigate(to: url, session, tab)
        case "reload":
            if params["ignoreCache"] as? Bool == true { view.reloadFromOrigin() } else { view.reload() }
        case "stopLoading": view.stopLoading()
        case "getNavigationHistory":
            let list = view.backForwardList, items = list.backList + (list.currentItem.map { [$0] } ?? []) + list.forwardList
            return ["currentIndex": list.backList.count, "entries": items.enumerated().map { index, item in
                ["id": index, "url": item.url.absoluteString, "userTypedURL": item.initialURL.absoluteString, "title": item.title ?? "", "transitionType": "link"] as [String: Any]
            }]
        case "navigateToHistoryEntry":
            let list = view.backForwardList, items = list.backList + (list.currentItem.map { [$0] } ?? []) + list.forwardList
            guard let index = params["entryId"] as? Int, items.indices.contains(index) else { throw Failure.server("No entry with passed id") }
            view.go(to: items[index])
        case "bringToFront":
            ExtensionManager.shared.closePopup()
            tab.browser?.showPage(tab)
        case "close": DispatchQueue.main.async { tab.browser?.close(tab) }
        case "handleJavaScriptDialog":
            guard let answer = session.answerDialog else { throw Failure.server("No dialog is showing") }
            session.answerDialog = nil
            answer(params["accept"] as? Bool ?? false, params["promptText"] as? String)
        case "getFrameTree", "getResourceTree":
            await look(session)
            let main = try await main(session)
            return ["frameTree": tree(main, session)]
        case "createIsolatedWorld":
            let document = try await document(["frameId": params["frameId"] ?? Self.mainFrameID(session)], session)
            return ["executionContextId": makeWorld(params["worldName"] as? String ?? "", in: document, session)]
        case "addScriptToEvaluateOnNewDocument", "addScriptToEvaluateOnLoad":
            guard let source = params["source"] as? String ?? params["scriptSource"] as? String else { throw Failure.invalid("source: string value expected") }
            let id = "\(session.nextScript)"
            session.nextScript += 1
            session.newDocumentScripts.append((id, source, params["worldName"] as? String))
            installScripts(session)
            if params["runImmediately"] as? Bool == true { view.evaluateJavaScript(source, in: nil, in: .page) }
            return ["identifier": id]
        case "removeScriptToEvaluateOnNewDocument", "removeScriptToEvaluateOnLoad":
            session.newDocumentScripts.removeAll { $0.id == params["identifier"] as? String }
            installScripts(session)
        case "setDocumentContent":
            guard let html = params["html"] as? String else { throw Failure.invalid("html: string value expected") }
            try await script("document.open(), document.write(a.html), document.close()", ["html": html], in: try await document(params, session), of: view, session: session)
        case "getLayoutMetrics": return try await script("E.metrics()", in: try await main(session), of: view, session: session) as? [String: Any] ?? [:]
        case "captureScreenshot": return ["data": try await screenshot(params, session, view)]
        case "printToPDF":
            let configuration = WKPDFConfiguration()
            let data = try await view.pdf(configuration: configuration)
            guard params["transferMode"] as? String == "ReturnAsStream" else { return ["data": data.base64EncodedString()] }
            let handle = UUID().uuidString
            session.streams[handle] = (data, 0)
            return ["data": "", "stream": handle]
        case "getAppManifest": return ["url": "", "errors": [[String: Any]]()]
        case "setInterceptFileChooserDialog", "setBypassCSP", "setAdBlockingEnabled", "setDownloadBehavior", "startScreencast", "stopScreencast", "screencastFrameAck", "setWebLifecycleState", "setFontFamilies": break
        default: throw Failure.notFound("Page." + method)
        }
        return [:]
    }

    private func tree(_ document: Document, _ session: Session) -> [String: Any] {
        var tree: [String: Any] = ["frame": described(document, session)]
        let children = session.documents.values.filter { $0.parentPath == document.path }.sorted { ($0.path.last ?? 0) < ($1.path.last ?? 0) }
        if !children.isEmpty { tree["childFrames"] = children.map { self.tree($0, session) } }
        return tree
    }

    /// Answers once the new page is there, or can't be.
    private func navigate(to url: URL, _ session: Session, _ tab: WebTab) async throws -> [String: Any] {
        let frame = Self.mainFrameID(session)
        if let now = tab.loadedWebView?.url, url.fragment() != nil, now.absoluteString.prefix(while: { $0 != "#" }) == url.absoluteString.prefix(while: { $0 != "#" }) {
            tab.load(url)
            return ["frameId": frame]
        }
        session.navigation?("net::ERR_ABORTED")
        let loader = UUID().uuidString
        session.nextLoader = loader
        let failure: String? = await withCheckedContinuation { continuation in
            var answered = false
            session.navigation = { failure in
                guard !answered else { return }
                answered = true
                continuation.resume(returning: failure)
            }
            let answer = session.navigation
            tab.load(url)
            _ = tab.webView
            Task {
                try? await Task.sleep(for: .seconds(45))
                answer?(nil)
            }
        }
        var answer: [String: Any] = ["frameId": frame, "loaderId": loader]
        if let failure { answer["errorText"] = failure }
        return answer
    }

    /// As large as the page's own pixels, whatever the view shows it at: extensions work out places on the page from it.
    private func screenshot(_ params: [String: Any], _ session: Session, _ view: WKWebView) async throws -> String {
        resetZoom(view)
        let about = "E.quietly(() => ({ x: scrollX, y: scrollY, width: innerWidth, height: innerHeight, scale: devicePixelRatio, fullWidth: document.documentElement.scrollWidth, fullHeight: document.documentElement.scrollHeight }))"
        guard let page = try await script(about, in: nil, of: view, session: session) as? [String: NSNumber] else { throw Failure.server("Unable to capture screenshot") }
        func value(_ key: String) -> Double { page[key]?.doubleValue ?? 0 }
        let shown = CGRect(x: value("x"), y: value("y"), width: value("width"), height: value("height"))
        var area = shown, scale = max(value("scale"), 1)
        if let clip = params["clip"] as? [String: Any] {
            func number(_ key: String) -> Double { (clip[key] as? NSNumber)?.doubleValue ?? 0 }
            area = CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height"))
            if let more = (clip["scale"] as? NSNumber)?.doubleValue, more > 0 { scale *= more }
        } else if params["captureBeyondViewport"] as? Bool == true {
            area = CGRect(x: 0, y: 0, width: max(value("fullWidth"), shown.width), height: max(value("fullHeight"), shown.height))
        }
        guard area.width >= 1, area.height >= 1, shown.width > 0 else { throw Failure.server("Unable to capture screenshot") }
        // A very long page is drawn smaller: as many pixels as it asks for wouldn't fit in memory.
        scale = min(scale, (50_000_000 / (area.width * area.height)).squareRoot())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: (area.width * scale).rounded(), height: (area.height * scale).rounded())
        let image: UIImage
        if shown.insetBy(dx: -2, dy: -2).contains(area) || params["captureBeyondViewport"] as? Bool != true && area.intersects(shown) {
            let configuration = WKSnapshotConfiguration(), page = await ExtensionTab.pageArea(of: view).area, origin = page.isNull ? .zero : page.origin
            let points = view.scrollView.zoomScale * view.pageZoom
            configuration.rect = CGRect(x: origin.x + (area.minX - shown.minX) * points, y: origin.y + (area.minY - shown.minY) * points, width: area.width * points, height: area.height * points)
            let taken = try await view.takeSnapshot(configuration: configuration)
            image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                taken.draw(in: CGRect(origin: .zero, size: size))
            }
        } else {
            // Beyond what's on screen the page has to be drawn anew.
            let configuration = WKPDFConfiguration()
            configuration.rect = area
            guard let document = CGDataProvider(data: try await view.pdf(configuration: configuration) as CFData).flatMap(CGPDFDocument.init), let sheet = document.page(at: 1) else {
                throw Failure.server("Unable to capture screenshot")
            }
            let box = sheet.getBoxRect(.mediaBox)
            image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                let drawing = context.cgContext
                drawing.translateBy(x: 0, y: size.height)
                drawing.scaleBy(x: size.width / max(box.width, 1), y: -size.height / max(box.height, 1))
                drawing.translateBy(x: -box.minX, y: -box.minY)
                drawing.drawPDFPage(sheet)
            }
        }
        let quality = (params["quality"] as? NSNumber)?.doubleValue ?? 80
        let png = (params["format"] as? String ?? "png") == "png"
        guard let data = png ? image.pngData() : image.jpegData(compressionQuality: min(max(quality / 100, 0.01), 1)) else { throw Failure.server("Unable to capture screenshot") }
        return data.base64EncodedString()
    }

    // MARK: The document

    private func dom(_ domain: String, _ method: String, _ params: [String: Any], _ session: Session, _ view: WKWebView) async throws -> [String: Any] {
        if ["enable", "disable", "markUndoableState", "setInspectedNode"].contains(method) { return [:] }
        if domain == "Accessibility" {
            guard ["getFullAXTree", "getPartialAXTree", "queryAXTree", "getRootAXNode", "getAXNodeAndAncestors"].contains(method) else { throw Failure.notFound("Accessibility." + method) }
            var params = params
            if ["getPartialAXTree", "getAXNodeAndAncestors", "getRootAXNode"].contains(method) { params["depth"] = 0 }
            let answer = try await script("E.accessibilityOf(a)", params, in: try await document(params, session), of: view, session: session) as? [String: Any] ?? [:]
            return method == "getRootAXNode" ? ["node": (answer["nodes"] as? [Any])?.first ?? [:]] : answer
        }
        switch method {
        case "getFrameOwner":
            let document = try await document(params, session)
            guard let index = document.path.last, let parent = session.document(at: Array(document.path.dropLast())) else { throw Failure.server("Frame with the given id was not found.") }
            let owner = try await script("E.dom('frameOwner', a)", ["index": index], in: parent, of: view, session: session) as? [String: Any] ?? [:]
            return ["backendNodeId": owner["backendNodeId"] ?? 0, "nodeId": owner["nodeId"] ?? 0]
        case "getNodeForLocation":
            var document = try await main(session), params = params
            while true {
                var answer = try await script("E.dom('getNodeForLocation', a)", params, in: document, of: view, session: session) as? [String: Any] ?? [:]
                guard let index = answer["into"] as? Int else {
                    answer["frameId"] = document.frameID
                    return answer
                }
                guard let next = await child(index, of: document, session) else { throw Failure.server("No node found at given location") }
                document = next
                params["inside"] = true
                params["x"] = answer["x"]
                params["y"] = answer["y"]
            }
        case "pushNodesByBackendIdsToFrontend": return ["nodeIds": params["backendNodeIds"] ?? [Int]()]
        case "setFileInputFiles": throw Failure.server("Tuff can’t choose files for a page on this device.")
        default: break
        }
        let document = try await document(params, session)
        var answer: Any?
        do {
            answer = try await script("E.dom(a.method, a.params)", ["method": method, "params": params], in: document, of: view, session: session)
        } catch let error as Failure where error.errorDescription?.contains("Unknown action") == true { throw Failure.notFound("\(domain).\(method)") }
        if !document.path.isEmpty, ["getBoxModel", "getContentQuads"].contains(method) {
            let offset = await offset(of: document, session, view)
            answer = Self.moved(answer, by: offset)
        }
        return named(answer, in: document, session) as? [String: Any] ?? [:]
    }

    /// The four corners in a list of numbers, elsewhere.
    private static func moved(_ value: Any?, by offset: CGPoint) -> Any? {
        if let quad = value as? [NSNumber], quad.count == 8 { return quad.enumerated().map { $0.element.doubleValue + ($0.offset % 2 == 0 ? offset.x : offset.y) } }
        if let list = value as? [Any] { return list.map { moved($0, by: offset) ?? NSNull() } }
        if let object = value as? [String: Any] { return object.mapValues { moved($0, by: offset) ?? NSNull() } }
        return value
    }

    /// Frames' elements with the names Tuff has for their frames.
    private func named(_ value: Any?, in document: Document, _ session: Session) -> Any? {
        if let list = value as? [Any] { return list.map { named($0, in: document, session) ?? NSNull() } }
        guard var object = value as? [String: Any] else { return value }
        if let index = object.removeValue(forKey: "__frame") as? Int, let frame = session.document(at: document.path + [index]) { object["frameId"] = frame.frameID }
        for key in ["root", "node", "children", "shadowRoots", "contentDocument", "nodes"] { if let inner = object[key] { object[key] = named(inner, in: document, session) } }
        return object
    }

    // MARK: Requests and cookies

    private func network(_ domain: String, _ method: String, _ params: [String: Any], _ session: Session, _ view: WKWebView, _ context: WKWebExtensionContext) async throws -> [String: Any] {
        let store = view.configuration.websiteDataStore.httpCookieStore
        func mayUse(_ cookie: HTTPCookie) -> Bool {
            let host = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            guard let url = URL(string: "\(cookie.isSecure ? "https" : "http")://\(host)\(cookie.path)") else { return false }
            return context.hasAccess(to: url)
        }
        switch domain + "." + method {
        case "Network.enable":
            session.network = true
            await watchChanged(session, now: "E.watchNetwork(true)")
        case "Network.disable":
            session.network = false
            await watchChanged(session, now: "E.watchNetwork(false)")
        case "Network.getResponseBody":
            let id = params["requestId"] as? String ?? ""
            if id == session.loader {
                let html = try await script("document.documentElement.outerHTML", in: try await main(session), of: view, session: session) as? String ?? ""
                return ["body": html, "base64Encoded": false]
            }
            guard let number = id.split(separator: ".").first.flatMap({ Int($0) }), let document = session.documents[number] else { throw Failure.server("No resource with given identifier found") }
            return try await script("E.body(a.id)", ["id": id], in: document, of: view, session: session) as? [String: Any] ?? [:]
        case "Network.setUserAgentOverride": setUserAgent(params["userAgent"] as? String, session, view)
        case "Network.getCookies", "Network.getAllCookies", "Storage.getCookies":
            var urls = (params["urls"] as? [String])?.compactMap(URL.init(string:))
            if method == "getCookies", domain == "Network", urls == nil { urls = session.documents.values.compactMap { URL(string: $0.url) } + [view.url].compactMap { $0 } }
            let found = await store.allCookies().filter { cookie in mayUse(cookie) && (urls.map { $0.contains { Self.goes(cookie, to: $0) } } ?? true) }
            return ["cookies": found.map(Self.described)]
        case "Network.setCookie": return ["success": await set(params, in: store, page: view.url, allowed: mayUse)]
        case "Network.setCookies", "Storage.setCookies":
            for cookie in params["cookies"] as? [[String: Any]] ?? [] where !(await set(cookie, in: store, page: view.url, allowed: mayUse)) { throw Failure.server("Invalid cookie fields") }
        case "Network.deleteCookies":
            guard let name = params["name"] as? String else { throw Failure.invalid("name: string value expected") }
            let host = (params["domain"] as? String)?.trimmingPrefix(".").lowercased() ?? ((params["url"] as? String).flatMap(URL.init(string:)) ?? view.url)?.host()?.lowercased()
            for cookie in await store.allCookies() where cookie.name == name && mayUse(cookie) {
                let domain = cookie.domain.trimmingPrefix(".").lowercased()
                if let host, host != domain, !host.hasSuffix("." + domain) { continue }
                if let path = params["path"] as? String, path != cookie.path { continue }
                await store.deleteCookie(cookie)
            }
        case "Network.clearBrowserCookies", "Storage.clearCookies": for cookie in await store.allCookies() where mayUse(cookie) { await store.deleteCookie(cookie) }
        case "Network.canClearBrowserCookies", "Network.canClearBrowserCache", "Network.canEmulateNetworkConditions": return ["result": method == "canClearBrowserCookies"]
        // WebKit has no such switches.
        case "Network.setCacheDisabled", "Network.setBypassServiceWorker", "Network.emulateNetworkConditions", "Network.setAttachDebugStack", "Network.clearBrowserCache", "Network.overrideNetworkState": break
        case "Fetch.enable":
            session.patterns = params["patterns"] as? [[String: Any]] ?? [["urlPattern": "*"]]
            await watchChanged(session, now: "E.intercept(\(Self.json(session.patterns ?? [])))")
        case "Fetch.disable":
            session.patterns = nil
            await watchChanged(session, now: "E.intercept(null)")
        case "Fetch.continueRequest", "Fetch.fulfillRequest", "Fetch.failRequest":
            let id = params["requestId"] as? String ?? ""
            guard let number = id.replacingOccurrences(of: "interception-", with: "").split(separator: ".").first.flatMap({ Int($0) }), let document = session.documents[number] else { throw Failure.server("Invalid InterceptionId.") }
            var decision = params
            decision["action"] = method == "continueRequest" ? "continue" : method == "fulfillRequest" ? "fulfill" : "fail"
            try await script("E.resolve(a.requestId, a)", decision, in: document, of: view, session: session)
        default: throw Failure.notFound("\(domain).\(method)")
        }
        return [:]
    }

    private func set(_ params: [String: Any], in store: WKHTTPCookieStore, page: URL?, allowed: (HTTPCookie) -> Bool) async -> Bool {
        let url = (params["url"] as? String).flatMap(URL.init(string:)) ?? page
        guard let name = params["name"] as? String, let value = params["value"] as? String, let domain = params["domain"] as? String ?? url?.host() else { return false }
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: params["path"] as? String ?? "/"]
        if let expires = (params["expires"] as? NSNumber)?.doubleValue, expires > 0 { properties[.expires] = Date(timeIntervalSince1970: expires) }
        if params["secure"] as? Bool ?? (url?.scheme == "https") { properties[.secure] = "TRUE" }
        if params["httpOnly"] as? Bool == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let site = params["sameSite"] as? String { properties[.sameSitePolicy] = HTTPCookieStringPolicy(rawValue: site.lowercased()) }
        guard let cookie = HTTPCookie(properties: properties), allowed(cookie) else { return false }
        await store.setCookie(cookie)
        return true
    }

    private static func goes(_ cookie: HTTPCookie, to url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        let domain = cookie.domain.lowercased()
        guard domain.hasPrefix(".") ? host == domain.dropFirst() || host.hasSuffix(domain) : host == domain else { return false }
        let path = url.path().isEmpty ? "/" : url.path()
        guard path == cookie.path || path.hasPrefix(cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/") else { return false }
        return !cookie.isSecure || url.scheme?.lowercased() == "https"
    }

    private static func described(_ cookie: HTTPCookie) -> [String: Any] {
        var about: [String: Any] = [
            "name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path, "expires": cookie.expiresDate?.timeIntervalSince1970 ?? -1,
            "size": cookie.name.utf8.count + cookie.value.utf8.count, "httpOnly": cookie.isHTTPOnly, "secure": cookie.isSecure, "session": cookie.expiresDate == nil,
            "priority": "Medium", "sourceScheme": cookie.isSecure ? "Secure" : "NonSecure", "sourcePort": cookie.isSecure ? 443 : 80,
        ]
        if let site = cookie.sameSitePolicy?.rawValue { about["sameSite"] = site.capitalized }
        return about
    }

    // MARK: Tabs

    private func info(_ tab: WebTab) -> [String: Any] {
        ["targetId": tab.id.uuidString, "type": "page", "title": tab.title, "url": tab.url?.absoluteString ?? "", "attached": tab.debugger != nil, "canAccessOpener": false]
    }

    private func target(_ method: String, _ params: [String: Any], _ session: Session, _ tab: WebTab) throws -> [String: Any] {
        let tabs = ExtensionManager.shared.window.tabs
        func named() throws -> WebTab {
            guard let id = params["targetId"] as? String else { return tab }
            guard let found = tabs.first(where: { $0.id.uuidString == id }) else { throw Failure.server("No target with given id found") }
            return found
        }
        switch method {
        case "getTargets": return ["targetInfos": tabs.map(info)]
        case "getTargetInfo": return ["targetInfo": info(try named())]
        case "createTarget":
            guard let text = params["url"] as? String, let url = URL(string: text.isEmpty ? "about:blank" : text), let browser = tab.browser,
                  ["http", "https", "about"].contains(url.scheme?.lowercased() ?? "") else { throw Failure.server("Cannot navigate to invalid URL") }
            let made = browser.openLink(url, from: tab)
            if params["background"] as? Bool == true { _ = made.webView } else { browser.showPage(made) }
            return ["targetId": made.id.uuidString]
        case "closeTarget":
            let closing = try named()
            // This is answered first.
            DispatchQueue.main.async { closing.browser?.close(closing) }
            return ["success": true]
        case "activateTarget":
            let shown = try named()
            shown.browser?.showPage(shown)
        case "setDiscoverTargets":
            session.discovers = params["discover"] as? Bool ?? false
            if session.discovers { for tab in tabs { emit(session, "Target.targetCreated", ["targetInfo": info(tab)]) } }
        case "getBrowserContexts": return ["browserContextIds": [String]()]
        // Frames come with their page, so there's nothing more to attach to.
        case "setAutoAttach", "setRemoteLocations": break
        default: throw Failure.notFound("Target." + method)
        }
        return [:]
    }

    // MARK: The page's dialogs

    /// Whether an extension is to hear of the page's `alert()` and the like, on screen or not.
    func hearsDialogs(_ tab: WebTab) -> Bool { session(of: tab)?.page == true }

    /// The extension hears of the dialog and may answer it (`Page.handleJavaScriptDialog`); the user can too, if it shows.
    func dialog(_ type: String, message: String, text: String, in tab: WebTab, prompt: Prompt, shows: Bool) async -> PromptResult? {
        guard let session = session(of: tab) else { return nil }
        emit(session, "Page.javascriptDialogOpening", [
            "url": tab.url?.absoluteString ?? "", "frameId": Self.mainFrameID(session), "message": message, "type": type, "hasBrowserHandler": shows, "defaultPrompt": text,
        ])
        let result: PromptResult? = await withCheckedContinuation { continuation in
            var answered = false
            func answer(_ result: PromptResult?) {
                guard !answered else { return }
                answered = true
                continuation.resume(returning: result)
            }
            session.answerDialog = { accept, typed in
                answer(PromptResult(confirmed: accept, fields: [typed ?? text], checked: false))
                if shows { PromptPresenter.withdraw(prompt.id) }
            }
            if shows { Task { answer(await PromptPresenter.ask(prompt)) } }
        }
        session.answerDialog = nil
        emit(session, "Page.javascriptDialogClosed", ["frameId": Self.mainFrameID(session), "result": result?.confirmed ?? false, "userInput": result?.fields.first ?? ""])
        return result
    }
}
