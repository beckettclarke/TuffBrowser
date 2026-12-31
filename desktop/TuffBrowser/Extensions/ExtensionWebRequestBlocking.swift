import Foundation
import WebKit

/// Native backing for blocking `webRequest` listeners and Firefox's `webRequest.filterResponseData`:
/// - `webRequest.onBeforeRequest` blocking (`cancel`, `redirectUrl`)
/// - `webRequest.onBeforeSendHeaders` blocking (`cancel`, `requestHeaders`)
/// - `webRequest.onHeadersReceived` blocking (`cancel`, `redirectUrl`, `responseHeaders`). For
///   in-page requests every header change applies. For navigations WebKit has already read the
///   response, so only some can: `Content-Disposition: attachment` (downloads), added `Set-Cookie`
///   (stored), and `Content-Type` (a GET document is fetched again and shown as that type); the
///   rest are ignored and logged (`navigationHeaderEffects`).
/// - `webRequest.onAuthRequired` blocking (`authCredentials`, `cancel`)
/// - `webRequest.filterResponseData` (`StreamFilter`: `onstart`, `ondata`, `onstop`, `onerror`,
///   `write`, `close`, `disconnect`, `suspend`, `resume`)
///
/// Navigations (`main_frame` / `sub_frame`) are intercepted in `Tab+Web`'s `WKNavigationDelegate`;
/// in-page `fetch()` / `XMLHttpRequest` calls are intercepted via an on-demand `WKUserScript` +
/// `WKScriptMessageHandlerWithReply` that is only installed while at least one blocking listener
/// is active (zero page overhead otherwise).
final class ExtensionWebRequestBlocking: NSObject {
    static let shared = ExtensionWebRequestBlocking()

    static let authEvent = "webRequest.__blockingAuthRequired"
    static let beforeRequestEvent = "webRequest.__blockingBeforeRequest"
    static let beforeSendHeadersEvent = "webRequest.__blockingBeforeSendHeaders"
    static let headersReceivedEvent = "webRequest.__blockingHeadersReceived"
    static let filterDataEvent = "webRequest.__filterData"
    static let messageHandlerName = "__tuffWebRequestBlocking"

    private static let removeScriptSelector = NSSelectorFromString("_removeUserScript:")

    enum Phase: String, CaseIterable {
        case beforeRequest = "onBeforeRequest"
        case beforeSendHeaders = "onBeforeSendHeaders"
        case headersReceived = "onHeadersReceived"
        case authRequired = "onAuthRequired"

        var eventName: String {
            switch self {
            case .beforeRequest: return ExtensionWebRequestBlocking.beforeRequestEvent
            case .beforeSendHeaders: return ExtensionWebRequestBlocking.beforeSendHeadersEvent
            case .headersReceived: return ExtensionWebRequestBlocking.headersReceivedEvent
            case .authRequired: return ExtensionWebRequestBlocking.authEvent
            }
        }
    }

    struct Listener {
        let extensionID: String
        let urls: [String]
        let types: Set<String>?
        let extraInfoSpec: Set<String>
    }

    enum AuthDecision: Equatable {
        case none
        case cancel
        case credentials(username: String, password: String)
    }

    enum NavigationRequestDecision {
        case allow(requestID: String?)
        case cancel
        case redirect(URL)
        case modifyHeaders(URLRequest)
    }

    enum NavigationResponseDecision {
        case allow
        case cancel
        case download
        case redirect(URL)
        case loadFiltered(data: Data, mimeType: String, encoding: String, baseURL: URL)
    }

    private struct AttachedFilter {
        let extensionID: String
        let createdAt: Date
    }

    private struct NotifiedRequest {
        let url: URL
        weak var tab: Tab?
        var extensionIDs: Set<String>
        let createdAt: Date
    }

    private struct ReissuedRequest {
        let url: String
        let headers: [String: String]
        let expires: Date
    }

    private struct PageRequestContext {
        let webViewID: ObjectIdentifier?
        let frameOrigin: URL?
        let url: URL
        let method: String
        let resourceType: String
        let modifiedHeaders: [[String: String]]?
        let isMainFrame: Bool
        weak var tab: Tab?
        let createdAt: Date
    }

    private var listeners: [Phase: [Listener]] = [:]
    private var pendingBlocking: [Int: (extensionID: String, resume: ([String: Any]?) -> Void)] = [:]
    private var notifiedRequests: [String: NotifiedRequest] = [:]
    private var attachedFilters: [String: [AttachedFilter]] = [:]
    private var pendingFilters: [String: (extensionID: String, resume: (Data?) -> Void)] = [:]
    private var pendingPageRequests: [String: PageRequestContext] = [:]
    private var activeNavigationRequests: [ObjectIdentifier: (requestID: String, url: String)] = [:]
    /// Each tab's latest main-frame request, to know whether its document can be fetched again
    /// for a response filter (only a plain GET can).
    private var mainFrameRequests: [ObjectIdentifier: (url: String, method: String)] = [:]
    private var reissuedRequests: [ReissuedRequest] = []
    private var redirectCounts: [ObjectIdentifier: (count: Int, lastAt: Date)] = [:]
    private var nextRequestID = 1

    private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    private var installedScript: WKUserScript?
    private var installedRelayScript: WKUserScript?
    private var pageHookInstalled = false

    /// Optional test hooks to intercept dispatch without a live `WKWebExtensionContext`.
    var authResolverOverride: ((String, [String: Any]) async -> [String: Any]?)?
    var requestResolverOverride: ((Phase, String, [String: Any]) async -> [String: Any]?)?
    var filterResolverOverride: ((String, String, Data) async -> Data?)?

    private override init() { super.init() }

    // MARK: Fast-path state checks (zero overhead when false)

    var hasAuthListeners: Bool { !(listeners[.authRequired] ?? []).isEmpty }

    var hasRequestInterceptors: Bool {
        !(listeners[.beforeRequest] ?? []).isEmpty || !(listeners[.beforeSendHeaders] ?? []).isEmpty
    }

    var hasResponseInterceptors: Bool {
        !(listeners[.headersReceived] ?? []).isEmpty || !attachedFilters.isEmpty
    }

    var hasPageInterceptors: Bool {
        let pagePhases: [Phase] = [.beforeRequest, .beforeSendHeaders, .headersReceived]
        let navOnly: Set<String> = ["main_frame", "sub_frame"]
        for phase in pagePhases {
            for listener in listeners[phase] ?? [] {
                guard let types = listener.types else { return true }
                if !types.subtracting(navOnly).isEmpty { return true }
            }
        }
        return false
    }

    // MARK: Registration & Lifecycle

    func attach(_ controller: WKUserContentController) {
        controllers.add(controller)
        if pageHookInstalled {
            installPageHook(into: controller)
        }
    }

    func register(phase: Phase, extensionID: String, urls: [String], types: [String]?, extraInfoSpec: [String] = []) {
        var list = listeners[phase] ?? []
        list.removeAll { $0.extensionID == extensionID }
        let normalizedTypes = types.map { Set($0.map { $0.lowercased() }) }
        list.append(Listener(
            extensionID: extensionID,
            urls: urls.isEmpty ? ["<all_urls>"] : urls,
            types: normalizedTypes,
            extraInfoSpec: Set(extraInfoSpec)
        ))
        listeners[phase] = list
        syncPageHookState()
    }

    func unregister(phase: Phase, extensionID: String) {
        listeners[phase]?.removeAll { $0.extensionID == extensionID }
        if listeners[phase]?.isEmpty == true { listeners.removeValue(forKey: phase) }
        if phase == .authRequired {
            cancelPending(for: extensionID)
        }
        syncPageHookState()
    }

    func registerAuth(extensionID: String, urls: [String], types: [String]?) {
        register(phase: .authRequired, extensionID: extensionID, urls: urls, types: types)
    }

    func unregisterAuth(extensionID: String) {
        unregister(phase: .authRequired, extensionID: extensionID)
    }

    func extensionUnloaded(_ extensionID: String) {
        for phase in Phase.allCases {
            listeners[phase]?.removeAll { $0.extensionID == extensionID }
            if listeners[phase]?.isEmpty == true { listeners.removeValue(forKey: phase) }
        }
        cancelPending(for: extensionID)
        for (reqID, list) in attachedFilters {
            let kept = list.filter { $0.extensionID != extensionID }
            if kept.isEmpty { attachedFilters.removeValue(forKey: reqID) }
            else { attachedFilters[reqID] = kept }
        }
        for (reqID, var record) in notifiedRequests {
            record.extensionIDs.remove(extensionID)
            if record.extensionIDs.isEmpty { notifiedRequests.removeValue(forKey: reqID) }
            else { notifiedRequests[reqID] = record }
        }
        for (reqID, entry) in pendingFilters where entry.extensionID == extensionID {
            pendingFilters.removeValue(forKey: reqID)
            entry.resume(nil)
        }
        syncPageHookState()
    }

    private func cancelPending(for extensionID: String) {
        for (reqID, entry) in pendingBlocking where entry.extensionID == extensionID {
            pendingBlocking.removeValue(forKey: reqID)
            entry.resume(nil)
        }
    }

    // MARK: Replies from extension shim

    func replyAuth(requestID: Int, response: [String: Any]?, extensionID: String) {
        replyBlocking(requestID: requestID, response: response, extensionID: extensionID)
    }

    func replyBlocking(requestID: Int, response: [String: Any]?, extensionID: String) {
        guard let entry = pendingBlocking[requestID], entry.extensionID == extensionID else { return }
        pendingBlocking.removeValue(forKey: requestID)
        entry.resume(response)
    }

    private func recordNotifiedRequest(requestID: String, url: URL, tab: Tab?, extensionID: String) {
        let cutoff = Date().addingTimeInterval(-60)
        notifiedRequests = notifiedRequests.filter { $0.value.createdAt >= cutoff }
        if var existing = notifiedRequests[requestID] {
            existing.extensionIDs.insert(extensionID)
            notifiedRequests[requestID] = existing
        } else {
            notifiedRequests[requestID] = NotifiedRequest(
                url: url, tab: tab, extensionIDs: [extensionID], createdAt: Date()
            )
        }
    }

    @discardableResult
    func attachResponseFilter(requestID: String, extensionID: String, context: WKWebExtensionContext? = nil) -> Bool {
        let cutoff = Date().addingTimeInterval(-60)
        attachedFilters = attachedFilters.filter { !$0.value.allSatisfy { $0.createdAt < cutoff } }
        notifiedRequests = notifiedRequests.filter { $0.value.createdAt >= cutoff }
        guard let record = notifiedRequests[requestID], record.extensionIDs.contains(extensionID) else {
            return false
        }
        if requestResolverOverride == nil && filterResolverOverride == nil {
            let ctx = context ?? ExtensionManager.shared.contexts[extensionID]
            guard let ctx, ctx.hasAccess(to: record.url, in: record.tab) else { return false }
        }
        var list = attachedFilters[requestID] ?? []
        if !list.contains(where: { $0.extensionID == extensionID }) {
            list.append(AttachedFilter(extensionID: extensionID, createdAt: Date()))
            attachedFilters[requestID] = list
        }
        return true
    }

    func hasAttachedFilter(requestID: String) -> Bool {
        !(attachedFilters[requestID]?.isEmpty ?? true)
    }

    func finishResponseFilter(requestID: String, extensionID: String, mode: String, dataBase64: String?) {
        let key = "\(requestID):\(extensionID)"
        guard let entry = pendingFilters.removeValue(forKey: key) else { return }
        if mode == "replace" || mode == "passthrough", let b64 = dataBase64, let data = Data(base64Encoded: b64) {
            entry.resume(data)
        } else {
            entry.resume(nil)
        }
    }

    // MARK: Blocking onAuthRequired

    @MainActor
    func resolveAuthChallenge(
        url: URL,
        host: String,
        port: Int,
        realm: String?,
        scheme: String,
        tab: Tab?,
        isProxy: Bool = false
    ) async -> AuthDecision {
        let matching = matchingListeners(phase: .authRequired, url: url, types: ["main_frame", "sub_frame", "xmlhttprequest"])
        guard !matching.isEmpty else { return .none }

        let tabIndex = tab.flatMap { target in
            BrowserState.shared.allTabs.firstIndex { $0 === target }
        }
        let requestID = nextID()

        var details: [String: Any] = [
            "requestId": "tuff-auth-\(requestID)",
            "url": url.absoluteString,
            "method": "GET",
            "frameId": 0,
            "parentFrameId": -1,
            "type": "main_frame",
            "timeStamp": Date().timeIntervalSince1970 * 1000,
            "challenger": ["host": host, "port": port],
            "isProxy": isProxy,
            "scheme": scheme,
            "statusCode": isProxy ? 407 : 401,
            "statusLine": isProxy ? "HTTP/1.1 407 Proxy Authentication Required" : "HTTP/1.1 401 Unauthorized",
        ]
        if let realm, !realm.isEmpty { details["realm"] = realm }

        for listener in matching {
            let reply: [String: Any]?
            if let override = authResolverOverride {
                reply = await override(listener.extensionID, details)
            } else if let override = requestResolverOverride {
                reply = await override(.authRequired, listener.extensionID, details)
            } else {
                guard let context = ExtensionManager.shared.contexts[listener.extensionID],
                      context.hasAccess(to: url, in: tab) else { continue }
                reply = await askExtension(phase: .authRequired, extensionID: listener.extensionID, details: details, tabIndex: tabIndex)
            }
            let decision = Self.parseDecision(reply)
            if decision != .none { return decision }
        }
        return .none
    }

    // MARK: Blocking navigation requests (main_frame / sub_frame)

    @MainActor
    func resolveNavigationRequest(
        request: URLRequest,
        isMainFrame: Bool,
        tab: Tab?,
        webView: WKWebView?
    ) async -> NavigationRequestDecision {
        guard let url = request.url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .allow(requestID: nil)
        }
        let currentHeaders = request.allHTTPHeaderFields ?? [:]
        if consumeReissuedRequest(url: url.absoluteString, headers: currentHeaders) {
            return .allow(requestID: nil)
        }

        let resourceType = isMainFrame ? "main_frame" : "sub_frame"
        let beforeMatches = matchingListeners(phase: .beforeRequest, url: url, types: [resourceType])
        let headerMatches = matchingListeners(phase: .beforeSendHeaders, url: url, types: [resourceType])
        guard !beforeMatches.isEmpty || !headerMatches.isEmpty else {
            return .allow(requestID: nil)
        }

        let tabIndex = tab.flatMap { target in
            BrowserState.shared.allTabs.firstIndex { $0 === target }
        }
        let reqID = newRequestID()
        let method = (request.httpMethod ?? "GET").uppercased()
        let baseDetails: [String: Any] = [
            "requestId": reqID,
            "url": url.absoluteString,
            "method": method,
            "frameId": isMainFrame ? 0 : 1,
            "parentFrameId": isMainFrame ? -1 : 0,
            "type": resourceType,
            "timeStamp": Date().timeIntervalSince1970 * 1000,
        ]

        // 1. onBeforeRequest
        for listener in beforeMatches {
            guard let reply = await queryListener(phase: .beforeRequest, listener: listener, url: url, tab: tab, tabIndex: tabIndex, details: baseDetails) else {
                continue
            }
            if reply["cancel"] as? Bool == true {
                attachedFilters.removeValue(forKey: reqID)
                return .cancel
            }
            if let redirectStr = reply["redirectUrl"] as? String,
               let redirectURL = Self.validatedRedirectURL(redirectStr, from: url),
               allowRedirect(for: webView) {
                attachedFilters.removeValue(forKey: reqID)
                return .redirect(redirectURL)
            }
        }

        // 2. onBeforeSendHeaders
        if !headerMatches.isEmpty {
            var workingHeaders = Self.headerArray(from: currentHeaders)
            var modified = false
            for listener in headerMatches {
                var details = baseDetails
                details["requestHeaders"] = workingHeaders
                guard let reply = await queryListener(phase: .beforeSendHeaders, listener: listener, url: url, tab: tab, tabIndex: tabIndex, details: details) else {
                    continue
                }
                if reply["cancel"] as? Bool == true {
                    attachedFilters.removeValue(forKey: reqID)
                    return .cancel
                }
                if let nextHeaders = reply["requestHeaders"] as? [[String: Any]] {
                    workingHeaders = Self.normalizeHeaders(nextHeaders)
                    modified = true
                }
            }
            if modified {
                let updatedDict = Self.headerDictionary(from: workingHeaders)
                if !Self.headersEqual(currentHeaders, updatedDict) {
                    var copy = request
                    // Foundation merges allHTTPHeaderFields with existing fields.
                    // Remove omitted fields explicitly and match the actual retry.
                    for name in currentHeaders.keys where updatedDict[name.lowercased()] == nil {
                        copy.setValue(nil, forHTTPHeaderField: name)
                    }
                    copy.allHTTPHeaderFields = updatedDict
                    recordReissuedRequest(url: url.absoluteString, headers: copy.allHTTPHeaderFields ?? [:])
                    if let webView {
                        activeNavigationRequests[ObjectIdentifier(webView)] = (reqID, url.absoluteString)
                    }
                    return .modifyHeaders(copy)
                }
            }
        }

        if let webView {
            activeNavigationRequests[ObjectIdentifier(webView)] = (reqID, url.absoluteString)
        }
        return .allow(requestID: reqID)
    }

    @MainActor
    /// Notes a tab's main-frame request (its method), for `resolveNavigationResponse`.
    func noteMainFrameRequest(_ request: URLRequest, in webView: WKWebView) {
        guard let url = request.url else { return }
        mainFrameRequests[ObjectIdentifier(webView)] = (url.absoluteString, (request.httpMethod ?? "GET").uppercased())
    }

    @MainActor
    func resolveNavigationResponse(
        response: URLResponse,
        isMainFrame: Bool,
        tab: Tab?,
        webView: WKWebView?
    ) async -> NavigationResponseDecision {
        guard let url = response.url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .allow
        }
        let resourceType = isMainFrame ? "main_frame" : "sub_frame"
        let tracked = webView.flatMap { activeNavigationRequests.removeValue(forKey: ObjectIdentifier($0)) }
        let requestMethod = isMainFrame ? webView.flatMap { mainFrameRequests.removeValue(forKey: ObjectIdentifier($0)) }?.method : nil
        let reqID = (tracked?.url == url.absoluteString) ? (tracked?.requestID ?? newRequestID()) : newRequestID()

        let matches = matchingListeners(phase: .headersReceived, url: url, types: [resourceType])
        let preAttachedFilter = hasAttachedFilter(requestID: reqID)
        guard !matches.isEmpty || preAttachedFilter else { return .allow }

        let http = response as? HTTPURLResponse
        let statusCode = http?.statusCode ?? 200
        let statusLine = "HTTP/1.1 \(statusCode) \(HTTPURLResponse.localizedString(forStatusCode: statusCode))"
        let originalHeaders = Self.headerArray(from: http?.allHeaderFields ?? [:])
        var workingHeaders = originalHeaders
        var headersModified = false

        let tabIndex = tab.flatMap { target in
            BrowserState.shared.allTabs.firstIndex { $0 === target }
        }
        let baseDetails: [String: Any] = [
            "requestId": reqID,
            "url": url.absoluteString,
            "method": requestMethod ?? "GET",
            "frameId": isMainFrame ? 0 : 1,
            "parentFrameId": isMainFrame ? -1 : 0,
            "type": resourceType,
            "timeStamp": Date().timeIntervalSince1970 * 1000,
            "statusCode": statusCode,
            "statusLine": statusLine,
        ]

        for listener in matches {
            var details = baseDetails
            details["responseHeaders"] = workingHeaders
            guard let reply = await queryListener(phase: .headersReceived, listener: listener, url: url, tab: tab, tabIndex: tabIndex, details: details) else {
                continue
            }
            if reply["cancel"] as? Bool == true {
                attachedFilters.removeValue(forKey: reqID)
                return .cancel
            }
            if let redirectStr = reply["redirectUrl"] as? String,
               let redirectURL = Self.validatedRedirectURL(redirectStr, from: url),
               allowRedirect(for: webView) {
                attachedFilters.removeValue(forKey: reqID)
                return .redirect(redirectURL)
            }
            if let nextHeaders = reply["responseHeaders"] as? [[String: Any]] {
                workingHeaders = Self.normalizeHeaders(nextHeaders)
                headersModified = true
            }
        }

        // If a Firefox StreamFilter was attached (in onBeforeRequest or onHeadersReceived),
        // fetch the document body with the tab's cookies, stream it through the filter, and load it.
        // WebKit gives no access to the body it is receiving, so this is a second request: only
        // for a GET (a POST sent again could repeat what it did; it is shown unfiltered instead).
        if isMainFrame, hasAttachedFilter(requestID: reqID) {
            if requestMethod == "GET", let fetched = await fetchWithTabCookies(url: url, webView: webView) {
                let filtered = await applyResponseFilter(requestID: reqID, data: fetched.data)
                let contentType = Self.headerValue("content-type", in: workingHeaders)
                let (mime, enc) = Self.parseContentType(contentType, fallbackMime: response.mimeType ?? fetched.mimeType, fallbackEncoding: response.textEncodingName ?? fetched.encoding)
                return .loadFiltered(data: filtered, mimeType: mime, encoding: enc, baseURL: url)
            }
            attachedFilters.removeValue(forKey: reqID)
        }

        if headersModified {
            let effects = Self.navigationHeaderEffects(original: originalHeaders, modified: workingHeaders)
            if !effects.ignored.isEmpty {
                ExtensionManager.shared.trace("webRequest: \(effects.ignored.sorted().joined(separator: ", ")) can't be changed on a navigation in Tuff (\(url.absoluteString))")
            }
            if let store = webView?.configuration.websiteDataStore.httpCookieStore {
                for cookie in effects.addedCookies.flatMap({ HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": $0], for: url) }) {
                    await withCheckedContinuation { cont in store.setCookie(cookie) { cont.resume() } }
                }
            }
            if effects.download { return .download }
            if let type = effects.contentType, isMainFrame, requestMethod == "GET",
               let fetched = await fetchWithTabCookies(url: url, webView: webView) {
                let (mime, enc) = Self.parseContentType(type, fallbackMime: fetched.mimeType, fallbackEncoding: fetched.encoding)
                return .loadFiltered(data: fetched.data, mimeType: mime, encoding: enc, baseURL: url)
            }
        }
        return .allow
    }

    /// What an extension's changed response headers can do to a navigation, whose response
    /// WebKit has already read: whether it becomes a download, `Set-Cookie` values it added,
    /// a new `Content-Type`, and the names of the changes that can't take effect.
    static func navigationHeaderEffects(
        original: [[String: String]], modified: [[String: String]]
    ) -> (download: Bool, addedCookies: [String], contentType: String?, ignored: Set<String>) {
        func values(_ list: [[String: String]]) -> [String: [String]] {
            var map: [String: [String]] = [:]
            for header in list { map[(header["name"] ?? "").lowercased(), default: []].append(header["value"] ?? "") }
            return map
        }
        let before = values(original), after = values(modified)
        let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
        let disposition = after["content-disposition"]?.first?.lowercased()
        let download = changed.contains("content-disposition") && disposition?.hasPrefix("attachment") == true
        let addedCookies = (after["set-cookie"] ?? []).filter { !(before["set-cookie"] ?? []).contains($0) }
        let contentType = changed.contains("content-type") ? after["content-type"]?.first : nil
        var ignored = changed
        if download { ignored.remove("content-disposition") }
        // Removed cookies can't be taken back; added ones are stored.
        if (before["set-cookie"] ?? []).allSatisfy({ (after["set-cookie"] ?? []).contains($0) }) { ignored.remove("set-cookie") }
        if contentType != nil { ignored.remove("content-type") }
        return (download, addedCookies, contentType, ignored)
    }

    // MARK: Firefox webRequest.filterResponseData execution

    @MainActor
    func applyResponseFilter(requestID: String, data: Data) async -> Data {
        notifiedRequests.removeValue(forKey: requestID)
        guard let filters = attachedFilters.removeValue(forKey: requestID), !filters.isEmpty else {
            return data
        }
        var current = data
        for filter in filters {
            if let override = filterResolverOverride {
                if let replaced = await override(requestID, filter.extensionID, current) {
                    current = replaced
                }
                continue
            }
            if let replaced = await sendFilterDataToExtension(requestID: requestID, extensionID: filter.extensionID, data: current) {
                current = replaced
            }
        }
        return current
    }

    @MainActor
    private func sendFilterDataToExtension(requestID: String, extensionID: String, data: Data) async -> Data? {
        let key = "\(requestID):\(extensionID)"
        return await withCheckedContinuation { continuation in
            pendingFilters[key] = (extensionID, { result in
                continuation.resume(returning: result)
            })
            ExtensionEventPush.shared.emit(
                Self.filterDataEvent,
                args: [[
                    "requestId": requestID,
                    "dataBase64": data.base64EncodedString(),
                ]],
                to: extensionID
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                if let entry = self?.pendingFilters.removeValue(forKey: key) {
                    entry.resume(nil)
                }
            }
        }
    }

    // MARK: In-page fetch / XHR resolution

    @MainActor
    func resolvePageBeforeRequest(
        urlString: String,
        method: String,
        headers: [[String: Any]],
        resourceType: String,
        tab: Tab?,
        isMainFrame: Bool = true,
        frameOrigin: URL? = nil,
        webView: WKWebView? = nil
    ) async -> [String: Any] {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return ["action": "allow", "needsResponseHook": false]
        }
        let type = resourceType.lowercased()
        let beforeMatches = matchingListeners(phase: .beforeRequest, url: url, types: [type])
        let headerMatches = matchingListeners(phase: .beforeSendHeaders, url: url, types: [type])
        let respMatches = matchingListeners(phase: .headersReceived, url: url, types: [type])
        guard !beforeMatches.isEmpty || !headerMatches.isEmpty || !respMatches.isEmpty else {
            return ["action": "allow", "needsResponseHook": false]
        }

        let tabIndex = tab.flatMap { target in
            BrowserState.shared.allTabs.firstIndex { $0 === target }
        }
        let reqID = newRequestID()
        var baseDetails: [String: Any] = [
            "requestId": reqID,
            "url": url.absoluteString,
            "method": method.uppercased(),
            "frameId": isMainFrame ? 0 : 1,
            "parentFrameId": isMainFrame ? -1 : 0,
            "type": type,
            "timeStamp": Date().timeIntervalSince1970 * 1000,
        ]
        if let frameOrigin { baseDetails["initiator"] = Self.originString(frameOrigin) }

        for listener in beforeMatches {
            guard let reply = await queryListener(
                phase: .beforeRequest, listener: listener, url: url, tab: tab, tabIndex: tabIndex,
                details: baseDetails, frameOrigin: frameOrigin
            ) else { continue }
            if reply["cancel"] as? Bool == true {
                attachedFilters.removeValue(forKey: reqID)
                return ["action": "cancel", "requestId": reqID]
            }
            if let redirectStr = reply["redirectUrl"] as? String,
               let redirectURL = Self.validatedRedirectURL(redirectStr, from: url) {
                attachedFilters.removeValue(forKey: reqID)
                return ["action": "redirect", "redirectUrl": redirectURL.absoluteString, "requestId": reqID]
            }
        }

        var workingHeaders = Self.normalizeHeaders(headers)
        var modifiedHeaders = false
        for listener in headerMatches {
            var details = baseDetails
            details["requestHeaders"] = workingHeaders
            guard let reply = await queryListener(
                phase: .beforeSendHeaders, listener: listener, url: url, tab: tab, tabIndex: tabIndex,
                details: details, frameOrigin: frameOrigin
            ) else { continue }
            if reply["cancel"] as? Bool == true {
                attachedFilters.removeValue(forKey: reqID)
                return ["action": "cancel", "requestId": reqID]
            }
            if let nextHeaders = reply["requestHeaders"] as? [[String: Any]] {
                workingHeaders = Self.normalizeHeaders(nextHeaders)
                modifiedHeaders = true
            }
        }

        let needsResponseHook = !respMatches.isEmpty || hasAttachedFilter(requestID: reqID)
        prunePageRequests()
        if modifiedHeaders || needsResponseHook {
            pendingPageRequests[reqID] = PageRequestContext(
                webViewID: webView.map(ObjectIdentifier.init),
                frameOrigin: frameOrigin,
                url: url,
                method: method.uppercased(),
                resourceType: type,
                modifiedHeaders: modifiedHeaders ? workingHeaders : nil,
                isMainFrame: isMainFrame,
                tab: tab,
                createdAt: Date()
            )
        }
        // Never return extension-modified request headers to page JS: apply them natively instead.
        if modifiedHeaders {
            return [
                "action": "proxy",
                "requestId": reqID,
                "needsResponseHook": needsResponseHook,
            ]
        }
        return [
            "action": "allow",
            "requestId": reqID,
            "needsResponseHook": needsResponseHook,
        ]
    }

    /// Executes an in-page fetch/XHR natively when an extension modified `requestHeaders`, so
    /// added headers (e.g. `Authorization`) are never revealed to page script. Enforces CORS
    /// against the asking frame's security origin before returning the response.
    @MainActor
    func executePageProxy(
        requestID: String,
        bodyBase64: String?,
        credentials: String,
        frameOrigin: URL?,
        webView: WKWebView?
    ) async -> [String: Any] {
        prunePageRequests()
        guard let ctx = pendingPageRequests.removeValue(forKey: requestID),
              ctx.webViewID == webView.map(ObjectIdentifier.init),
              Self.originsEqual(ctx.frameOrigin, frameOrigin),
              let headers = ctx.modifiedHeaders else {
            return ["ok": false, "error": "Invalid proxy request"]
        }
        var req = URLRequest(url: ctx.url)
        req.httpMethod = ctx.method
        req.httpShouldHandleCookies = false
        for item in headers {
            if let name = item["name"], !name.isEmpty {
                req.addValue(item["value"] ?? "", forHTTPHeaderField: name)
            }
        }
        if let bodyBase64, !bodyBase64.isEmpty, ctx.method != "GET", ctx.method != "HEAD" {
            req.httpBody = Data(base64Encoded: bodyBase64)
        }
        let sameOrigin = Self.originsEqual(frameOrigin, ctx.url)
        if let frameOrigin {
            req.setValue(Self.originString(frameOrigin), forHTTPHeaderField: "Origin")
        }
        let sendCookies = credentials == "include" || (credentials == "same-origin" && sameOrigin)
        let cookieStore = webView?.configuration.websiteDataStore.httpCookieStore
        if sendCookies, let cookieStore, req.value(forHTTPHeaderField: "Cookie") == nil {
            let cookies: [HTTPCookie] = await withCheckedContinuation { cont in
                cookieStore.getAllCookies { cont.resume(returning: $0) }
            }
            for (k, v) in HTTPCookie.requestHeaderFields(with: FaviconStore.cookies(cookies, for: ctx.url)) {
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        guard let (rawData, http) = await Self.refetchAnyStatus(req) else {
            return ["ok": false, "error": "Network error"]
        }
        let statusLine = "HTTP/1.1 \(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))"
        let origRespHeaders = Self.headerArray(from: http.allHeaderFields)
        let postDecision = await resolvePageHeadersReceived(
            requestID: requestID,
            urlString: http.url?.absoluteString ?? ctx.url.absoluteString,
            method: ctx.method,
            statusCode: http.statusCode,
            statusLine: statusLine,
            responseHeaders: origRespHeaders,
            resourceType: ctx.resourceType,
            tab: ctx.tab,
            isMainFrame: ctx.isMainFrame,
            frameOrigin: frameOrigin
        )
        if postDecision["action"] as? String == "cancel" {
            return ["ok": false, "error": "Cancelled"]
        }
        var finalHeaders = (postDecision["responseHeaders"] as? [[String: String]]) ?? origRespHeaders
        if !sameOrigin {
            let acao = Self.headerValue("access-control-allow-origin", in: finalHeaders)
            let expectedOrigin = frameOrigin.map(Self.originString) ?? ""
            let originAllowed: Bool
            if sendCookies {
                let acac = Self.headerValue("access-control-allow-credentials", in: finalHeaders)?.lowercased() == "true"
                originAllowed = acac && acao == expectedOrigin && !expectedOrigin.isEmpty
            } else {
                originAllowed = acao == "*" || (acao == expectedOrigin && !expectedOrigin.isEmpty)
            }
            guard originAllowed else {
                return ["ok": false, "error": "Blocked by CORS policy"]
            }
            let exposed = Set(
                (Self.headerValue("access-control-expose-headers", in: finalHeaders) ?? "")
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            )
            let safe: Set<String> = ["cache-control", "content-language", "content-length", "content-type", "expires", "last-modified", "pragma"]
            finalHeaders = finalHeaders.filter { item in
                let lower = (item["name"] ?? "").lowercased()
                return safe.contains(lower) || exposed.contains(lower) || (exposed.contains("*") && !sendCookies)
            }
        }
        var body = rawData
        if postDecision["filterActive"] as? Bool == true {
            body = await applyResponseFilter(requestID: requestID, data: body)
        }
        return [
            "ok": true,
            "status": http.statusCode,
            "statusText": HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
            "url": http.url?.absoluteString ?? ctx.url.absoluteString,
            "headers": finalHeaders,
            "bodyBase64": body.base64EncodedString(),
        ]
    }

    @MainActor
    func resolvePageHeadersReceived(
        requestID: String,
        urlString: String,
        method: String,
        statusCode: Int,
        statusLine: String,
        responseHeaders: [[String: Any]],
        resourceType: String,
        tab: Tab?,
        isMainFrame: Bool = true,
        frameOrigin: URL? = nil
    ) async -> [String: Any] {
        guard let url = URL(string: urlString) else {
            return ["action": "allow", "filterActive": hasAttachedFilter(requestID: requestID)]
        }
        let type = resourceType.lowercased()
        let matches = matchingListeners(phase: .headersReceived, url: url, types: [type])
        let tabIndex = tab.flatMap { target in
            BrowserState.shared.allTabs.firstIndex { $0 === target }
        }
        var workingHeaders = Self.normalizeHeaders(responseHeaders)
        var modifiedHeaders = false

        var baseDetails: [String: Any] = [
            "requestId": requestID,
            "url": url.absoluteString,
            "method": method.uppercased(),
            "frameId": isMainFrame ? 0 : 1,
            "parentFrameId": isMainFrame ? -1 : 0,
            "type": type,
            "timeStamp": Date().timeIntervalSince1970 * 1000,
            "statusCode": statusCode,
            "statusLine": statusLine,
        ]
        if let frameOrigin { baseDetails["initiator"] = Self.originString(frameOrigin) }

        for listener in matches {
            var details = baseDetails
            details["responseHeaders"] = workingHeaders
            guard let reply = await queryListener(
                phase: .headersReceived, listener: listener, url: url, tab: tab, tabIndex: tabIndex,
                details: details, frameOrigin: frameOrigin
            ) else { continue }
            if reply["cancel"] as? Bool == true {
                attachedFilters.removeValue(forKey: requestID)
                return ["action": "cancel"]
            }
            if let redirectStr = reply["redirectUrl"] as? String,
               let redirectURL = Self.validatedRedirectURL(redirectStr, from: url) {
                attachedFilters.removeValue(forKey: requestID)
                return ["action": "redirect", "redirectUrl": redirectURL.absoluteString]
            }
            if let nextHeaders = reply["responseHeaders"] as? [[String: Any]] {
                workingHeaders = Self.normalizeHeaders(nextHeaders)
                modifiedHeaders = true
            }
        }

        var result: [String: Any] = [
            "action": "allow",
            "filterActive": hasAttachedFilter(requestID: requestID),
        ]
        if modifiedHeaders { result["responseHeaders"] = workingHeaders }
        return result
    }

    private func prunePageRequests() {
        let cutoff = Date().addingTimeInterval(-60)
        pendingPageRequests = pendingPageRequests.filter { $0.value.createdAt >= cutoff }
    }

    static func originURL(from securityOrigin: WKSecurityOrigin) -> URL? {
        let proto = securityOrigin.protocol.lowercased()
        guard (proto == "http" || proto == "https"), !securityOrigin.host.isEmpty else { return nil }
        var comps = URLComponents()
        comps.scheme = proto
        comps.host = securityOrigin.host
        if securityOrigin.port > 0 { comps.port = securityOrigin.port }
        comps.path = "/"
        return comps.url
    }

    static func originString(_ url: URL) -> String {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return "" }
        let defaultPort = scheme == "https" ? 443 : (scheme == "http" ? 80 : nil)
        if let port = url.port, port != defaultPort { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    static func originsEqual(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        let sa = originString(a), sb = originString(b)
        return !sa.isEmpty && sa == sb
    }

    // MARK: Internals

    private func newRequestID() -> String {
        "tuff-wr-\(UUID().uuidString.lowercased())"
    }

    private func nextID() -> Int {
        let id = nextRequestID
        nextRequestID += 1
        return id
    }

    private func matchingListeners(phase: Phase, url: URL, types: [String]) -> [Listener] {
        let wanted = Set(types.map { $0.lowercased() })
        return (listeners[phase] ?? []).filter { listener in
            if let allowedTypes = listener.types, allowedTypes.isDisjoint(with: wanted) {
                return false
            }
            return Self.matchesAnyPattern(listener.urls, url: url)
        }
    }

    @MainActor
    private func queryListener(
        phase: Phase,
        listener: Listener,
        url: URL,
        tab: Tab?,
        tabIndex: Int?,
        details: [String: Any],
        frameOrigin: URL? = nil
    ) async -> [String: Any]? {
        if let override = requestResolverOverride {
            if let reqID = details["requestId"] as? String {
                recordNotifiedRequest(requestID: reqID, url: url, tab: tab, extensionID: listener.extensionID)
            }
            return await override(phase, listener.extensionID, details)
        }
        guard let context = ExtensionManager.shared.contexts[listener.extensionID],
              context.hasAccess(to: url, in: tab) else { return nil }
        if let frameOrigin, !context.hasAccess(to: frameOrigin, in: tab) { return nil }
        if let reqID = details["requestId"] as? String {
            recordNotifiedRequest(requestID: reqID, url: url, tab: tab, extensionID: listener.extensionID)
        }
        return await askExtension(phase: phase, extensionID: listener.extensionID, details: details, tabIndex: tabIndex)
    }

    @MainActor
    private func askExtension(phase: Phase, extensionID: String, details: [String: Any], tabIndex: Int?) async -> [String: Any]? {
        await withCheckedContinuation { continuation in
            let reqID = nextID()
            pendingBlocking[reqID] = (extensionID, { response in
                continuation.resume(returning: response)
            })
            var extra: [String: Any] = phase == .authRequired
                ? ["authRequest": reqID]
                : ["blockingWebRequest": reqID]
            if let tabIndex { extra["tabs"] = ["tabId": tabIndex] }
            ExtensionEventPush.shared.emit(phase.eventName, args: [details], extra: extra, to: extensionID)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                if let entry = self?.pendingBlocking.removeValue(forKey: reqID) {
                    entry.resume(nil)
                }
            }
        }
    }

    private func allowRedirect(for webView: WKWebView?) -> Bool {
        guard let webView else { return true }
        let key = ObjectIdentifier(webView)
        let now = Date()
        if let existing = redirectCounts[key], now.timeIntervalSince(existing.lastAt) < 3 {
            if existing.count >= 10 { return false }
            redirectCounts[key] = (existing.count + 1, now)
        } else {
            redirectCounts[key] = (1, now)
        }
        return true
    }

    private func recordReissuedRequest(url: String, headers: [String: String]) {
        let now = Date()
        reissuedRequests.removeAll { $0.expires < now }
        reissuedRequests.append(ReissuedRequest(url: url, headers: headers, expires: now.addingTimeInterval(5)))
    }

    private func consumeReissuedRequest(url: String, headers: [String: String]) -> Bool {
        let now = Date()
        reissuedRequests.removeAll { $0.expires < now }
        guard let idx = reissuedRequests.firstIndex(where: { $0.url == url && Self.headersEqual($0.headers, headers) }) else {
            return false
        }
        reissuedRequests.remove(at: idx)
        return true
    }

    /// A session with no cookie jar, cache or credential store of its own: the only cookies a
    /// refetch sends are the tab's, matched by `FaviconStore.cookies` (host-only cookies stay on
    /// their host, paths match on `/` boundaries), and it never follows a redirect, which would
    /// carry the Cookie header to wherever it points.
    private static let refetchSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    /// The most a refetched document may be; bigger ones are shown unfiltered.
    static let refetchLimit = 32 << 20

    @MainActor
    private func fetchWithTabCookies(url: URL, webView: WKWebView?) async -> (data: Data, mimeType: String, encoding: String)? {
        var req = URLRequest(url: url)
        req.httpShouldHandleCookies = false
        if let ua = webView?.customUserAgent, !ua.isEmpty {
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        let cookieStore = webView?.configuration.websiteDataStore.httpCookieStore
        if let cookieStore {
            let cookies: [HTTPCookie] = await withCheckedContinuation { cont in
                cookieStore.getAllCookies { cont.resume(returning: $0) }
            }
            for (k, v) in HTTPCookie.requestHeaderFields(with: FaviconStore.cookies(cookies, for: url)) {
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        guard let (data, http) = await Self.refetch(req) else { return nil }
        // The page shown is this response, so its cookies are the ones to keep.
        if let cookieStore, let fields = http.allHeaderFields as? [String: String] {
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
                await withCheckedContinuation { cont in cookieStore.setCookie(cookie) { cont.resume() } }
            }
        }
        return (data, http.mimeType ?? "text/html", http.textEncodingName ?? "utf-8")
    }

    private final class BoundedFetchDelegate: NSObject, URLSessionDataDelegate {
        let limit: Int
        let require2xx: Bool
        private var response: HTTPURLResponse?
        private var buffer = Data()
        private var continuation: CheckedContinuation<(Data, HTTPURLResponse)?, Never>?
        private var exceeded = false

        init(limit: Int, require2xx: Bool, continuation: CheckedContinuation<(Data, HTTPURLResponse)?, Never>) {
            self.limit = limit
            self.require2xx = require2xx
            self.continuation = continuation
        }

        private func finish(_ value: (Data, HTTPURLResponse)?) {
            guard let cont = continuation else { return }
            continuation = nil
            cont.resume(returning: value)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse,
                  (!require2xx || (200..<300).contains(http.statusCode)),
                  http.expectedContentLength <= Int64(limit) else {
                completionHandler(.cancel)
                return
            }
            self.response = http
            if http.expectedContentLength > 0 { buffer.reserveCapacity(Int(http.expectedContentLength)) }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if buffer.count + data.count > limit {
                exceeded = true
                dataTask.cancel()
                return
            }
            buffer.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard error == nil, !exceeded, let response else {
                finish(nil)
                return
            }
            finish((buffer, response))
        }
    }

    private nonisolated static func refetch(_ request: URLRequest, require2xx: Bool) async -> (Data, HTTPURLResponse)? {
        let task = refetchSession.dataTask(with: request)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let delegate = BoundedFetchDelegate(limit: refetchLimit, require2xx: require2xx, continuation: cont)
                task.delegate = delegate
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Reads a 2xx response of at most `refetchLimit` bytes, off the main actor.
    private nonisolated static func refetch(_ request: URLRequest) async -> (Data, HTTPURLResponse)? {
        await refetch(request, require2xx: true)
    }

    /// Reads an HTTP response of any status (up to `refetchLimit` bytes), off the main actor, for
    /// native execution of header-modified in-page fetch/XHR requests.
    private nonisolated static func refetchAnyStatus(_ request: URLRequest) async -> (Data, HTTPURLResponse)? {
        await refetch(request, require2xx: false)
    }

    // MARK: On-demand page hook installation

    private func syncPageHookState() {
        let needed = hasPageInterceptors
        guard needed != pageHookInstalled else { return }
        pageHookInstalled = needed
        if needed {
            let pageScript = ExtensionContentScripts.makeScript(
                source: Self.pageHookScript, time: .atDocumentStart, mainFrameOnly: false,
                include: WebEngine.webURLPatterns, exclude: [], world: .page
            )
            let relayScript = ExtensionContentScripts.makeScript(
                source: Self.isolatedRelayScript, time: .atDocumentStart, mainFrameOnly: false,
                include: WebEngine.webURLPatterns, exclude: [], world: WebEngine.scriptWorld
            )
            installedScript = pageScript
            installedRelayScript = relayScript
            for controller in controllers.allObjects {
                installPageHook(into: controller)
            }
            for tab in BrowserState.shared.allTabs {
                guard let webView = tab.webView, tab.hostExtension == nil else { continue }
                webView.evaluateJavaScript(Self.isolatedRelayScript, in: nil, in: WebEngine.scriptWorld) { _ in }
                webView.evaluateJavaScript(Self.pageHookScript, in: nil, in: .page) { _ in }
            }
        } else {
            let oldPageScript = installedScript
            let oldRelayScript = installedRelayScript
            installedScript = nil
            installedRelayScript = nil
            for controller in controllers.allObjects {
                controller.removeScriptMessageHandler(forName: Self.messageHandlerName, contentWorld: WebEngine.scriptWorld)
                if controller.responds(to: Self.removeScriptSelector) {
                    if let oldPageScript { controller.perform(Self.removeScriptSelector, with: oldPageScript) }
                    if let oldRelayScript { controller.perform(Self.removeScriptSelector, with: oldRelayScript) }
                }
            }
            for tab in BrowserState.shared.allTabs {
                guard let webView = tab.webView, tab.hostExtension == nil else { continue }
                webView.evaluateJavaScript("if (window.__tuffWRDisable) window.__tuffWRDisable();", in: nil, in: .page) { _ in }
            }
        }
    }

    private func installPageHook(into controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: Self.messageHandlerName, contentWorld: WebEngine.scriptWorld)
        controller.addScriptMessageHandler(self, contentWorld: WebEngine.scriptWorld, name: Self.messageHandlerName)
        if let relay = installedRelayScript {
            controller.addUserScript(relay)
        }
        if let script = installedScript {
            controller.addUserScript(script)
        }
    }

    // MARK: Parsing & matching helpers

    static func parseDecision(_ reply: [String: Any]?) -> AuthDecision {
        guard let reply else { return .none }
        if reply["cancel"] as? Bool == true {
            return .cancel
        }
        if let creds = reply["authCredentials"] as? [String: Any],
           let username = creds["username"] as? String,
           let password = creds["password"] as? String {
            return .credentials(username: username, password: password)
        }
        return .none
    }

    static func validatedRedirectURL(_ raw: String, from original: URL) -> URL? {
        guard let url = URL(string: raw, relativeTo: original)?.absoluteURL,
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "data", "about", "webkit-extension", "chrome-extension", "moz-extension"].contains(scheme),
              url.absoluteString != original.absoluteString else { return nil }
        return url
    }

    static func headerArray(from fields: [AnyHashable: Any]) -> [[String: String]] {
        fields.map { ["name": "\($0.key)", "value": "\($0.value)"] }
            .sorted { ($0["name"] ?? "").lowercased() < ($1["name"] ?? "").lowercased() }
    }

    static func normalizeHeaders(_ list: [[String: Any]]) -> [[String: String]] {
        list.compactMap { item in
            guard let name = item["name"] as? String, !name.isEmpty else { return nil }
            let value = (item["value"] as? String) ?? ""
            return ["name": name, "value": value]
        }
    }

    static func headerDictionary(from list: [[String: String]]) -> [String: String] {
        var out: [String: String] = [:]
        for item in list {
            guard let name = item["name"], !name.isEmpty else { continue }
            // URLRequest has one value per field. Let the last edit win even if
            // an extension used different capitalization from the original.
            out[name.lowercased()] = item["value"] ?? ""
        }
        return out
    }

    static func headerValue(_ lowerName: String, in list: [[String: String]]) -> String? {
        list.first { ($0["name"] ?? "").lowercased() == lowerName }?["value"]
    }

    static func headersEqual(_ a: [String: String], _ b: [String: String]) -> Bool {
        guard a.count == b.count else { return false }
        // Incoming requests can already contain case variants. Preserve all
        // their values without relying on dictionary iteration order.
        func grouped(_ fields: [String: String]) -> [String: [String]] {
            Dictionary(grouping: fields, by: { $0.key.lowercased() })
                .mapValues { $0.map(\.value).sorted() }
        }
        return grouped(a) == grouped(b)
    }

    static func parseContentType(_ header: String?, fallbackMime: String, fallbackEncoding: String) -> (mime: String, encoding: String) {
        guard let header, !header.isEmpty else { return (fallbackMime, fallbackEncoding) }
        let parts = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        let mime = parts.first.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackMime
        var encoding = fallbackEncoding
        for part in parts.dropFirst() {
            let lower = part.lowercased()
            if lower.hasPrefix("charset=") {
                encoding = String(part.dropFirst("charset=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            }
        }
        return (mime, encoding)
    }

    static func matchesAnyPattern(_ patterns: [String], url: URL) -> Bool {
        guard !patterns.isEmpty else { return true }
        for pattern in patterns {
            if pattern == "<all_urls>" || pattern == "*://*/*" { return true }
            if ExtensionExternalMessaging.matches(pattern, url) { return true }
        }
        return false
    }

    // MARK: In-page interception script (only injected while blocking listeners exist)

    /// Runs in `WebEngine.scriptWorld` (isolated from page JS) so the native message handler is
    /// never exposed in the page's `window.webkit.messageHandlers`.
    static let isolatedRelayScript = #"""
    (() => {
      if (window.__tuffWRRelayInstalled) return;
      window.__tuffWRRelayInstalled = true;
      window.addEventListener('__tuffWRReq', (ev) => {
        const detail = ev && ev.detail;
        if (!detail || typeof detail.id !== 'string') return;
        const respond = (result) => {
          window.dispatchEvent(new CustomEvent('__tuffWRResp', { detail: { id: detail.id, result } }));
        };
        try {
          window.webkit.messageHandlers.__tuffWebRequestBlocking.postMessage(detail.payload)
            .then(respond, () => respond({ action: 'allow', needsResponseHook: false }));
        } catch (e) {
          respond({ action: 'allow', needsResponseHook: false });
        }
      }, true);
    })();
    """#

    static let pageHookScript = #"""
    (() => {
      if (window.__tuffWRInstalled) return;
      window.__tuffWRInstalled = true;
      const origFetch = window.fetch.bind(window);
      const origXHROpen = XMLHttpRequest.prototype.open;
      const origXHRSetHeader = XMLHttpRequest.prototype.setRequestHeader;
      const origXHRSend = XMLHttpRequest.prototype.send;
      const pending = new Map();
      let seq = 0;
      window.addEventListener('__tuffWRResp', (ev) => {
        const d = ev && ev.detail;
        if (!d || typeof d.id !== 'string') return;
        const resolve = pending.get(d.id);
        if (resolve) { pending.delete(d.id); resolve(d.result); }
      }, true);
      const post = (payload) => new Promise((resolve) => {
        const id = 'wr-' + (++seq) + '-' + Math.random().toString(36).slice(2);
        pending.set(id, resolve);
        window.dispatchEvent(new CustomEvent('__tuffWRReq', { detail: { id, payload } }));
      });
      const bytesToBase64 = (buf) => {
        const u8 = buf instanceof Uint8Array ? buf : new Uint8Array(buf);
        let bin = '';
        for (let i = 0; i < u8.length; i += 0x8000) bin += String.fromCharCode.apply(null, u8.subarray(i, i + 0x8000));
        return btoa(bin);
      };
      const base64ToBytes = (b64) => {
        const bin = atob(b64 || '');
        const u8 = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) u8[i] = bin.charCodeAt(i);
        return u8;
      };
      const headersToArray = (h) => {
        const arr = [];
        if (!h) return arr;
        try {
          new Headers(h).forEach((value, name) => arr.push({ name, value }));
        } catch (e) {}
        return arr;
      };
      const arrayToHeaders = (arr) => {
        const h = new Headers();
        for (const item of (arr || [])) {
          if (item && item.name) {
            try { h.append(String(item.name), String(item.value || '')); } catch (e) {}
          }
        }
        return h;
      };

      const runFetch = async (input, init, depth) => {
        const rawUrl = typeof input === 'string' ? input : (input && input.url) || '';
        let fullUrl;
        try { fullUrl = new URL(rawUrl, location.href).href; } catch (e) { return origFetch(input, init); }
        if (!/^https?:\/\//i.test(fullUrl)) return origFetch(input, init);

        const method = ((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        const reqHeaders = headersToArray((init && init.headers) || (input && input.headers));
        const pre = await post({
          phase: 'beforeRequest',
          url: fullUrl,
          method,
          headers: reqHeaders,
          resourceType: 'xmlhttprequest',
        });
        if (pre && pre.action === 'cancel') {
          throw new TypeError('Failed to fetch');
        }
        if (pre && pre.action === 'redirect' && pre.redirectUrl && depth < 10) {
          return runFetch(pre.redirectUrl, init, depth + 1);
        }
        if (pre && pre.action === 'proxy' && pre.requestId) {
          let bodyBase64 = null;
          if (init && init.body != null && method !== 'GET' && method !== 'HEAD') {
            try {
              const buf = await new Response(init.body).arrayBuffer();
              bodyBase64 = bytesToBase64(buf);
            } catch (e) {}
          }
          const creds = (init && init.credentials) || (input && input.credentials) || 'same-origin';
          const proxied = await post({
            phase: 'executeProxy',
            requestId: pre.requestId,
            bodyBase64,
            credentials: creds,
          });
          if (!proxied || !proxied.ok) throw new TypeError('Failed to fetch');
          return new Response(base64ToBytes(proxied.bodyBase64), {
            status: proxied.status || 200,
            statusText: proxied.statusText || '',
            headers: arrayToHeaders(proxied.headers || []),
          });
        }
        const resp = await origFetch(input, init);
        if (!pre || !pre.needsResponseHook) return resp;

        const respHeadersArr = headersToArray(resp.headers);
        const postDecision = await post({
          phase: 'headersReceived',
          requestId: pre.requestId,
          url: resp.url || fullUrl,
          method,
          statusCode: resp.status,
          statusLine: 'HTTP/1.1 ' + resp.status + ' ' + (resp.statusText || ''),
          responseHeaders: respHeadersArr,
          resourceType: 'xmlhttprequest',
        });
        if (postDecision && postDecision.action === 'cancel') {
          throw new TypeError('Failed to fetch');
        }
        if (postDecision && postDecision.action === 'redirect' && postDecision.redirectUrl && depth < 10) {
          return runFetch(postDecision.redirectUrl, init, depth + 1);
        }
        const hasNewHeaders = postDecision && Array.isArray(postDecision.responseHeaders);
        const filterActive = !!(postDecision && postDecision.filterActive);
        if (!hasNewHeaders && !filterActive) return resp;

        let bodyBytes;
        if (filterActive) {
          const origBuf = await resp.arrayBuffer();
          const filtered = await post({
            phase: 'filterData',
            requestId: pre.requestId,
            dataBase64: bytesToBase64(origBuf),
          });
          bodyBytes = filtered && typeof filtered.dataBase64 === 'string'
            ? base64ToBytes(filtered.dataBase64)
            : new Uint8Array(origBuf);
        } else {
          bodyBytes = await resp.arrayBuffer();
        }
        const finalHeaders = hasNewHeaders ? arrayToHeaders(postDecision.responseHeaders) : resp.headers;
        return new Response(bodyBytes, { status: resp.status, statusText: resp.statusText, headers: finalHeaders });
      };

      window.fetch = (input, init) => runFetch(input, init, 0);

      XMLHttpRequest.prototype.open = function(method, url, asyncFlag, user, password) {
        this.__tuffWR = {
          method: String(method || 'GET').toUpperCase(),
          url: String(url || ''),
          async: asyncFlag !== false,
          user,
          password,
          headers: [],
        };
        return origXHROpen.apply(this, arguments);
      };

      XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
        if (this.__tuffWR) this.__tuffWR.headers.push({ name: String(name), value: String(value) });
        return origXHRSetHeader.apply(this, arguments);
      };

      XMLHttpRequest.prototype.send = function(body) {
        const info = this.__tuffWR;
        if (!info || !info.async) return origXHRSend.apply(this, arguments);
        let fullUrl;
        try { fullUrl = new URL(info.url, location.href).href; } catch (e) { return origXHRSend.apply(this, arguments); }
        if (!/^https?:\/\//i.test(fullUrl)) return origXHRSend.apply(this, arguments);

        const xhr = this;
        post({
          phase: 'beforeRequest',
          url: fullUrl,
          method: info.method,
          headers: info.headers,
          resourceType: 'xmlhttprequest',
        }).then(async (pre) => {
          if (pre && pre.action === 'cancel') {
            xhr.dispatchEvent(new ProgressEvent('error'));
            xhr.dispatchEvent(new ProgressEvent('loadend'));
            return;
          }
          if (pre && pre.action === 'proxy' && pre.requestId) {
            try {
              let bodyBase64 = null;
              if (body !== undefined && body !== null && info.method !== 'GET' && info.method !== 'HEAD') {
                try {
                  const buf = await new Response(body).arrayBuffer();
                  bodyBase64 = bytesToBase64(buf);
                } catch (e) {}
              }
              const proxied = await post({
                phase: 'executeProxy',
                requestId: pre.requestId,
                bodyBase64,
                credentials: xhr.withCredentials ? 'include' : 'same-origin',
              });
              if (!proxied || !proxied.ok) {
                xhr.dispatchEvent(new ProgressEvent('error'));
                xhr.dispatchEvent(new ProgressEvent('loadend'));
                return;
              }
              const bytes = base64ToBytes(proxied.bodyBase64);
              const finalHdrs = proxied.headers || [];
              const text = new TextDecoder().decode(bytes);
              Object.defineProperty(xhr, 'readyState', { value: 4, configurable: true });
              Object.defineProperty(xhr, 'status', { value: proxied.status || 200, configurable: true });
              Object.defineProperty(xhr, 'statusText', { value: proxied.statusText || '', configurable: true });
              Object.defineProperty(xhr, 'responseURL', { value: proxied.url || fullUrl, configurable: true });
              Object.defineProperty(xhr, 'responseText', { value: text, configurable: true });
              const respVal = xhr.responseType === 'arraybuffer' ? bytes.buffer
                : xhr.responseType === 'json' ? (() => { try { return JSON.parse(text); } catch (e) { return null; } })()
                : text;
              Object.defineProperty(xhr, 'response', { value: respVal, configurable: true });
              xhr.getResponseHeader = (name) => {
                const lower = String(name || '').toLowerCase();
                const hit = finalHdrs.find((h) => h.name && h.name.toLowerCase() === lower);
                return hit ? hit.value : null;
              };
              xhr.getAllResponseHeaders = () => finalHdrs.map((h) => h.name + ': ' + h.value).join('\r\n');
              xhr.dispatchEvent(new Event('readystatechange'));
              xhr.dispatchEvent(new ProgressEvent('load'));
              xhr.dispatchEvent(new ProgressEvent('loadend'));
            } catch (e) {
              xhr.dispatchEvent(new ProgressEvent('error'));
              xhr.dispatchEvent(new ProgressEvent('loadend'));
            }
            return;
          }
          const targetUrl = (pre && pre.action === 'redirect' && pre.redirectUrl) ? pre.redirectUrl : fullUrl;
          const headersToUse = info.headers;
          if (pre && pre.needsResponseHook) {
            try {
              const init = {
                method: info.method,
                headers: arrayToHeaders(headersToUse),
                credentials: xhr.withCredentials ? 'include' : 'same-origin',
              };
              if (body !== undefined && body !== null && info.method !== 'GET' && info.method !== 'HEAD') init.body = body;
              const resp = await origFetch(targetUrl, init);
              const postDecision = await post({
                phase: 'headersReceived',
                requestId: pre.requestId,
                url: resp.url || targetUrl,
                method: info.method,
                statusCode: resp.status,
                statusLine: 'HTTP/1.1 ' + resp.status + ' ' + (resp.statusText || ''),
                responseHeaders: headersToArray(resp.headers),
                resourceType: 'xmlhttprequest',
              });
              if (postDecision && postDecision.action === 'cancel') {
                xhr.dispatchEvent(new ProgressEvent('error'));
                xhr.dispatchEvent(new ProgressEvent('loadend'));
                return;
              }
              let finalResp = resp;
              if (postDecision && postDecision.action === 'redirect' && postDecision.redirectUrl) {
                finalResp = await origFetch(postDecision.redirectUrl, init);
              }
              const finalHdrs = (postDecision && Array.isArray(postDecision.responseHeaders))
                ? postDecision.responseHeaders
                : headersToArray(finalResp.headers);
              let bytes = new Uint8Array(await finalResp.arrayBuffer());
              if (postDecision && postDecision.filterActive) {
                const filtered = await post({
                  phase: 'filterData',
                  requestId: pre.requestId,
                  dataBase64: bytesToBase64(bytes),
                });
                if (filtered && typeof filtered.dataBase64 === 'string') bytes = base64ToBytes(filtered.dataBase64);
              }
              const text = new TextDecoder().decode(bytes);
              Object.defineProperty(xhr, 'readyState', { value: 4, configurable: true });
              Object.defineProperty(xhr, 'status', { value: finalResp.status, configurable: true });
              Object.defineProperty(xhr, 'statusText', { value: finalResp.statusText || '', configurable: true });
              Object.defineProperty(xhr, 'responseURL', { value: finalResp.url || targetUrl, configurable: true });
              Object.defineProperty(xhr, 'responseText', { value: text, configurable: true });
              const respVal = xhr.responseType === 'arraybuffer' ? bytes.buffer
                : xhr.responseType === 'json' ? (() => { try { return JSON.parse(text); } catch (e) { return null; } })()
                : text;
              Object.defineProperty(xhr, 'response', { value: respVal, configurable: true });
              xhr.getResponseHeader = (name) => {
                const lower = String(name || '').toLowerCase();
                const hit = finalHdrs.find((h) => h.name && h.name.toLowerCase() === lower);
                return hit ? hit.value : null;
              };
              xhr.getAllResponseHeaders = () => finalHdrs.map((h) => h.name + ': ' + h.value).join('\r\n');
              xhr.dispatchEvent(new Event('readystatechange'));
              xhr.dispatchEvent(new ProgressEvent('load'));
              xhr.dispatchEvent(new ProgressEvent('loadend'));
            } catch (e) {
              xhr.dispatchEvent(new ProgressEvent('error'));
              xhr.dispatchEvent(new ProgressEvent('loadend'));
            }
            return;
          }
          if (targetUrl !== fullUrl || (pre && Array.isArray(pre.requestHeaders))) {
            origXHROpen.call(xhr, info.method, targetUrl, true, info.user, info.password);
            for (const h of headersToUse) {
              if (h && h.name) { try { origXHRSetHeader.call(xhr, h.name, h.value || ''); } catch (e) {} }
            }
          }
          origXHRSend.call(xhr, body);
        }, () => {
          origXHRSend.call(xhr, body);
        });
      };

      window.__tuffWRDisable = () => {
        window.fetch = origFetch;
        XMLHttpRequest.prototype.open = origXHROpen;
        XMLHttpRequest.prototype.setRequestHeader = origXHRSetHeader;
        XMLHttpRequest.prototype.send = origXHRSend;
        window.__tuffWRInstalled = false;
      };
    })();
    """#
}

extension ExtensionWebRequestBlocking: WKScriptMessageHandlerWithReply {
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let body = message.body as? [String: Any],
              let phase = body["phase"] as? String else {
            replyHandler(["action": "allow", "needsResponseHook": false], nil)
            return
        }
        let tab = (message.webView as? TuffWebView)?.tab
        let webView = message.webView
        let isMainFrame = message.frameInfo.isMainFrame
        let frameOrigin = Self.originURL(from: message.frameInfo.securityOrigin)
        Task { @MainActor in
            switch phase {
            case "beforeRequest":
                let url = body["url"] as? String ?? ""
                let method = body["method"] as? String ?? "GET"
                let headers = body["headers"] as? [[String: Any]] ?? []
                let resourceType = body["resourceType"] as? String ?? "xmlhttprequest"
                let result = await self.resolvePageBeforeRequest(
                    urlString: url,
                    method: method,
                    headers: headers,
                    resourceType: resourceType,
                    tab: tab,
                    isMainFrame: isMainFrame,
                    frameOrigin: frameOrigin,
                    webView: webView
                )
                replyHandler(result, nil)
            case "executeProxy":
                let requestID = body["requestId"] as? String ?? ""
                let bodyBase64 = body["bodyBase64"] as? String
                let credentials = body["credentials"] as? String ?? "same-origin"
                let result = await self.executePageProxy(
                    requestID: requestID,
                    bodyBase64: bodyBase64,
                    credentials: credentials,
                    frameOrigin: frameOrigin,
                    webView: webView
                )
                replyHandler(result, nil)
            case "headersReceived":
                let requestID = body["requestId"] as? String ?? ""
                guard let ctx = self.pendingPageRequests[requestID],
                      ctx.webViewID == webView.map(ObjectIdentifier.init),
                      Self.originsEqual(ctx.frameOrigin, frameOrigin) else {
                    replyHandler(["action": "allow", "filterActive": false], nil)
                    return
                }
                let url = body["url"] as? String ?? ""
                let method = body["method"] as? String ?? "GET"
                let statusCode = (body["statusCode"] as? NSNumber)?.intValue ?? 200
                let statusLine = body["statusLine"] as? String ?? "HTTP/1.1 200 OK"
                let responseHeaders = body["responseHeaders"] as? [[String: Any]] ?? []
                let resourceType = body["resourceType"] as? String ?? "xmlhttprequest"
                let result = await self.resolvePageHeadersReceived(
                    requestID: requestID,
                    urlString: url,
                    method: method,
                    statusCode: statusCode,
                    statusLine: statusLine,
                    responseHeaders: responseHeaders,
                    resourceType: resourceType,
                    tab: tab,
                    isMainFrame: isMainFrame,
                    frameOrigin: frameOrigin
                )
                if result["filterActive"] as? Bool != true {
                    self.pendingPageRequests.removeValue(forKey: requestID)
                }
                replyHandler(result, nil)
            case "filterData":
                let requestID = body["requestId"] as? String ?? ""
                guard let ctx = self.pendingPageRequests.removeValue(forKey: requestID),
                      ctx.webViewID == webView.map(ObjectIdentifier.init),
                      Self.originsEqual(ctx.frameOrigin, frameOrigin) else {
                    replyHandler(["dataBase64": body["dataBase64"] as? String ?? ""], nil)
                    return
                }
                let b64 = body["dataBase64"] as? String ?? ""
                let data = Data(base64Encoded: b64) ?? Data()
                let filtered = await self.applyResponseFilter(requestID: requestID, data: data)
                replyHandler(["dataBase64": filtered.base64EncodedString()], nil)
            default:
                replyHandler(["action": "allow"], nil)
            }
        }
    }
}
