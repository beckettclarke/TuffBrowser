import Foundation
import WebKit

/// Native backing for DevTools extension APIs missing from WebKit's Web Inspector:
/// - `devtools.inspectedWindow.getResources` / `onResourceAdded` / `onResourceContentCommitted`
/// - `devtools.network.getHAR` / `onRequestFinished`
/// - `devtools.panels.openResource` / `setOpenResourceHandler`
/// - `devtools.panels.elements.createSidebarPane` / `onSelectionChanged`
/// - `devtools.panels.sources.createSidebarPane`
///
/// Only tabs actively watched by an open DevTools extension page attach to `TabResourceLoadHub`
/// (zero overhead during normal browsing).
final class ExtensionDevTools {
    static let shared = ExtensionDevTools()

    static let resourceAddedEvent = "devtools.inspectedWindow.onResourceAdded"
    static let resourceCommittedEvent = "devtools.inspectedWindow.onResourceContentCommitted"
    static let requestFinishedEvent = "devtools.network.onRequestFinished"
    static let sourcesSelectionChangedEvent = "devtools.panels.sources.onSelectionChanged"
    static let profilingStartedEvent = "devtools.performance.onProfilingStarted"
    static let profilingStoppedEvent = "devtools.performance.onProfilingStopped"

    struct RecorderPlugin: Equatable {
        let id: String
        let extensionID: String
        let name: String
        let mediaType: String
        let capabilities: Set<String>
    }

    struct RecorderView: Equatable {
        let id: String
        let extensionID: String
        let title: String
        let pagePath: String
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    final class InFlightRequest {
        let id: String
        let url: String
        let method: String
        let startedAt: Date
        let startUptime: TimeInterval
        let requestHeaders: [[String: String]]
        var responseUptime: TimeInterval?
        var status: Int = 0
        var statusText: String = ""
        var responseHeaders: [[String: String]] = []
        var mimeType: String = ""
        var bodySize: Int64 = 0

        init(id: String, url: String, method: String, headers: [AnyHashable: Any]?) {
            self.id = id
            self.url = url
            self.method = method
            self.startedAt = Date()
            self.startUptime = ProcessInfo.processInfo.systemUptime
            self.requestHeaders = Self.headerList(headers)
        }

        static func headerList(_ fields: [AnyHashable: Any]?) -> [[String: String]] {
            (fields ?? [:]).map { ["name": "\($0.key)", "value": "\($0.value)"] }
                .sorted { $0["name"] ?? "" < $1["name"] ?? "" }
        }

        func harEntry(finishedUptime: TimeInterval) -> [String: Any] {
            let totalMs = max(0, (finishedUptime - startUptime) * 1000)
            let waitMs = responseUptime.map { max(0, ($0 - startUptime) * 1000) } ?? totalMs
            let receiveMs = max(0, totalMs - waitMs)
            let queryItems: [[String: String]] = URLComponents(string: url)?.queryItems?.map {
                ["name": $0.name, "value": $0.value ?? ""]
            } ?? []
            return [
                "startedDateTime": Self.isoFormatter.string(from: startedAt),
                "time": totalMs,
                "request": [
                    "method": method,
                    "url": url,
                    "httpVersion": "HTTP/1.1",
                    "cookies": [[String: Any]](),
                    "headers": requestHeaders,
                    "queryString": queryItems,
                    "headersSize": -1,
                    "bodySize": -1,
                ],
                "response": [
                    "status": status,
                    "statusText": statusText,
                    "httpVersion": "HTTP/1.1",
                    "cookies": [[String: Any]](),
                    "headers": responseHeaders,
                    "content": [
                        "size": max(0, bodySize),
                        "mimeType": mimeType,
                    ],
                    "redirectURL": "",
                    "headersSize": -1,
                    "bodySize": max(0, bodySize),
                ],
                "cache": [String: Any](),
                "timings": [
                    "blocked": -1,
                    "dns": -1,
                    "connect": -1,
                    "send": 0,
                    "wait": waitMs,
                    "receive": receiveMs,
                    "ssl": -1,
                ],
            ]
        }

        private static let isoFormatter: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()
    }

    struct SourcesSelection: Equatable {
        let url: String
        let startLine: Int
        let startColumn: Int
        let endLine: Int
        let endColumn: Int

        var dictionary: [String: Any] {
            [
                "url": url,
                "startLine": startLine,
                "startColumn": startColumn,
                "endLine": endLine,
                "endColumn": endColumn,
            ]
        }
    }

    /// tab.id -> extensions currently watching that tab from DevTools.
    private var watchers: [UUID: Set<String>] = [:]
    /// tab.id -> weak reference to tab.
    private var tabRefs: [UUID: () -> Tab?] = [:]
    /// tab.id -> recorded HAR 1.2 entries (capped at 500 per tab).
    private var harEntries: [UUID: [[String: Any]]] = [:]
    /// tab.id -> seen resource URLs.
    private var seenResources: [UUID: Set<String>] = [:]
    /// tab.id -> (resourceLoadID -> in-flight request).
    private var inFlight: [UUID: [String: InFlightRequest]] = [:]
    /// tab.id -> extensions watching Web Inspector profiling state (`devtools.performance.*`).
    private var performanceWatchers: [UUID: Set<String>] = [:]
    /// tab.id -> last observed `_WKInspector.isProfilingPage` state.
    private var profilingStates: [UUID: Bool] = [:]
    private var performanceTimer: Timer?
    /// tab.id -> extensions watching Web Inspector's Sources editor selection (`devtools.panels.sources.onSelectionChanged`).
    private var sourcesSelectionWatchers: [UUID: Set<String>] = [:]
    /// tab.id -> last observed selection inside Web Inspector's Sources editor.
    private var lastSourcesSelection: [UUID: SourcesSelection] = [:]
    private var sourcesSelectionTimer: Timer?
    /// Registered `devtools.recorder` plugins and views, keyed by extensionID.
    private var recorderPluginsByExt: [String: [RecorderPlugin]] = [:]
    private var recorderViewsByExt: [String: [RecorderView]] = [:]

    private let maxHAREntriesPerTab = 500

    // MARK: Watching tabs

    func watch(tab: Tab, extensionID: String) {
        watchers[tab.id, default: []].insert(extensionID)
        tabRefs[tab.id] = { [weak tab] in tab }
        if let webView = tab.webView {
            TabResourceLoadHub.setDevToolsEnabled(true, on: webView)
        }
    }

    func unwatch(tabID: UUID, extensionID: String) {
        watchers[tabID]?.remove(extensionID)
        if watchers[tabID]?.isEmpty == true {
            watchers.removeValue(forKey: tabID)
            if let webView = tabRefs[tabID]?()?.webView {
                TabResourceLoadHub.setDevToolsEnabled(false, on: webView)
            }
            tabRefs.removeValue(forKey: tabID)
            inFlight.removeValue(forKey: tabID)
        }
    }

    func tabClosed(_ tab: Tab) {
        watchers.removeValue(forKey: tab.id)
        performanceWatchers.removeValue(forKey: tab.id)
        profilingStates.removeValue(forKey: tab.id)
        updatePerformanceTimer()
        sourcesSelectionWatchers.removeValue(forKey: tab.id)
        lastSourcesSelection.removeValue(forKey: tab.id)
        updateSourcesSelectionTimer()
        tabRefs.removeValue(forKey: tab.id)
        harEntries.removeValue(forKey: tab.id)
        seenResources.removeValue(forKey: tab.id)
        inFlight.removeValue(forKey: tab.id)
    }

    func extensionUnloaded(_ extensionID: String) {
        for tabID in Array(watchers.keys) {
            unwatch(tabID: tabID, extensionID: extensionID)
        }
        for tabID in Array(performanceWatchers.keys) {
            unwatchPerformance(tabID: tabID, extensionID: extensionID)
        }
        for tabID in Array(sourcesSelectionWatchers.keys) {
            unwatchSourcesSelection(tabID: tabID, extensionID: extensionID)
        }
        recorderPluginsByExt.removeValue(forKey: extensionID)
        recorderViewsByExt.removeValue(forKey: extensionID)
    }

    func isWatching(tabID: UUID) -> Bool {
        !(watchers[tabID]?.isEmpty ?? true)
    }

    // MARK: Resource load callbacks (from TabResourceLoadHub)

    func handleDidSendRequest(webView: WKWebView, resourceLoad: NSObject, request: NSURLRequest) {
        guard let tab = tab(for: webView), let url = request.url?.absoluteString, !url.isEmpty else { return }
        let loadID = (resourceLoad.value(forKey: "resourceLoadID") as? NSNumber)?.stringValue ?? UUID().uuidString
        let record = InFlightRequest(
            id: loadID,
            url: url,
            method: (request.httpMethod ?? "GET").uppercased(),
            headers: request.allHTTPHeaderFields
        )
        inFlight[tab.id, default: [:]][loadID] = record

        if seenResources[tab.id, default: []].insert(url).inserted {
            for extID in watchers[tab.id] ?? [] {
                ExtensionEventPush.shared.emit(
                    Self.resourceAddedEvent,
                    args: [["url": url]],
                    to: extID
                )
            }
        }
    }

    func handleDidReceiveResponse(webView: WKWebView, resourceLoad: NSObject, response: URLResponse) {
        guard let tab = tab(for: webView),
              let loadID = (resourceLoad.value(forKey: "resourceLoadID") as? NSNumber)?.stringValue,
              let record = inFlight[tab.id]?[loadID] else { return }
        let http = response as? HTTPURLResponse
        record.responseUptime = ProcessInfo.processInfo.systemUptime
        record.status = http?.statusCode ?? 200
        record.statusText = http.map { HTTPURLResponse.localizedString(forStatusCode: $0.statusCode) } ?? ""
        record.responseHeaders = InFlightRequest.headerList(http?.allHeaderFields)
        record.mimeType = response.mimeType ?? ""
        record.bodySize = max(0, response.expectedContentLength)
    }

    func handleDidComplete(webView: WKWebView, resourceLoad: NSObject, error: NSError?, response: URLResponse?) {
        guard let tab = tab(for: webView),
              let loadID = (resourceLoad.value(forKey: "resourceLoadID") as? NSNumber)?.stringValue,
              let record = inFlight[tab.id]?.removeValue(forKey: loadID) else { return }
        if record.responseUptime == nil, let response {
            let http = response as? HTTPURLResponse
            record.status = http?.statusCode ?? (error == nil ? 200 : 0)
            record.statusText = http.map { HTTPURLResponse.localizedString(forStatusCode: $0.statusCode) } ?? ""
            record.responseHeaders = InFlightRequest.headerList(http?.allHeaderFields)
            record.mimeType = response.mimeType ?? ""
            record.bodySize = max(0, response.expectedContentLength)
        }
        let entry = record.harEntry(finishedUptime: ProcessInfo.processInfo.systemUptime)
        recordHAREntry(entry, for: tab.id)
        for extID in watchers[tab.id] ?? [] {
            ExtensionEventPush.shared.emit(
                Self.requestFinishedEvent,
                args: [entry],
                to: extID
            )
        }
    }

    func recordHAREntry(_ entry: [String: Any], for tabID: UUID) {
        var list = harEntries[tabID] ?? []
        list.append(entry)
        if list.count > maxHAREntriesPerTab {
            list.removeFirst(list.count - maxHAREntriesPerTab)
        }
        harEntries[tabID] = list
    }

    private func tab(for webView: WKWebView) -> Tab? {
        for (id, getter) in tabRefs {
            if let t = getter(), t.webView === webView { return t }
            if getter() == nil { tabRefs.removeValue(forKey: id) }
        }
        return nil
    }

    // MARK: devtools.network.getHAR

    func getHAR(tab: Tab, finish: @escaping (Any?) -> Void) {
        let recorded = harEntries[tab.id] ?? []
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        guard let webView = tab.webView else {
            return finish(Self.buildHARLog(entries: recorded, pageURL: tab.url?.absoluteString, pageTitle: tab.title, version: appVersion))
        }
        // Merge any resources loaded before DevTools began watching via PerformanceResourceTiming.
        webView.evaluateJavaScript(Self.perfResourcesScript) { result, _ in
            var entries = recorded
            let recordedURLs = Set(entries.compactMap { ($0["request"] as? [String: Any])?["url"] as? String })
            if let perfItems = result as? [[String: Any]] {
                for item in perfItems {
                    guard let url = item["url"] as? String, !url.isEmpty, !recordedURLs.contains(url) else { continue }
                    let duration = (item["duration"] as? NSNumber)?.doubleValue ?? 0
                    let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                    let started = (item["startedDateTime"] as? String) ?? ""
                    entries.append([
                        "startedDateTime": started,
                        "time": max(0, duration),
                        "request": [
                            "method": "GET", "url": url, "httpVersion": "HTTP/1.1",
                            "cookies": [[String: Any]](), "headers": [[String: String]](),
                            "queryString": [[String: String]](), "headersSize": -1, "bodySize": -1,
                        ],
                        "response": [
                            "status": 200, "statusText": "OK", "httpVersion": "HTTP/1.1",
                            "cookies": [[String: Any]](), "headers": [[String: String]](),
                            "content": ["size": max(0, size), "mimeType": ""],
                            "redirectURL": "", "headersSize": -1, "bodySize": max(0, size),
                        ],
                        "cache": [String: Any](),
                        "timings": ["blocked": -1, "dns": -1, "connect": -1, "send": 0, "wait": max(0, duration), "receive": 0, "ssl": -1],
                    ])
                }
            }
            finish(Self.buildHARLog(entries: entries, pageURL: tab.url?.absoluteString, pageTitle: tab.title, version: appVersion))
        }
    }

    static func buildHARLog(entries: [[String: Any]], pageURL: String?, pageTitle: String?, version: String) -> [String: Any] {
        var pages: [[String: Any]] = []
        if let pageURL, !pageURL.isEmpty {
            pages.append([
                "startedDateTime": ISO8601DateFormatter().string(from: Date()),
                "id": "page_1",
                "title": pageTitle ?? pageURL,
                "pageTimings": ["onContentLoad": -1, "onLoad": -1],
            ])
        }
        return [
            "version": "1.2",
            "creator": ["name": "Tuff", "version": version],
            "pages": pages,
            "entries": entries,
        ]
    }

    // MARK: devtools.inspectedWindow.getResources / getContent / setContent

    func getResources(tab: Tab, finish: @escaping (Any?) -> Void) {
        let tracked = seenResources[tab.id] ?? []
        guard let webView = tab.webView else {
            var urls = Array(tracked)
            if let u = tab.url?.absoluteString, !urls.contains(u) { urls.insert(u, at: 0) }
            return finish(urls.map { ["url": $0] })
        }
        webView.evaluateJavaScript(Self.collectResourcesScript) { result, _ in
            var seen = Set<String>()
            var ordered: [[String: Any]] = []
            for url in (result as? [String] ?? []) {
                if !url.isEmpty, seen.insert(url).inserted {
                    ordered.append(["url": url])
                }
            }
            for url in tracked.sorted() where !url.isEmpty && seen.insert(url).inserted {
                ordered.append(["url": url])
            }
            finish(ordered)
        }
    }

    func getResourceContent(tab: Tab, url: String, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let webView = tab.webView else {
            return fail(Failure("Inspected tab is not loaded."))
        }
        webView.callAsyncJavaScript(Self.fetchContentScript, arguments: ["targetUrl": url], in: nil, in: .page) { result in
            switch result {
            case .success(let value):
                finish((value as? [String: Any]) ?? ["content": "", "encoding": ""])
            case .failure(let error):
                fail(error)
            }
        }
    }

    func setResourceContent(
        tab: Tab,
        url: String,
        content: String,
        commit: Bool,
        finish: @escaping (Any?) -> Void,
        fail: @escaping (Error) -> Void
    ) {
        guard let webView = tab.webView else {
            return fail(Failure("Inspected tab is not loaded."))
        }
        webView.callAsyncJavaScript(
            Self.applyResourceContentScript,
            arguments: ["targetUrl": url, "content": content],
            in: nil,
            in: .page
        ) { [weak self] result in
            switch result {
            case .success:
                if commit, let self {
                    for extID in self.watchers[tab.id] ?? [] {
                        ExtensionEventPush.shared.emit(
                            Self.resourceCommittedEvent,
                            args: [["url": url], content],
                            to: extID
                        )
                    }
                }
                finish(nil)
            case .failure(let error):
                fail(error)
            }
        }
    }

    /// Whether Web Inspector is visibly open on `webView`.
    static func isInspectorVisible(for webView: WKWebView) -> Bool {
        let inspectorSel = NSSelectorFromString("_inspector")
        guard webView.responds(to: inspectorSel),
              let inspector = webView.perform(inspectorSel)?.takeUnretainedValue() as? NSObject else {
            return false
        }
        guard inspector.responds(to: NSSelectorFromString("isVisible")) else { return false }
        return (inspector.value(forKey: "isVisible") as? Bool) == true
    }

    /// True if the extension manifest declares a non-empty `devtools_page`.
    static func declaresDevToolsPage(manifest: [String: Any]) -> Bool {
        guard let page = manifest["devtools_page"] as? String else { return false }
        return !page.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Checks that `context` declares a `devtools_page` and (when targeting a tab) that Web
    /// Inspector is visibly open on that tab and the extension has host access to the tab (and
    /// any requested resource URL). Internal pages (`tuff://`) are never accessible.
    static func authorize(
        context: WKWebExtensionContext,
        tab: Tab? = nil,
        resourceURL: URL? = nil,
        requireInspector: Bool = true
    ) throws {
        guard declaresDevToolsPage(manifest: context.webExtension.manifest) else {
            throw Failure("This extension does not declare a devtools_page.")
        }
        guard let tab else { return }
        guard tab.browser === BrowserState.shared, !(tab.browser?.isPrivate ?? true) else {
            throw Failure("Inspected tab is not accessible.")
        }
        if requireInspector {
            guard let webView = tab.webView, isInspectorVisible(for: webView) else {
                throw Failure("Web Inspector is not open for this tab.")
            }
        }
        for candidate in [tab.webView?.url, tab.url, tab.pendingURL].compactMap({ $0 }) {
            guard ExtensionDebugger.canAccess(url: candidate, tab: tab, context: context) else {
                throw Failure("Cannot access contents of url \"\(candidate.absoluteString)\".")
            }
        }
        if let resourceURL {
            guard let scheme = resourceURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                throw Failure("Cannot access resource with scheme \(resourceURL.scheme ?? "unknown").")
            }
            guard ExtensionDebugger.canAccess(url: resourceURL, tab: tab, context: context) else {
                throw Failure("Cannot access contents of url \"\(resourceURL.absoluteString)\".")
            }
        }
    }

    // MARK: devtools.panels.openResource & sources.onSelectionChanged

    func openResource(urlString: String, lineNumber: Int = 0, columnNumber: Int = 0, inspectedTab: Tab? = nil) throws {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw Failure("Invalid resource URL.")
        }
        BrowserState.shared.newTab(url: url)
        if let tab = inspectedTab {
            notifySourcesSelection(
                tabID: tab.id,
                url: urlString,
                startLine: lineNumber,
                startColumn: columnNumber,
                endLine: lineNumber,
                endColumn: columnNumber
            )
        }
    }

    func notifySourcesSelection(
        tabID: UUID,
        url: String,
        startLine: Int,
        startColumn: Int = 0,
        endLine: Int? = nil,
        endColumn: Int? = nil
    ) {
        let selection = SourcesSelection(
            url: url,
            startLine: startLine,
            startColumn: startColumn,
            endLine: endLine ?? startLine,
            endColumn: endColumn ?? startColumn
        )
        lastSourcesSelection[tabID] = selection
        let recipients = (watchers[tabID] ?? []).union(sourcesSelectionWatchers[tabID] ?? [])
        for extID in recipients {
            ExtensionEventPush.shared.emit(Self.sourcesSelectionChangedEvent, args: [selection.dictionary], to: extID)
        }
    }

    func watchSourcesSelection(tab: Tab, extensionID: String) {
        sourcesSelectionWatchers[tab.id, default: []].insert(extensionID)
        tabRefs[tab.id] = { [weak tab] in tab }
        updateSourcesSelectionTimer()
    }

    func unwatchSourcesSelection(tabID: UUID, extensionID: String) {
        sourcesSelectionWatchers[tabID]?.remove(extensionID)
        if sourcesSelectionWatchers[tabID]?.isEmpty == true {
            sourcesSelectionWatchers.removeValue(forKey: tabID)
            lastSourcesSelection.removeValue(forKey: tabID)
        }
        updateSourcesSelectionTimer()
    }

    /// Updates observed Sources editor selection for `tabID`; returns true when changed.
    @discardableResult
    func updateSourcesSelection(tabID: UUID, selection: SourcesSelection, emit: Bool = true) -> Bool {
        guard lastSourcesSelection[tabID] != selection else { return false }
        lastSourcesSelection[tabID] = selection
        if emit {
            let recipients = (watchers[tabID] ?? []).union(sourcesSelectionWatchers[tabID] ?? [])
            for extID in recipients {
                ExtensionEventPush.shared.emit(Self.sourcesSelectionChangedEvent, args: [selection.dictionary], to: extID)
            }
        }
        return true
    }

    /// Returns Web Inspector's frontend `WKWebView` (`_WKInspector.extensionHostWebView`) when connected.
    static func inspectorFrontendWebView(for webView: WKWebView) -> WKWebView? {
        let inspectorSel = NSSelectorFromString("_inspector")
        guard webView.responds(to: inspectorSel),
              let inspector = webView.perform(inspectorSel)?.takeUnretainedValue() as? NSObject else {
            return nil
        }
        let hostSel = NSSelectorFromString("extensionHostWebView")
        guard inspector.responds(to: hostSel) else { return nil }
        return inspector.perform(hostSel)?.takeUnretainedValue() as? WKWebView
    }

    private func updateSourcesSelectionTimer() {
        if sourcesSelectionWatchers.isEmpty {
            sourcesSelectionTimer?.invalidate()
            sourcesSelectionTimer = nil
            return
        }
        guard sourcesSelectionTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.pollSourcesSelection()
        }
        t.tolerance = 0.05
        sourcesSelectionTimer = t
    }

    private func pollSourcesSelection() {
        for tabID in Array(sourcesSelectionWatchers.keys) {
            guard let tab = tabRefs[tabID]?() else {
                sourcesSelectionWatchers.removeValue(forKey: tabID)
                lastSourcesSelection.removeValue(forKey: tabID)
                continue
            }
            guard let pageWebView = tab.webView,
                  let frontend = Self.inspectorFrontendWebView(for: pageWebView) else { continue }
            frontend.evaluateJavaScript(Self.readInspectorSourcesSelectionScript) { [weak self] result, _ in
                guard let self, let dict = result as? [String: Any],
                      let url = dict["url"] as? String, !url.isEmpty else { return }
                let sel = SourcesSelection(
                    url: url,
                    startLine: (dict["startLine"] as? NSNumber)?.intValue ?? 0,
                    startColumn: (dict["startColumn"] as? NSNumber)?.intValue ?? 0,
                    endLine: (dict["endLine"] as? NSNumber)?.intValue ?? 0,
                    endColumn: (dict["endColumn"] as? NSNumber)?.intValue ?? 0
                )
                self.updateSourcesSelection(tabID: tabID, selection: sel)
            }
        }
        updateSourcesSelectionTimer()
    }

    private static let readInspectorSourcesSelectionScript = #"""
    (() => {
      if (typeof WI === 'undefined' || !WI.tabBrowser) return null;
      const tab = WI.tabBrowser.selectedTabContentView;
      if (!tab) return null;
      const findEditor = (view, depth) => {
        if (!view || depth > 6) return null;
        if (view._textEditor && view._textEditor._codeMirror) {
          return { editor: view._textEditor, representedObject: view.representedObject };
        }
        if (view.textEditor && view.textEditor._codeMirror) {
          return { editor: view.textEditor, representedObject: view.representedObject };
        }
        if (view.contentViewContainer && view.contentViewContainer.currentContentView) {
          const hit = findEditor(view.contentViewContainer.currentContentView, depth + 1);
          if (hit) return hit;
        }
        if (view.currentContentView) {
          const hit = findEditor(view.currentContentView, depth + 1);
          if (hit) return hit;
        }
        if (Array.isArray(view.subviews)) {
          for (const sub of view.subviews) {
            const hit = findEditor(sub, depth + 1);
            if (hit) return hit;
          }
        }
        return null;
      };
      const found = findEditor(tab, 0);
      if (!found || !found.editor || !found.editor._codeMirror) return null;
      const cm = found.editor._codeMirror;
      const from = cm.getCursor('from') || cm.getCursor(true) || { line: 0, ch: 0 };
      const to = cm.getCursor('to') || cm.getCursor(false) || from;
      const obj = found.representedObject;
      const url = (obj && (obj.url || (obj.resource && obj.resource.url) || obj.displayName)) || '';
      if (!url) return null;
      return {
        url: String(url),
        startLine: Number(from.line) || 0,
        startColumn: Number(from.ch) || 0,
        endLine: Number(to.line) || 0,
        endColumn: Number(to.ch) || 0,
      };
    })();
    """#

    // MARK: devtools.performance (Web Inspector _WKInspector.isProfilingPage)

    func watchPerformance(tab: Tab, extensionID: String) {
        performanceWatchers[tab.id, default: []].insert(extensionID)
        tabRefs[tab.id] = { [weak tab] in tab }
        if profilingStates[tab.id] == nil {
            profilingStates[tab.id] = tab.webView.flatMap(Self.isInspectorProfiling) ?? false
        }
        updatePerformanceTimer()
    }

    func unwatchPerformance(tabID: UUID, extensionID: String) {
        performanceWatchers[tabID]?.remove(extensionID)
        if performanceWatchers[tabID]?.isEmpty == true {
            performanceWatchers.removeValue(forKey: tabID)
            profilingStates.removeValue(forKey: tabID)
        }
        updatePerformanceTimer()
    }

    /// Reads WebKit's private `_WKInspector.isProfilingPage` property on a web view.
    static func isInspectorProfiling(webView: WKWebView) -> Bool {
        let inspectorSel = NSSelectorFromString("_inspector")
        guard webView.responds(to: inspectorSel),
              let inspector = webView.perform(inspectorSel)?.takeUnretainedValue() as? NSObject else {
            return false
        }
        let profilingSel = NSSelectorFromString("isProfilingPage")
        guard inspector.responds(to: profilingSel) else { return false }
        return (inspector.value(forKey: "isProfilingPage") as? Bool) ?? false
    }

    /// Updates observed profiling state for `tabID` and returns the event name emitted, if any.
    @discardableResult
    func updateProfilingState(tabID: UUID, isProfiling: Bool, emit: Bool = true) -> String? {
        let previous = profilingStates[tabID] ?? false
        profilingStates[tabID] = isProfiling
        guard previous != isProfiling else { return nil }
        let eventName = isProfiling ? Self.profilingStartedEvent : Self.profilingStoppedEvent
        if emit {
            for extID in performanceWatchers[tabID] ?? [] {
                ExtensionEventPush.shared.emit(eventName, args: [], to: extID)
            }
        }
        return eventName
    }

    private func updatePerformanceTimer() {
        if performanceWatchers.isEmpty {
            performanceTimer?.invalidate()
            performanceTimer = nil
            return
        }
        guard performanceTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.pollPerformanceProfiling()
        }
        t.tolerance = 0.05
        performanceTimer = t
    }

    private func pollPerformanceProfiling() {
        for tabID in Array(performanceWatchers.keys) {
            guard let tab = tabRefs[tabID]?() else {
                performanceWatchers.removeValue(forKey: tabID)
                profilingStates.removeValue(forKey: tabID)
                continue
            }
            let profiling = tab.webView.map(Self.isInspectorProfiling) ?? false
            updateProfilingState(tabID: tabID, isProfiling: profiling)
        }
        updatePerformanceTimer()
    }

    // MARK: devtools.recorder

    @discardableResult
    func registerRecorderPlugin(
        id: String,
        extensionID: String,
        name: String,
        mediaType: String,
        capabilities: [String]
    ) throws -> RecorderPlugin {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { throw Failure("Recorder plugin name is required.") }
        let plugin = RecorderPlugin(
            id: id,
            extensionID: extensionID,
            name: cleanName,
            mediaType: mediaType.isEmpty ? "text/plain" : mediaType,
            capabilities: Set(capabilities)
        )
        var list = recorderPluginsByExt[extensionID] ?? []
        list.removeAll { $0.id == id }
        list.append(plugin)
        recorderPluginsByExt[extensionID] = list
        return plugin
    }

    func recorderPlugins(for extensionID: String) -> [RecorderPlugin] {
        recorderPluginsByExt[extensionID] ?? []
    }

    @discardableResult
    func registerRecorderView(
        id: String,
        extensionID: String,
        title: String,
        pagePath: String
    ) throws -> RecorderView {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("Recorder view title is required.")
        }
        guard !pagePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure("Recorder view pagePath is required.")
        }
        let view = RecorderView(id: id, extensionID: extensionID, title: title, pagePath: pagePath)
        var list = recorderViewsByExt[extensionID] ?? []
        list.removeAll { $0.id == id }
        list.append(view)
        recorderViewsByExt[extensionID] = list
        return view
    }

    func recorderViews(for extensionID: String) -> [RecorderView] {
        recorderViewsByExt[extensionID] ?? []
    }

    // MARK: Scripts

    private static let collectResourcesScript = #"""
    (() => {
      const urls = [];
      const add = (u) => { if (typeof u === 'string' && u) urls.push(u); };
      add(document.URL);
      try { for (const s of document.styleSheets) add(s.href); } catch (e) {}
      try { for (const el of document.querySelectorAll('script[src],link[href],img[src],iframe[src]')) add(el.src || el.href); } catch (e) {}
      try { for (const p of performance.getEntriesByType('resource')) add(p.name); } catch (e) {}
      return urls;
    })();
    """#

    private static let perfResourcesScript = #"""
    (() => {
      const origin = (typeof performance !== 'undefined' && performance.timeOrigin) || Date.now();
      try {
        return performance.getEntriesByType('resource').map((e) => ({
          url: e.name,
          duration: e.duration || 0,
          size: e.transferSize || e.encodedBodySize || 0,
          startedDateTime: new Date(origin + (e.startTime || 0)).toISOString(),
        }));
      } catch (e) { return []; }
    })();
    """#

    private static let fetchContentScript = #"""
    if (targetUrl === document.URL || targetUrl === location.href) {
      return { content: document.documentElement ? document.documentElement.outerHTML : '', encoding: '' };
    }
    try {
      const res = await fetch(targetUrl, { credentials: 'include' });
      const ct = (res.headers.get('content-type') || '').toLowerCase();
      const isText = !ct || /^(text\/|application\/(javascript|json|xml|xhtml\+xml|ecmascript|x-javascript))/.test(ct) || ct.includes('+xml') || ct.includes('+json');
      if (isText) {
        return { content: await res.text(), encoding: '' };
      }
      const buf = new Uint8Array(await res.arrayBuffer());
      let bin = '';
      for (let i = 0; i < buf.length; i += 0x8000) bin += String.fromCharCode.apply(null, buf.subarray(i, i + 0x8000));
      return { content: btoa(bin), encoding: 'base64' };
    } catch (e) {
      return { content: '', encoding: '' };
    }
    """#

    private static let applyResourceContentScript = #"""
    const links = Array.from(document.querySelectorAll('link[rel="stylesheet"]'));
    let matchedLink = links.find((l) => l.href === targetUrl);
    if (matchedLink || /\.css(?:$|[?#])/i.test(targetUrl)) {
      let style = Array.from(document.querySelectorAll('style[data-tuff-devtools-url]')).find((s) => s.getAttribute('data-tuff-devtools-url') === targetUrl);
      if (!style) {
        style = document.createElement('style');
        style.setAttribute('data-tuff-devtools-url', targetUrl);
        if (matchedLink && matchedLink.parentNode) {
          matchedLink.parentNode.insertBefore(style, matchedLink.nextSibling);
          matchedLink.disabled = true;
        } else {
          (document.head || document.documentElement).appendChild(style);
        }
      }
      style.textContent = content;
    }
    return true;
    """#
}
