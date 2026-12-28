import AppKit
import WebKit

/// Extended CDP domains for `ExtensionDebugger`:
/// - `DOM`: document tree, `querySelector`/`All`, attributes, outerHTML, box model, focus, location, object resolution
/// - `CSS`: computed styles, inline styles, matched stylesheet rules, live style editing
/// - `Target`: open tab discovery (`getTargets`, `getTargetInfo`, `createTarget`, `closeTarget`, `activateTarget`, `setDiscoverTargets`)
/// - `Fetch`: per-session `fetch()` / `XMLHttpRequest` request pausing (`enable`, `disable`, `continueRequest`, `fulfillRequest`, `failRequest`)
/// - `Page`: full `getFrameTree` (with child iframes), `printToPDF`, `getNavigationHistory`, `navigateToHistoryEntry`, `stopLoading`, `setDocumentContent`
/// - `Network`: `getCookies`, `getAllCookies`, `setCookie`, `deleteCookies`, `clearBrowserCookies`, `setUserAgentOverride`
/// - `Emulation`: `setUserAgentOverride`, `setDeviceMetricsOverride`, `clearDeviceMetricsOverride`, `setEmulatedMedia`
/// - `Runtime`: `callFunctionOn`, `getProperties`, `releaseObject`, `releaseObjectGroup`
///
/// Zero page overhead unless an attached debugger session invokes these commands.
extension ExtensionDebugger {

    /// Handles extended CDP commands; returns `true` if handled.
    func executeExtendedCommand(
        method: String,
        params: [String: Any],
        session: Session,
        tab: Tab,
        webView: WKWebView,
        finish: @escaping (Any?) -> Void,
        fail: @escaping (Error) -> Void
    ) throws -> Bool {
        let done: () -> Void = { finish([String: Any]()) }

        switch method {
        // MARK: DOM
        case "DOM.getDocument":
            let depth = params["depth"] as? Int ?? 1
            let pierce = params["pierce"] as? Bool ?? false
            runDOMScript(webView, action: "getDocument", args: ["depth": depth, "pierce": pierce], finish: finish, fail: fail)
        case "DOM.querySelector":
            guard let nodeId = params["nodeId"] as? Int, let selector = params["selector"] as? String else {
                throw Failure.invalid("nodeId and selector are required")
            }
            runDOMScript(webView, action: "querySelector", args: ["nodeId": nodeId, "selector": selector], finish: finish, fail: fail)
        case "DOM.querySelectorAll":
            guard let nodeId = params["nodeId"] as? Int, let selector = params["selector"] as? String else {
                throw Failure.invalid("nodeId and selector are required")
            }
            runDOMScript(webView, action: "querySelectorAll", args: ["nodeId": nodeId, "selector": selector], finish: finish, fail: fail)
        case "DOM.describeNode":
            runDOMScript(webView, action: "describeNode", args: params, finish: finish, fail: fail)
        case "DOM.getOuterHTML":
            runDOMScript(webView, action: "getOuterHTML", args: params, finish: finish, fail: fail)
        case "DOM.setOuterHTML":
            guard let nodeId = params["nodeId"] as? Int, let html = params["outerHTML"] as? String else {
                throw Failure.invalid("nodeId and outerHTML are required")
            }
            runDOMScript(webView, action: "setOuterHTML", args: ["nodeId": nodeId, "outerHTML": html], finish: { _ in done() }, fail: fail)
        case "DOM.getAttributes":
            guard let nodeId = params["nodeId"] as? Int else { throw Failure.invalid("nodeId is required") }
            runDOMScript(webView, action: "getAttributes", args: ["nodeId": nodeId], finish: finish, fail: fail)
        case "DOM.setAttributeValue":
            guard let nodeId = params["nodeId"] as? Int, let name = params["name"] as? String, let value = params["value"] as? String else {
                throw Failure.invalid("nodeId, name, and value are required")
            }
            runDOMScript(webView, action: "setAttributeValue", args: ["nodeId": nodeId, "name": name, "value": value], finish: { _ in done() }, fail: fail)
        case "DOM.removeAttribute":
            guard let nodeId = params["nodeId"] as? Int, let name = params["name"] as? String else {
                throw Failure.invalid("nodeId and name are required")
            }
            runDOMScript(webView, action: "removeAttribute", args: ["nodeId": nodeId, "name": name], finish: { _ in done() }, fail: fail)
        case "DOM.removeNode":
            guard let nodeId = params["nodeId"] as? Int else { throw Failure.invalid("nodeId is required") }
            runDOMScript(webView, action: "removeNode", args: ["nodeId": nodeId], finish: { _ in done() }, fail: fail)
        case "DOM.getBoxModel":
            runDOMScript(webView, action: "getBoxModel", args: params, finish: finish, fail: fail)
        case "DOM.getContentQuads":
            runDOMScript(webView, action: "getContentQuads", args: params, finish: finish, fail: fail)
        case "DOM.scrollIntoViewIfNeeded":
            runDOMScript(webView, action: "scrollIntoViewIfNeeded", args: params, finish: { _ in done() }, fail: fail)
        case "DOM.focus":
            takeKeyboard(session, webView)
            runDOMScript(webView, action: "focus", args: params, finish: { _ in done() }, fail: fail)
        case "DOM.getNodeForLocation":
            guard let x = (params["x"] as? NSNumber)?.doubleValue, let y = (params["y"] as? NSNumber)?.doubleValue else {
                throw Failure.invalid("x and y are required")
            }
            runDOMScript(webView, action: "getNodeForLocation", args: ["x": x, "y": y], finish: finish, fail: fail)
        case "DOM.resolveNode":
            runDOMScript(webView, action: "resolveNode", args: params, finish: finish, fail: fail)
        case "DOM.setFileInputFiles":
            try setFileInputFiles(params, session: session, webView: webView, finish: finish, fail: fail)
        case "DOM.requestNode":
            guard let objectId = params["objectId"] as? String else { throw Failure.invalid("objectId is required") }
            runDOMScript(webView, action: "requestNode", args: ["objectId": objectId], finish: finish, fail: fail)

        // MARK: CSS
        case "CSS.enable", "CSS.disable":
            done()
        case "CSS.getComputedStyleForNode":
            guard let nodeId = params["nodeId"] as? Int else { throw Failure.invalid("nodeId is required") }
            runDOMScript(webView, action: "getComputedStyleForNode", args: ["nodeId": nodeId], finish: finish, fail: fail)
        case "CSS.getInlineStylesForNode":
            guard let nodeId = params["nodeId"] as? Int else { throw Failure.invalid("nodeId is required") }
            runDOMScript(webView, action: "getInlineStylesForNode", args: ["nodeId": nodeId], finish: finish, fail: fail)
        case "CSS.getMatchedStylesForNode":
            guard let nodeId = params["nodeId"] as? Int else { throw Failure.invalid("nodeId is required") }
            runDOMScript(webView, action: "getMatchedStylesForNode", args: ["nodeId": nodeId], finish: finish, fail: fail)
        case "CSS.createStyleSheet":
            runDOMScript(webView, action: "createStyleSheet", args: params, finish: finish, fail: fail)
        case "CSS.setStyleSheetText":
            guard let styleSheetId = params["styleSheetId"] as? String, let text = params["text"] as? String else {
                throw Failure.invalid("styleSheetId and text are required")
            }
            runDOMScript(webView, action: "setStyleSheetText", args: ["styleSheetId": styleSheetId, "text": text], finish: finish, fail: fail)
        case "CSS.setStyleTexts":
            let edits = params["edits"] as? [[String: Any]] ?? []
            runDOMScript(webView, action: "setStyleTexts", args: ["edits": edits], finish: finish, fail: fail)

        // MARK: Target
        case "Target.getTargets":
            finish(["targetInfos": targetInfos()])
        case "Target.getTargetInfo":
            let requested = params["targetId"] as? String ?? tab.id.uuidString
            guard let info = targetInfos().first(where: { ($0["targetId"] as? String) == requested }) else {
                throw Failure.server("No target with given id found")
            }
            finish(["targetInfo": info])
        case "Target.createTarget":
            guard let urlStr = params["url"] as? String else { throw Failure.invalid("url is required") }
            let url = URL(string: urlStr)
            let created = (tab.browser ?? BrowserState.shared).newTab(url: url, select: !(params["background"] as? Bool ?? false))
            finish(["targetId": created.id.uuidString])
        case "Target.closeTarget":
            guard let targetId = params["targetId"] as? String else { throw Failure.invalid("targetId is required") }
            if let found = Self.debuggableTabs.first(where: { $0.id.uuidString == targetId }) {
                found.browser?.close(found)
                finish(["success": true])
            } else {
                finish(["success": false])
            }
        case "Target.activateTarget":
            guard let targetId = params["targetId"] as? String,
                  let found = Self.debuggableTabs.first(where: { $0.id.uuidString == targetId }) else {
                throw Failure.server("No target with given id found")
            }
            found.browser?.select(found)
            done()
        case "Target.setDiscoverTargets":
            let discover = params["discover"] as? Bool ?? false
            session.discoverTargets = discover
            done()
            if discover {
                for info in targetInfos() {
                    sendEvent(session, "Target.targetCreated", ["targetInfo": info])
                }
            }

        // MARK: Fetch
        case "Fetch.enable":
            let patterns = params["patterns"] as? [[String: Any]] ?? [["urlPattern": "*"]]
            enableFetchInterception(session: session, webView: webView, patterns: patterns, finish: { done() }, fail: fail)
        case "Fetch.disable":
            disableFetchInterception(session: session, webView: webView, finish: { done() })
        case "Fetch.continueRequest":
            guard let requestId = params["requestId"] as? String else { throw Failure.invalid("requestId is required") }
            resolveFetchPause(webView: webView, requestId: requestId, decision: [
                "action": "continue",
                "url": params["url"] as Any,
                "method": params["method"] as Any,
                "postData": params["postData"] as Any,
                "headers": params["headers"] as Any,
            ], done: done)
        case "Fetch.fulfillRequest":
            guard let requestId = params["requestId"] as? String,
                  let responseCode = params["responseCode"] as? Int else {
                throw Failure.invalid("requestId and responseCode are required")
            }
            resolveFetchPause(webView: webView, requestId: requestId, decision: [
                "action": "fulfill",
                "responseCode": responseCode,
                "responsePhrase": params["responsePhrase"] as? String ?? HTTPURLResponse.localizedString(forStatusCode: responseCode),
                "responseHeaders": params["responseHeaders"] as? [[String: Any]] ?? [],
                "body": params["body"] as? String ?? "",
            ], done: done)
        case "Fetch.failRequest":
            guard let requestId = params["requestId"] as? String else { throw Failure.invalid("requestId is required") }
            resolveFetchPause(webView: webView, requestId: requestId, decision: [
                "action": "fail",
                "errorReason": params["errorReason"] as? String ?? "Failed",
            ], done: done)

        // MARK: Page additions
        case "Page.printToPDF":
            let config = WKPDFConfiguration()
            webView.createPDF(configuration: config) { result in
                switch result {
                case .success(let data): finish(["data": data.base64EncodedString()])
                case .failure(let error): fail(error)
                }
            }
        case "Page.stopLoading":
            webView.stopLoading()
            done()
        case "Page.setDocumentContent":
            guard let html = params["html"] as? String else { throw Failure.invalid("html is required") }
            webView.loadHTMLString(html, baseURL: webView.url)
            done()
        case "Page.getNavigationHistory":
            let list = webView.backForwardList
            var entries: [[String: Any]] = []
            let back = list.backList
            for (i, item) in back.enumerated() {
                entries.append(["id": i, "url": item.url.absoluteString, "userTypedURL": item.initialURL.absoluteString, "title": item.title ?? "", "transitionType": "link"])
            }
            let currentIndex = back.count
            if let cur = list.currentItem {
                entries.append(["id": currentIndex, "url": cur.url.absoluteString, "userTypedURL": cur.initialURL.absoluteString, "title": cur.title ?? "", "transitionType": "link"])
            }
            for (offset, item) in list.forwardList.enumerated() {
                let idx = currentIndex + 1 + offset
                entries.append(["id": idx, "url": item.url.absoluteString, "userTypedURL": item.initialURL.absoluteString, "title": item.title ?? "", "transitionType": "link"])
            }
            finish(["currentIndex": min(currentIndex, max(0, entries.count - 1)), "entries": entries])
        case "Page.navigateToHistoryEntry":
            guard let entryId = params["entryId"] as? Int else { throw Failure.invalid("entryId is required") }
            let list = webView.backForwardList
            let all = list.backList + (list.currentItem.map { [$0] } ?? []) + list.forwardList
            guard all.indices.contains(entryId) else { throw Failure.invalid("No entry with given id") }
            webView.go(to: all[entryId])
            done()

        // MARK: Network cookies & UA
        case "Network.getCookies", "Network.getAllCookies":
            let urls = (params["urls"] as? [String])?.compactMap(URL.init(string:))
            let filterURLs: [URL]? = method == "Network.getAllCookies" ? nil : (urls ?? (webView.url.map { [$0] }))
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                let filtered = cookies.filter { cookie in
                    guard let filterURLs, !filterURLs.isEmpty else { return true }
                    return filterURLs.contains { Self.cookieMatches(cookie, url: $0) }
                }
                finish(["cookies": filtered.map(Self.cdpCookie)])
            }
        case "Network.setCookie":
            guard let name = params["name"] as? String, let value = params["value"] as? String else {
                throw Failure.invalid("name and value are required")
            }
            let url = (params["url"] as? String).flatMap(URL.init(string:)) ?? webView.url
            let domain = (params["domain"] as? String) ?? url?.host ?? ""
            guard !domain.isEmpty else { throw Failure.invalid("url or domain is required") }
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: (params["path"] as? String) ?? "/",
            ]
            if let expires = (params["expires"] as? NSNumber)?.doubleValue, expires > 0 {
                props[.expires] = Date(timeIntervalSince1970: expires)
            }
            if params["secure"] as? Bool == true { props[.secure] = "TRUE" }
            if params["httpOnly"] as? Bool == true { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let sameSite = params["sameSite"] as? String {
                props[.sameSitePolicy] = HTTPCookieStringPolicy(rawValue: sameSite)
            }
            guard let cookie = HTTPCookie(properties: props) else {
                finish(["success": false])
                return true
            }
            webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) {
                finish(["success": true])
            }
        case "Network.deleteCookies":
            guard let name = params["name"] as? String else { throw Failure.invalid("name is required") }
            let url = (params["url"] as? String).flatMap(URL.init(string:))
            let domain = (params["domain"] as? String) ?? url?.host
            let path = params["path"] as? String
            let store = webView.configuration.websiteDataStore.httpCookieStore
            store.getAllCookies { cookies in
                let matches = cookies.filter { c in
                    guard c.name == name else { return false }
                    if let domain, !domain.isEmpty {
                        let cd = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
                        let td = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
                        if cd.lowercased() != td.lowercased() && !td.lowercased().hasSuffix("." + cd.lowercased()) { return false }
                    }
                    if let path, !path.isEmpty, c.path != path { return false }
                    return true
                }
                let group = DispatchGroup()
                for c in matches {
                    group.enter()
                    store.delete(c) { group.leave() }
                }
                group.notify(queue: .main) { done() }
            }
        case "Network.clearBrowserCookies":
            let store = webView.configuration.websiteDataStore.httpCookieStore
            store.getAllCookies { cookies in
                let group = DispatchGroup()
                for c in cookies {
                    group.enter()
                    store.delete(c) { group.leave() }
                }
                group.notify(queue: .main) { done() }
            }
        case "Network.setUserAgentOverride", "Emulation.setUserAgentOverride":
            guard let ua = params["userAgent"] as? String else { throw Failure.invalid("userAgent is required") }
            webView.customUserAgent = ua.isEmpty ? nil : ua
            done()

        // MARK: Emulation
        case "Emulation.setDeviceMetricsOverride":
            let width = (params["width"] as? NSNumber)?.doubleValue ?? 0
            let height = (params["height"] as? NSNumber)?.doubleValue ?? 0
            if width > 0, height > 0, let backing = session.backingWindow {
                backing.resize(to: NSSize(width: width, height: height))
                if webView.superview === backing.contentView {
                    webView.frame = NSRect(origin: .zero, size: NSSize(width: width, height: height))
                }
            }
            done()
        case "Emulation.clearDeviceMetricsOverride":
            done()
        case "Emulation.setEmulatedMedia":
            if let features = params["features"] as? [[String: Any]],
               let scheme = features.first(where: { ($0["name"] as? String) == "prefers-color-scheme" })?["value"] as? String {
                if scheme == "dark" { webView.appearance = NSAppearance(named: .darkAqua) }
                else if scheme == "light" { webView.appearance = NSAppearance(named: .aqua) }
                else { webView.appearance = nil }
            } else {
                webView.appearance = nil
            }
            done()

        // MARK: Runtime additions
        case "Runtime.callFunctionOn":
            guard let fnDecl = params["functionDeclaration"] as? String else {
                throw Failure.invalid("functionDeclaration is required")
            }
            runDOMScript(webView, action: "callFunctionOn", args: [
                "functionDeclaration": fnDecl,
                "objectId": params["objectId"] as Any,
                "arguments": params["arguments"] as? [[String: Any]] ?? [],
                "returnByValue": params["returnByValue"] as? Bool ?? false,
            ], finish: finish, fail: fail)
        case "Runtime.getProperties":
            guard let objectId = params["objectId"] as? String else { throw Failure.invalid("objectId is required") }
            runDOMScript(webView, action: "getProperties", args: [
                "objectId": objectId,
                "ownProperties": params["ownProperties"] as? Bool ?? true,
            ], finish: finish, fail: fail)
        case "Runtime.releaseObject":
            if let objectId = params["objectId"] as? String {
                runDOMScript(webView, action: "releaseObject", args: ["objectId": objectId], finish: { _ in done() }, fail: { _ in done() })
            } else {
                done()
            }
        case "Runtime.releaseObjectGroup":
            done()

        // MARK: Debugger (WebKit headless _WKInspector + WI.mainTarget.DebuggerAgent)
        case "Debugger.enable":
            enableJSDebugger(session: session, tab: tab, webView: webView, finish: finish, fail: fail)
        case "Debugger.disable":
            disableJSDebugger(session: session, webView: webView) { done() }
        case "Debugger.setBreakpointByUrl":
            guard let lineNumber = (params["lineNumber"] as? NSNumber)?.intValue else {
                throw Failure.invalid("lineNumber is required")
            }
            var args: [String: Any] = ["lineNumber": lineNumber]
            if let url = params["url"] as? String { args["url"] = url }
            if let urlRegex = params["urlRegex"] as? String { args["urlRegex"] = urlRegex }
            if let col = (params["columnNumber"] as? NSNumber)?.intValue { args["columnNumber"] = col }
            if let condition = params["condition"] as? String, !condition.isEmpty {
                args["options"] = ["condition": condition]
            }
            invokeJSDebugger(session: session, webView: webView, command: "setBreakpointByUrl", params: args, finish: finish, fail: fail)
        case "Debugger.setBreakpoint":
            guard let location = params["location"] as? [String: Any] else {
                throw Failure.invalid("location is required")
            }
            var args: [String: Any] = ["location": location]
            if let condition = params["condition"] as? String, !condition.isEmpty {
                args["options"] = ["condition": condition]
            }
            invokeJSDebugger(session: session, webView: webView, command: "setBreakpoint", params: args, finish: finish, fail: fail)
        case "Debugger.removeBreakpoint":
            guard let breakpointId = params["breakpointId"] as? String else {
                throw Failure.invalid("breakpointId is required")
            }
            invokeJSDebugger(session: session, webView: webView, command: "removeBreakpoint", params: ["breakpointId": breakpointId], finish: { _ in done() }, fail: fail)
        case "Debugger.setBreakpointsActive":
            let active = params["active"] as? Bool ?? true
            invokeJSDebugger(session: session, webView: webView, command: "setBreakpointsActive", params: ["active": active], finish: { _ in done() }, fail: fail)
        case "Debugger.pause":
            invokeJSDebugger(session: session, webView: webView, command: "pause", params: [:], finish: { _ in done() }, fail: fail)
        case "Debugger.resume":
            invokeJSDebugger(session: session, webView: webView, command: "resume", params: [:], finish: { _ in done() }, fail: fail)
        case "Debugger.stepOver":
            invokeJSDebugger(session: session, webView: webView, command: "stepOver", params: [:], finish: { _ in done() }, fail: fail)
        case "Debugger.stepInto":
            invokeJSDebugger(session: session, webView: webView, command: "stepInto", params: [:], finish: { _ in done() }, fail: fail)
        case "Debugger.stepOut":
            invokeJSDebugger(session: session, webView: webView, command: "stepOut", params: [:], finish: { _ in done() }, fail: fail)
        case "Debugger.continueToLocation":
            guard let location = params["location"] as? [String: Any] else {
                throw Failure.invalid("location is required")
            }
            invokeJSDebugger(session: session, webView: webView, command: "continueToLocation", params: ["location": location], finish: { _ in done() }, fail: fail)
        case "Debugger.getScriptSource":
            guard let scriptId = params["scriptId"] as? String else {
                throw Failure.invalid("scriptId is required")
            }
            invokeJSDebugger(session: session, webView: webView, command: "getScriptSource", params: ["scriptId": scriptId], finish: finish, fail: fail)
        case "Debugger.searchInContent":
            guard let scriptId = params["scriptId"] as? String, let query = params["query"] as? String else {
                throw Failure.invalid("scriptId and query are required")
            }
            var args: [String: Any] = ["scriptId": scriptId, "query": query]
            if let cs = params["caseSensitive"] as? Bool { args["caseSensitive"] = cs }
            if let rx = params["isRegex"] as? Bool { args["isRegex"] = rx }
            invokeJSDebugger(session: session, webView: webView, command: "searchInContent", params: args, finish: finish, fail: fail)
        case "Debugger.evaluateOnCallFrame":
            guard let callFrameId = params["callFrameId"] as? String, let expression = params["expression"] as? String else {
                throw Failure.invalid("callFrameId and expression are required")
            }
            var args: [String: Any] = ["callFrameId": callFrameId, "expression": expression]
            if let rbv = params["returnByValue"] as? Bool { args["returnByValue"] = rbv }
            if let gp = params["generatePreview"] as? Bool { args["generatePreview"] = gp }
            if let og = params["objectGroup"] as? String { args["objectGroup"] = og }
            invokeJSDebugger(session: session, webView: webView, command: "evaluateOnCallFrame", params: args, finish: finish, fail: fail)
        case "Debugger.setPauseOnExceptions":
            let state = (params["state"] as? String) ?? "none"
            let mapped: String
            switch state {
            case "all", "uncaught", "none": mapped = state
            default: throw Failure.invalid("state must be none, uncaught, or all")
            }
            invokeJSDebugger(session: session, webView: webView, command: "setPauseOnExceptions", params: ["state": mapped], finish: { _ in done() }, fail: fail)

        default:
            return false
        }
        return true
    }

    // MARK: Frame tree with child iframes

    func frameTree(for webView: WKWebView, finish: @escaping (Any?) -> Void) {
        let url = webView.url
        let mainFrame: [String: Any] = [
            "id": Self.mainFrameID, "loaderId": "", "url": url?.absoluteString ?? "", "domainAndRegistry": "",
            "securityOrigin": url.map(Self.originOf) ?? "", "mimeType": "text/html",
            "secureContextType": "Secure", "crossOriginIsolatedContextType": "NotIsolated", "gatedAPIFeatures": [String](),
        ]
        webView.frameTree { root in
            func describe(_ node: AnyObject) -> [String: Any]? {
                guard let info = node.value(forKey: "info") as? WKFrameInfo else { return nil }
                let children = (node.value(forKey: "childFrames") as? [AnyObject] ?? []).compactMap(describe)
                var frame = mainFrame
                if !info.isMainFrame {
                    let url = info.request.url
                    frame["id"] = Self.frameID(info)
                    frame["url"] = url?.absoluteString ?? "about:blank"
                    frame["securityOrigin"] = url.map(Self.originOf) ?? "null"
                }
                return children.isEmpty ? ["frame": frame] : ["frame": frame, "childFrames": children.map { child in
                    var child = child
                    if var inner = child["frame"] as? [String: Any], inner["parentId"] == nil {
                        inner["parentId"] = frame["id"]
                        child["frame"] = inner
                    }
                    return child
                }]
            }
            finish(["frameTree": root.flatMap(describe) ?? ["frame": mainFrame]])
        }
    }

    private static func originOf(_ url: URL) -> String {
        guard let scheme = url.scheme, let host = url.host else { return "null" }
        return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
    }

    // MARK: Target helpers

    /// The tabs of every window but Incognito's.
    static var debuggableTabs: [Tab] { BrowserState.normalWindows.flatMap(\.allTabs) }

    func targetInfos() -> [[String: Any]] {
        Self.debuggableTabs.map { tab in
            [
                "targetId": tab.id.uuidString,
                "type": "page",
                "title": tab.title,
                "url": tab.url?.absoluteString ?? "",
                "attached": isDebugging(tab),
                "canAccessOpener": false,
            ]
        }
    }

    // MARK: Cookie helpers

    private static func cookieMatches(_ cookie: HTTPCookie, url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let cd = cookie.domain.lowercased()
        let domainMatch: Bool
        if cd.hasPrefix(".") {
            let bare = String(cd.dropFirst())
            domainMatch = host == bare || host.hasSuffix(cd)
        } else {
            domainMatch = host == cd || host.hasSuffix("." + cd)
        }
        guard domainMatch else { return false }
        let path = url.path.isEmpty ? "/" : url.path
        guard path.hasPrefix(cookie.path) else { return false }
        if cookie.isSecure && url.scheme?.lowercased() != "https" { return false }
        return true
    }

    private static func cdpCookie(_ cookie: HTTPCookie) -> [String: Any] {
        var out: [String: Any] = [
            "name": cookie.name,
            "value": cookie.value,
            "domain": cookie.domain,
            "path": cookie.path,
            "expires": cookie.expiresDate?.timeIntervalSince1970 ?? -1,
            "size": cookie.name.utf8.count + cookie.value.utf8.count,
            "httpOnly": cookie.isHTTPOnly,
            "secure": cookie.isSecure,
            "session": cookie.isSessionOnly,
        ]
        if let sameSite = cookie.sameSitePolicy?.rawValue {
            out["sameSite"] = sameSite
        }
        return out
    }

    // MARK: Fetch interception

    private static let fetchMessageHandlerName = "tuffDebuggerFetch"

    private func enableFetchInterception(
        session: Session,
        webView: WKWebView,
        patterns: [[String: Any]],
        finish: @escaping () -> Void,
        fail: @escaping (Error) -> Void
    ) {
        let controller = webView.configuration.userContentController
        if session.fetchHandler == nil {
            let handler = FetchMessageHandler { [weak self, weak session] payload in
                guard let self, let session else { return }
                self.sendEvent(session, "Fetch.requestPaused", payload)
            }
            session.fetchHandler = handler
            controller.removeScriptMessageHandler(forName: Self.fetchMessageHandlerName)
            controller.add(handler, contentWorld: .page, name: Self.fetchMessageHandlerName)
        }
        let urlPatterns = patterns.map { ($0["urlPattern"] as? String) ?? "*" }
        webView.callAsyncJavaScript(
            Self.installFetchHookScript,
            arguments: ["patterns": urlPatterns],
            in: nil,
            in: .page
        ) { result in
            switch result {
            case .success: finish()
            case .failure(let error): fail(error)
            }
        }
    }

    func disableFetchInterception(session: Session, webView: WKWebView?, finish: (() -> Void)? = nil) {
        if let webView {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.fetchMessageHandlerName)
            webView.evaluateJavaScript("if (window.__tuffCDPFetchDisable) window.__tuffCDPFetchDisable();", in: nil, in: .page) { _ in
                finish?()
            }
        } else {
            finish?()
        }
        session.fetchHandler = nil
    }

    private func resolveFetchPause(webView: WKWebView, requestId: String, decision: [String: Any], done: @escaping () -> Void) {
        var clean: [String: Any] = ["requestId": requestId]
        for (k, v) in decision where !(v is NSNull) {
            clean[k] = v
        }
        webView.callAsyncJavaScript(
            "if (window.__tuffCDPFetchResolve) window.__tuffCDPFetchResolve(payload); return true;",
            arguments: ["payload": clean],
            in: nil,
            in: .page
        ) { _ in done() }
    }

    final class FetchMessageHandler: NSObject, WKScriptMessageHandler {
        private let onPause: ([String: Any]) -> Void
        init(onPause: @escaping ([String: Any]) -> Void) { self.onPause = onPause }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] {
                onPause(body)
            }
        }
    }

    // MARK: JS Debugger (WebKit headless _WKInspector + WI.mainTarget.DebuggerAgent)

    private static let jsDebuggerMessageHandlerName = "tuffJSDebuggerEvent"

    private func enableJSDebugger(
        session: Session,
        tab: Tab,
        webView: WKWebView,
        finish: @escaping (Any?) -> Void,
        fail: @escaping (Error) -> Void
    ) {
        ensureInspectorFrontend(session: session, webView: webView) { [weak self, weak session] result in
            guard let self, let session else { return }
            switch result {
            case .failure(let error):
                fail(error)
            case .success(let frontend):
                session.jsDebuggerEnabled = true
                session.jsDebuggerFrontend = frontend
                if session.jsDebuggerHandler == nil {
                    let handler = FetchMessageHandler { [weak self, weak session] payload in
                        guard let self, let session,
                              let method = payload["method"] as? String else { return }
                        let params = payload["params"] as? [String: Any] ?? [:]
                        self.sendEvent(session, method, params)
                    }
                    session.jsDebuggerHandler = handler
                    let controller = frontend.configuration.userContentController
                    controller.removeScriptMessageHandler(forName: Self.jsDebuggerMessageHandlerName)
                    controller.add(handler, contentWorld: .page, name: Self.jsDebuggerMessageHandlerName)
                }
                frontend.callAsyncJavaScript(Self.enableJSDebuggerScript, arguments: [:], in: nil, in: .page) { evalResult in
                    switch evalResult {
                    case .success:
                        finish(["debuggerId": tab.id.uuidString])
                    case .failure(let error):
                        fail(Failure.server(error.localizedDescription))
                    }
                }
            }
        }
    }

    func disableJSDebugger(session: Session, webView: WKWebView?, finish: (() -> Void)? = nil) {
        let frontend = session.jsDebuggerFrontend ?? webView.flatMap(ExtensionDevTools.inspectorFrontendWebView(for:))
        let openedByUs = session.jsDebuggerOpenedInspector
        let enabledExtras = session.jsDebuggerEnabledExtras
        session.jsDebuggerEnabled = false
        session.jsDebuggerOpenedInspector = false
        session.jsDebuggerEnabledExtras = false
        session.jsDebuggerFrontend = nil

        let cleanupInspector: () -> Void = {
            if let frontend {
                frontend.configuration.userContentController.removeScriptMessageHandler(forName: Self.jsDebuggerMessageHandlerName)
            }
            session.jsDebuggerHandler = nil
            if openedByUs, let webView {
                let inspectorSel = NSSelectorFromString("_inspector")
                if webView.responds(to: inspectorSel),
                   let inspector = webView.perform(inspectorSel)?.takeUnretainedValue() as? NSObject {
                    let visible = (inspector.value(forKey: "isVisible") as? Bool) ?? false
                    if !visible {
                        let closeSel = NSSelectorFromString("close")
                        if inspector.responds(to: closeSel) {
                            inspector.perform(closeSel)
                        } else {
                            let hideSel = NSSelectorFromString("hide")
                            if inspector.responds(to: hideSel) { inspector.perform(hideSel) }
                        }
                    }
                }
            }
            if enabledExtras, let webView {
                webView.configuration.preferences.setValue(AppSettings.shared.advanced.webInspector, forKey: "developerExtrasEnabled")
            }
            finish?()
        }

        if let frontend {
            frontend.callAsyncJavaScript(Self.disableJSDebuggerScript, arguments: [:], in: nil, in: .page) { _ in
                cleanupInspector()
            }
        } else {
            cleanupInspector()
        }
    }

    private func invokeJSDebugger(
        session: Session,
        webView: WKWebView,
        command: String,
        params: [String: Any],
        finish: @escaping (Any?) -> Void,
        fail: @escaping (Error) -> Void
    ) {
        let runOnFrontend: (WKWebView) -> Void = { frontend in
            frontend.callAsyncJavaScript(
                Self.invokeJSDebuggerScript,
                arguments: ["command": command, "params": params],
                in: nil,
                in: .page
            ) { result in
                switch result {
                case .success(let value):
                    if let dict = value as? [String: Any], let err = dict["__cdpError"] as? String {
                        fail(Failure.server(err))
                    } else {
                        finish(value)
                    }
                case .failure(let error):
                    fail(Failure.server(error.localizedDescription))
                }
            }
        }
        if let frontend = session.jsDebuggerFrontend {
            runOnFrontend(frontend)
            return
        }
        ensureInspectorFrontend(session: session, webView: webView) { [weak session] result in
            switch result {
            case .failure(let error):
                fail(error)
            case .success(let frontend):
                session?.jsDebuggerFrontend = frontend
                runOnFrontend(frontend)
            }
        }
    }

    private func ensureInspectorFrontend(
        session: Session,
        webView: WKWebView,
        completion: @escaping (Result<WKWebView, Error>) -> Void
    ) {
        let inspectorSel = NSSelectorFromString("_inspector")
        guard webView.responds(to: inspectorSel),
              let inspector = webView.perform(inspectorSel)?.takeUnretainedValue() as? NSObject else {
            completion(.failure(Failure.server("WebKit inspector is unavailable on this tab")))
            return
        }
        let isConnected = (inspector.value(forKey: "isConnected") as? Bool) ?? false
        if !isConnected {
            let prefs = webView.configuration.preferences
            let extrasEnabled = (prefs.value(forKey: "developerExtrasEnabled") as? Bool) ?? false
            if !extrasEnabled {
                prefs.setValue(true, forKey: "developerExtrasEnabled")
                session.jsDebuggerEnabledExtras = true
            }
            let connectSel = NSSelectorFromString("connect")
            guard inspector.responds(to: connectSel) else {
                completion(.failure(Failure.server("WebKit inspector cannot connect headlessly")))
                return
            }
            inspector.perform(connectSel)
            session.jsDebuggerOpenedInspector = true
        }
        pollInspectorReady(webView: webView, deadline: Date().addingTimeInterval(4), completion: completion)
    }

    private func pollInspectorReady(
        webView: WKWebView,
        deadline: Date,
        completion: @escaping (Result<WKWebView, Error>) -> Void
    ) {
        if let frontend = ExtensionDevTools.inspectorFrontendWebView(for: webView) {
            frontend.evaluateJavaScript("typeof WI !== 'undefined' && !!WI.mainTarget && !!WI.mainTarget.DebuggerAgent && !!WI.debuggerManager") { [weak self, weak webView] result, _ in
                if (result as? Bool) == true {
                    completion(.success(frontend))
                } else if Date() < deadline, let self, let webView {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                        self.pollInspectorReady(webView: webView, deadline: deadline, completion: completion)
                    }
                } else {
                    completion(.failure(Failure.server("Timed out waiting for WebKit JS debugger frontend")))
                }
            }
            return
        }
        if Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self, weak webView] in
                guard let self, let webView else {
                    completion(.failure(Failure.server("Inspected tab closed")))
                    return
                }
                self.pollInspectorReady(webView: webView, deadline: deadline, completion: completion)
            }
        } else {
            completion(.failure(Failure.server("WebKit inspector frontend did not appear")))
        }
    }

    private static let enableJSDebuggerScript = #"""
    const target = WI.mainTarget;
    if (!target || !target.DebuggerAgent || !WI.debuggerManager) {
      throw new Error('DebuggerAgent unavailable');
    }
    const post = (method, params) => {
      try {
        window.webkit.messageHandlers.tuffJSDebuggerEvent.postMessage({ method, params: params || {} });
      } catch (e) {}
    };
    const serializeScript = (s) => {
      if (!s) return null;
      const range = s.range || {};
      return {
        scriptId: String(s.id || s._id || ''),
        url: String(s.url || s.sourceURL || ''),
        startLine: Number(range.startLine) || 0,
        startColumn: Number(range.startColumn) || 0,
        endLine: Number(range.endLine) || 0,
        endColumn: Number(range.endColumn) || 0,
        executionContextId: 1,
        hash: '',
      };
    };
    const serializeCallFrame = (cf) => {
      const loc = cf.sourceCodeLocation || {};
      const sc = loc.sourceCode || {};
      const scriptId = String(sc.id || sc._id || '');
      const url = String(sc.url || sc.sourceURL || '');
      const scopeChain = (cf.scopeChain || []).map((scope) => ({
        type: String(scope.type || 'local'),
        object: {
          type: 'object',
          objectId: scope.object && scope.object.objectId ? String(scope.object.objectId) : undefined,
          description: scope.name || scope.type || 'Scope',
        },
        name: scope.name || undefined,
      }));
      return {
        callFrameId: String(cf.id || cf._id || ''),
        functionName: String(cf.functionName || ''),
        location: {
          scriptId,
          lineNumber: Number(loc.lineNumber) || 0,
          columnNumber: Number(loc.columnNumber) || 0,
        },
        url,
        scopeChain,
        this: cf.thisObject ? { type: String(cf.thisObject.type || 'object'), description: String(cf.thisObject.description || '') } : { type: 'undefined' },
      };
    };
    if (!window.__tuffJSDebuggerBridge) {
      const onPaused = () => {
        const data = WI.debuggerManager.dataForTarget ? WI.debuggerManager.dataForTarget(WI.mainTarget) : null;
        const frames = (data && data.callFrames) || WI.debuggerManager.callFrames || (WI.debuggerManager.activeCallFrame ? [WI.debuggerManager.activeCallFrame] : []);
        const reason = (data && data.pauseReason) || 'other';
        post('Debugger.paused', {
          callFrames: frames.map(serializeCallFrame),
          reason: String(reason),
          hitBreakpoints: [],
        });
      };
      const onResumed = () => { post('Debugger.resumed', {}); };
      const onScriptAdded = (event) => {
        const info = serializeScript(event && event.data && event.data.script);
        if (info && info.scriptId) post('Debugger.scriptParsed', info);
      };
      WI.debuggerManager.addEventListener(WI.DebuggerManager.Event.Paused, onPaused);
      WI.debuggerManager.addEventListener(WI.DebuggerManager.Event.Resumed, onResumed);
      WI.debuggerManager.addEventListener(WI.DebuggerManager.Event.ScriptAdded, onScriptAdded);
      window.__tuffJSDebuggerBridge = { onPaused, onResumed, onScriptAdded };
    }
    try { await target.DebuggerAgent.enable.invoke({}); } catch (e) {}
    try {
      const data = WI.debuggerManager.dataForTarget ? WI.debuggerManager.dataForTarget(target) : null;
      const existing = (data && data.scripts) || [];
      for (const s of existing) {
        const info = serializeScript(s);
        if (info && info.scriptId) post('Debugger.scriptParsed', info);
      }
    } catch (e) {}
    return true;
    """#

    private static let disableJSDebuggerScript = #"""
    if (window.__tuffJSDebuggerBridge && typeof WI !== 'undefined' && WI.debuggerManager) {
      const b = window.__tuffJSDebuggerBridge;
      try { WI.debuggerManager.removeEventListener(WI.DebuggerManager.Event.Paused, b.onPaused); } catch (e) {}
      try { WI.debuggerManager.removeEventListener(WI.DebuggerManager.Event.Resumed, b.onResumed); } catch (e) {}
      try { WI.debuggerManager.removeEventListener(WI.DebuggerManager.Event.ScriptAdded, b.onScriptAdded); } catch (e) {}
      delete window.__tuffJSDebuggerBridge;
    }
    if (typeof WI !== 'undefined' && WI.mainTarget && WI.mainTarget.DebuggerAgent) {
      try { await WI.mainTarget.DebuggerAgent.resume.invoke({}); } catch (e) {}
      try { await WI.mainTarget.DebuggerAgent.disable.invoke({}); } catch (e) {}
    }
    return true;
    """#

    private static let invokeJSDebuggerScript = #"""
    const agent = typeof WI !== 'undefined' && WI.mainTarget && WI.mainTarget.DebuggerAgent;
    if (!agent || !agent[command] || typeof agent[command].invoke !== 'function') {
      return { __cdpError: 'Debugger.' + command + ' is unavailable' };
    }
    try {
      const res = await agent[command].invoke(params || {});
      if (command === 'evaluateOnCallFrame' && res && res.wasThrown) {
        return {
          result: res.result || { type: 'object', subtype: 'error' },
          exceptionDetails: {
            exceptionId: 1,
            text: (res.result && res.result.description) || 'Uncaught exception',
            lineNumber: 0,
            columnNumber: 0,
            exception: res.result,
          },
        };
      }
      if (command === 'setBreakpointByUrl' && res) {
        return {
          breakpointId: res.breakpointId || '',
          locations: Array.isArray(res.locations) ? res.locations : [],
        };
      }
      return res || {};
    } catch (e) {
      return { __cdpError: String(e && e.message ? e.message : e) };
    }
    """#

    // MARK: DOM / CSS / Runtime script runner

    func runDOMScript(
        _ webView: WKWebView,
        action: String,
        args: [String: Any],
        finish: @escaping (Any?) -> Void,
        fail: @escaping (Error) -> Void
    ) {
        // A function goes into the script itself: made from a string in the page, its rules (CSP) could stop it.
        let function = action == "callFunctionOn" ? "const calledFunction = (\n\(args["functionDeclaration"] as? String ?? "")\n);\n" : ""
        run(
            function + Self.withPageObjects(Self.domHelperScript), arguments: ["action": action, "args": args], at: args, webView: webView
        ) { result in
            switch result {
            case .success(let value):
                if let dict = value as? [String: Any], let err = dict["__cdpError"] as? String {
                    fail(Failure.server(err))
                } else {
                    finish(value)
                }
            case .failure(let error):
                fail(error is Failure ? error : Failure.server(error.localizedDescription))
            }
        }
    }

    // MARK: Scripts

    private static let installFetchHookScript = #"""
    (() => {
      if (!window.__tuffCDPFetchOrig) {
        window.__tuffCDPFetchOrig = { fetch: window.fetch.bind(window), xhrOpen: XMLHttpRequest.prototype.open, xhrSend: XMLHttpRequest.prototype.send };
      }
      const pending = window.__tuffCDPFetchPending || (window.__tuffCDPFetchPending = new Map());
      let nextId = window.__tuffCDPFetchNextId || 1;
      const toRegex = (pat) => {
        const esc = String(pat || '*').replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*');
        return new RegExp('^' + esc + '$');
      };
      const matchers = (patterns || ['*']).map(toRegex);
      const matches = (url) => !matchers.length || matchers.some((r) => r.test(url));

      window.__tuffCDPFetchResolve = (payload) => {
        const entry = pending.get(payload.requestId);
        if (!entry) return;
        pending.delete(payload.requestId);
        entry(payload);
      };

      window.__tuffCDPFetchDisable = () => {
        if (window.__tuffCDPFetchOrig) {
          window.fetch = window.__tuffCDPFetchOrig.fetch;
          XMLHttpRequest.prototype.open = window.__tuffCDPFetchOrig.xhrOpen;
          XMLHttpRequest.prototype.send = window.__tuffCDPFetchOrig.xhrSend;
        }
        for (const [id, fn] of pending) { fn({ requestId: id, action: 'continue' }); }
        pending.clear();
      };

      const pauseRequest = (url, method, headers, postData, resourceType) => new Promise((resolve) => {
        const requestId = 'fetch-' + (nextId++);
        window.__tuffCDPFetchNextId = nextId;
        pending.set(requestId, resolve);
        try {
          window.webkit.messageHandlers.tuffDebuggerFetch.postMessage({
            requestId,
            request: { url, method, headers: headers || {}, postData: postData || undefined },
            frameId: 'main',
            resourceType,
          });
        } catch (e) {
          pending.delete(requestId);
          resolve({ action: 'continue' });
        }
      });

      window.fetch = async (input, init) => {
        const reqUrl = new URL(typeof input === 'string' ? input : (input && input.url) || '', location.href).href;
        const method = ((init && init.method) || (input && input.method) || 'GET').toUpperCase();
        if (!matches(reqUrl)) return window.__tuffCDPFetchOrig.fetch(input, init);
        const hdrs = {};
        if (init && init.headers) {
          new Headers(init.headers).forEach((v, k) => { hdrs[k] = v; });
        }
        const postData = init && typeof init.body === 'string' ? init.body : undefined;
        const decision = await pauseRequest(reqUrl, method, hdrs, postData, 'Fetch');
        if (decision.action === 'fail') {
          throw new TypeError('Failed to fetch (' + (decision.errorReason || 'Failed') + ')');
        }
        if (decision.action === 'fulfill') {
          const respHeaders = new Headers();
          for (const h of (decision.responseHeaders || [])) {
            if (h && h.name) respHeaders.append(h.name, String(h.value || ''));
          }
          const raw = decision.body ? atob(decision.body) : '';
          const bytes = new Uint8Array(raw.length);
          for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
          return new Response(bytes, { status: decision.responseCode || 200, statusText: decision.responsePhrase || 'OK', headers: respHeaders });
        }
        const nextUrl = decision.url || reqUrl;
        const nextInit = Object.assign({}, init || {});
        if (decision.method) nextInit.method = decision.method;
        if (decision.postData !== undefined) nextInit.body = decision.postData;
        if (Array.isArray(decision.headers)) {
          const nh = new Headers();
          for (const h of decision.headers) { if (h && h.name) nh.append(h.name, String(h.value || '')); }
          nextInit.headers = nh;
        }
        return window.__tuffCDPFetchOrig.fetch(nextUrl, nextInit);
      };

      return true;
    })();
    """#

    /// `script` with what it needs to give out handles to the page's nodes and objects. It needs `base` (`ScriptContext`).
    static func withPageObjects(_ script: String) -> String { pageObjectsScript + script }

    private static let pageObjectsScript = #"""
    const state = window.__tuffCDPDOM || (window.__tuffCDPDOM = {
      nextNodeId: base + 1,
      idToNode: new Map(),
      nodeToId: new WeakMap(),
      nextObjId: base + 1,
      idToObj: new Map(),
      styleSheets: new Map(),
      nextSheetId: 1,
    });

    const nodeIdFor = (node) => {
      if (!node) return 0;
      let id = state.nodeToId.get(node);
      if (!id) {
        id = state.nextNodeId++;
        state.nodeToId.set(node, id);
        state.idToNode.set(id, node);
      }
      return id;
    };

    const objIdFor = (obj) => {
      const id = 'obj-' + (state.nextObjId++);
      state.idToObj.set(id, obj);
      return id;
    };

    const remoteObject = (value) => {
      const type = typeof value;
      if (value === undefined) return { type };
      if (value === null) return { type, subtype: 'null', value };
      if (type === 'number' && !isFinite(value) || type === 'bigint') return { type, unserializableValue: String(value) + (type === 'bigint' ? 'n' : ''), description: String(value) };
      if (type === 'number') return { type, value, description: String(value) };
      if (type === 'string' || type === 'boolean') return { type, value };
      if (type === 'symbol') return { type, description: String(value) };
      const out = { type, objectId: objIdFor(value), className: '', description: '' };
      try { out.className = value.constructor ? value.constructor.name : 'Object'; } catch (e) {}
      out.description = out.className;
      if (type === 'function') return out;
      if (typeof value.nodeType === 'number' && typeof value.nodeName === 'string') {
        out.subtype = 'node';
        out.description = value.nodeName.toLowerCase();
      } else if (Array.isArray(value)) {
        out.subtype = 'array';
        out.description = `Array(${value.length})`;
      } else if (value instanceof Error) {
        out.subtype = 'error';
        out.description = value.stack ? `${value.name}: ${value.message}\n${value.stack}` : String(value);
        return out;
      }
      // Plain data comes along, as it always has here.
      const proto = Object.getPrototypeOf(value);
      if (out.subtype === 'array' || proto === null || proto === Object.prototype) {
        try { out.value = JSON.parse(JSON.stringify(value)); } catch (e) {}
      }
      return out;
    };

    """#

    private static let domHelperScript = #"""
    const resolveTargetNode = (a) => {
      if (typeof a.nodeId === 'number') return state.idToNode.get(a.nodeId);
      if (typeof a.backendNodeId === 'number') return state.idToNode.get(a.backendNodeId);
      if (typeof a.objectId === 'string') return state.idToObj.get(a.objectId);
      return null;
    };

    const serializeNode = (node, depth, pierce) => {
      const id = nodeIdFor(node);
      const out = {
        nodeId: id,
        backendNodeId: id,
        nodeType: node.nodeType,
        nodeName: node.nodeName,
        localName: node.localName || '',
        nodeValue: node.nodeValue || '',
        childNodeCount: node.childNodes ? node.childNodes.length : 0,
      };
      if (node.nodeType === 9) {
        out.documentURL = document.URL;
        out.baseURL = document.baseURI;
      }
      if (node.nodeType === 1 && node.attributes) {
        const attrs = [];
        for (const attr of node.attributes) attrs.push(attr.name, attr.value);
        out.attributes = attrs;
      }
      if (depth !== 0 && node.childNodes && node.childNodes.length) {
        const nextDepth = depth < 0 ? -1 : depth - 1;
        out.children = Array.from(node.childNodes).map((c) => serializeNode(c, nextDepth, pierce));
      }
      if (pierce && node.shadowRoot) {
        const nextDepth = depth < 0 ? -1 : Math.max(0, depth - 1);
        out.shadowRoots = [serializeNode(node.shadowRoot, nextDepth, pierce)];
      }
      return out;
    };

    const rectQuad = (r) => [r.left, r.top, r.right, r.top, r.right, r.bottom, r.left, r.bottom];

    const styleProperties = (style) => {
      const props = [];
      for (let i = 0; i < style.length; i++) {
        const name = style[i];
        props.push({
          name,
          value: style.getPropertyValue(name),
          important: style.getPropertyPriority(name) === 'important',
          text: name + ': ' + style.getPropertyValue(name) + (style.getPropertyPriority(name) ? ' !important' : '') + ';',
        });
      }
      return props;
    };

    switch (action) {
      case 'getDocument':
        return { root: serializeNode(document, args.depth ?? 1, !!args.pierce) };
      case 'querySelector': {
        const root = state.idToNode.get(args.nodeId);
        if (!root || typeof root.querySelector !== 'function') return { __cdpError: 'Could not find node with given id' };
        const found = root.querySelector(args.selector);
        return { nodeId: found ? nodeIdFor(found) : 0 };
      }
      case 'querySelectorAll': {
        const root = state.idToNode.get(args.nodeId);
        if (!root || typeof root.querySelectorAll !== 'function') return { __cdpError: 'Could not find node with given id' };
        return { nodeIds: Array.from(root.querySelectorAll(args.selector)).map(nodeIdFor) };
      }
      case 'describeNode': {
        const node = resolveTargetNode(args);
        if (!node) return { __cdpError: 'Could not find node with given id' };
        return { node: serializeNode(node, args.depth ?? 0, !!args.pierce) };
      }
      case 'getOuterHTML': {
        const node = resolveTargetNode(args) || document.documentElement;
        if (!node) return { __cdpError: 'Could not find node with given id' };
        const html = node.nodeType === 9 ? (document.documentElement ? document.documentElement.outerHTML : '') : (node.outerHTML ?? node.textContent ?? '');
        return { outerHTML: html };
      }
      case 'setOuterHTML': {
        const node = state.idToNode.get(args.nodeId);
        if (!node || node.nodeType !== 1) return { __cdpError: 'Could not find element with given id' };
        node.outerHTML = args.outerHTML;
        return {};
      }
      case 'getAttributes': {
        const node = state.idToNode.get(args.nodeId);
        if (!node || node.nodeType !== 1) return { __cdpError: 'Node is not an Element' };
        const attrs = [];
        for (const attr of node.attributes) attrs.push(attr.name, attr.value);
        return { attributes: attrs };
      }
      case 'setAttributeValue': {
        const node = state.idToNode.get(args.nodeId);
        if (!node || node.nodeType !== 1) return { __cdpError: 'Node is not an Element' };
        node.setAttribute(args.name, args.value);
        return {};
      }
      case 'removeAttribute': {
        const node = state.idToNode.get(args.nodeId);
        if (!node || node.nodeType !== 1) return { __cdpError: 'Node is not an Element' };
        node.removeAttribute(args.name);
        return {};
      }
      case 'removeNode': {
        const node = state.idToNode.get(args.nodeId);
        if (!node || !node.parentNode) return { __cdpError: 'Could not find node with given id' };
        node.parentNode.removeChild(node);
        return {};
      }
      case 'getBoxModel': {
        const node = resolveTargetNode(args);
        if (!node || typeof node.getBoundingClientRect !== 'function') return { __cdpError: 'Could not compute box model' };
        const r = node.getBoundingClientRect();
        const cs = getComputedStyle(node);
        const px = (s) => parseFloat(s) || 0;
        const bl = px(cs.borderLeftWidth), br = px(cs.borderRightWidth), bt = px(cs.borderTopWidth), bb = px(cs.borderBottomWidth);
        const pl = px(cs.paddingLeft), pr = px(cs.paddingRight), pt = px(cs.paddingTop), pb = px(cs.paddingBottom);
        const ml = px(cs.marginLeft), mr = px(cs.marginRight), mt = px(cs.marginTop), mb = px(cs.marginBottom);
        const border = rectQuad(r);
        const padding = rectQuad({ left: r.left + bl, top: r.top + bt, right: r.right - br, bottom: r.bottom - bb });
        const content = rectQuad({ left: r.left + bl + pl, top: r.top + bt + pt, right: r.right - br - pr, bottom: r.bottom - bb - pb });
        const margin = rectQuad({ left: r.left - ml, top: r.top - mt, right: r.right + mr, bottom: r.bottom + mb });
        return { model: { content, padding, border, margin, width: Math.round(r.width), height: Math.round(r.height) } };
      }
      case 'getContentQuads': {
        const node = resolveTargetNode(args);
        if (!node || typeof node.getClientRects !== 'function') return { __cdpError: 'Could not compute content quads' };
        return { quads: Array.from(node.getClientRects()).map(rectQuad) };
      }
      case 'scrollIntoViewIfNeeded': {
        const node = resolveTargetNode(args);
        if (!node || typeof node.scrollIntoView !== 'function') return { __cdpError: 'Could not find node with given id' };
        node.scrollIntoView({ block: 'center', inline: 'center' });
        return {};
      }
      case 'focus': {
        const node = resolveTargetNode(args);
        if (!node || typeof node.focus !== 'function') return { __cdpError: 'Element is not focusable' };
        node.focus();
        return {};
      }
      case 'getNodeForLocation': {
        const el = document.elementFromPoint(args.x, args.y);
        if (!el) return { __cdpError: 'No node found at given location' };
        const id = nodeIdFor(el);
        return { backendNodeId: id, frameId: 'main', nodeId: id };
      }
      case 'resolveNode': {
        const node = resolveTargetNode(args);
        if (!node) return { __cdpError: 'No node with given id found' };
        const oid = objIdFor(node);
        return { object: { type: 'object', subtype: 'node', className: node.constructor ? node.constructor.name : 'Node', description: node.nodeName.toLowerCase(), objectId: oid } };
      }
      case 'requestNode': {
        const obj = state.idToObj.get(args.objectId);
        if (!obj || typeof obj.nodeType !== 'number') return { __cdpError: 'Object is not a DOM node' };
        return { nodeId: nodeIdFor(obj) };
      }
      case 'getComputedStyleForNode': {
        const node = state.idToNode.get(args.nodeId);
        if (!node || node.nodeType !== 1) return { __cdpError: 'Node is not an Element' };
        const cs = getComputedStyle(node);
        const list = [];
        for (let i = 0; i < cs.length; i++) {
          const name = cs[i];
          list.push({ name, value: cs.getPropertyValue(name) });
        }
        return { computedStyle: list };
      }
      case 'getInlineStylesForNode': {
        const node = state.idToNode.get(args.nodeId);
        if (!node || node.nodeType !== 1) return { __cdpError: 'Node is not an Element' };
        return {
          inlineStyle: {
            cssProperties: styleProperties(node.style),
            shorthandEntries: [],
            cssText: node.style.cssText || '',
          },
        };
      }
      case 'getMatchedStylesForNode': {
        const node = state.idToNode.get(args.nodeId);
        if (!node || node.nodeType !== 1) return { __cdpError: 'Node is not an Element' };
        const matchedCSSRules = [];
        for (const sheet of document.styleSheets) {
          let rules;
          try { rules = sheet.cssRules; } catch (e) { continue; }
          for (const rule of rules) {
            if (rule.type === 1 && rule.selectorText) {
              try {
                if (node.matches(rule.selectorText)) {
                  matchedCSSRules.push({
                    rule: {
                      selectorList: { selectors: rule.selectorText.split(',').map((s) => ({ text: s.trim() })), text: rule.selectorText },
                      origin: 'regular',
                      style: { cssProperties: styleProperties(rule.style), shorthandEntries: [], cssText: rule.style.cssText || '' },
                    },
                    matchingSelectors: [0],
                  });
                }
              } catch (e) {}
            }
          }
        }
        return {
          inlineStyle: { cssProperties: styleProperties(node.style), shorthandEntries: [], cssText: node.style.cssText || '' },
          matchedCSSRules,
        };
      }
      case 'createStyleSheet': {
        const id = 'sheet-' + (state.nextSheetId++);
        const el = document.createElement('style');
        el.setAttribute('data-tuff-cdp-sheet', id);
        (document.head || document.documentElement).appendChild(el);
        state.styleSheets.set(id, el);
        return { styleSheetId: id };
      }
      case 'setStyleSheetText': {
        const el = state.styleSheets.get(args.styleSheetId);
        if (!el) return { __cdpError: 'StyleSheet not found' };
        el.textContent = args.text || '';
        return {};
      }
      case 'setStyleTexts': {
        const styles = [];
        for (const edit of (args.edits || [])) {
          const el = state.styleSheets.get(edit.styleSheetId);
          if (el) el.textContent = edit.text || '';
          styles.push({ cssProperties: [], shorthandEntries: [], cssText: edit.text || '' });
        }
        return { styles };
      }
      case 'callFunctionOn': {
        const target = args.objectId ? state.idToObj.get(args.objectId) : window;
        if (args.objectId && target === undefined) return { __cdpError: 'Could not find object with given id' };
        const callArgs = (args.arguments || []).map((a) => {
          if (a && typeof a.objectId === 'string') return state.idToObj.get(a.objectId);
          return a ? a.value : undefined;
        });
        const value = await calledFunction.apply(target, callArgs);
        if (args.returnByValue && value !== null && typeof value === 'object') return { result: { type: 'object', value: JSON.parse(JSON.stringify(value)) } };
        return { result: remoteObject(value) };
      }
      case 'getProperties': {
        const obj = state.idToObj.get(args.objectId);
        if (obj === undefined || obj === null) return { __cdpError: 'Could not find object with given id' };
        const names = args.ownProperties ? Object.getOwnPropertyNames(obj) : Object.keys(obj);
        const result = names.slice(0, 200).map((name) => {
          let val;
          try { val = obj[name]; } catch (e) { val = undefined; }
          const t = typeof val;
          const remote = val === null ? { type: 'object', subtype: 'null', value: null }
            : (t === 'string' || t === 'number' || t === 'boolean') ? { type: t, value: val }
            : t === 'undefined' ? { type: 'undefined' }
            : { type: t, description: String(val) };
          return { name, value: remote, enumerable: true, configurable: true, isOwn: Object.prototype.hasOwnProperty.call(obj, name) };
        });
        return { result };
      }
      case 'fileInput':
      case 'clearFiles':
      case 'pickFiles': {
        const node = resolveTargetNode(args);
        if (!node || node.localName !== 'input' || node.type !== 'file') return { __cdpError: 'Node is not a file input element' };
        if (action === 'fileInput') return { multiple: node.multiple || node.webkitdirectory, host: location.host };
        if (action === 'clearFiles') {
          node.value = '';
          for (const type of ['input', 'change']) node.dispatchEvent(new Event(type, { bubbles: true, composed: type === 'input' }));
          return {};
        }
        if (node.disabled) return { __cdpError: 'The file input is disabled' };
        // Done when the page has been told; the same file as before is no change.
        await new Promise((resolve) => {
          addEventListener('change', (e) => { if (e.composedPath()[0] === node) resolve(); }, { capture: true });
          node.addEventListener('change', resolve, { once: true });
          setTimeout(resolve, 1500);
          node.showPicker();
        });
        return {};
      }
      case 'releaseObject':
        state.idToObj.delete(args.objectId);
        return {};
      default:
        return { __cdpError: 'Unknown DOM action' };
    }
    """#
}
