import AppKit
import WebKit

/// `externally_connectable` and inter-extension messaging:
/// - Websites listed in an extension's `externally_connectable.matches` can message it with
///   `chrome.runtime.sendMessage(extensionID, message)` (`runtime.onMessageExternal`) and open
///   long-lived ports with `chrome.runtime.connect(extensionID, connectInfo)`
///   (`runtime.onConnectExternal`).
/// - Other installed extensions allowed by `externally_connectable.ids` (or any extension when
///   `externally_connectable` is omitted, matching Chrome) can likewise use
///   `chrome.runtime.sendMessage(otherId, ...)`, `chrome.runtime.connect(otherId, ...)`, and
///   `chrome.extension.sendRequest(otherId, ...)` (`extension.onRequestExternal`).
///
/// Tuff checks the sender itself, never what the page says: the frame's own URL has to be in that
/// extension's `matches`, and its origin has to be the frame's security origin. Private windows
/// don't reach extensions.
final class ExtensionExternalMessaging: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = ExtensionExternalMessaging()
    static let handlerName = "tuffExternal"
    static let event = "runtime.__externalMessage"
    static let connectEvent = "runtime.__externalConnect"
    static let portMessageEvent = "runtime.__externalPortMessage"
    static let portDisconnectEvent = "runtime.__externalPortDisconnect"
    static let clientPortMessageEvent = "runtime.__externalClientPortMessage"
    static let clientPortDisconnectEvent = "runtime.__externalClientPortDisconnect"

    private static let removeSelector = NSSelectorFromString("_removeUserScript:")
    static let noReceiver = "Could not establish connection. Receiving end does not exist."

    enum PortEndpoint {
        /// A page's port. The web view is held weakly: a port mustn't keep a closed tab alive
        /// (`pageGone` closes the port when its page goes).
        case page(PageRef)
        case extensionSender(String)
    }

    final class PageRef {
        weak var webView: WKWebView?
        let frame: WKFrameInfo
        init(webView: WKWebView, frame: WKFrameInfo) {
            self.webView = webView
            self.frame = frame
        }
    }

    struct ExternalPort {
        let portID: String
        let targetExtensionID: String
        let endpoint: PortEndpoint
    }

    /// extension id -> the manifest's `externally_connectable.matches`.
    private var matches: [String: [String]] = [:]
    /// extension id -> explicit allowed sender extension IDs (`nil` means manifest omitted
    /// `externally_connectable`, so Chrome's default applies: any extension may connect).
    private var allowedIDs: [String: Set<String>?] = [:]
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    private var script: WKUserScript?
    private var pending: [Int: (senderExtensionID: String?, targetExtensionID: String, reply: (Any?, String?) -> Void)] = [:]
    private var ports: [String: ExternalPort] = [:]
    private var nextID = 1

    // MARK: Tabs and extensions

    /// Gives a new tab's configuration the handler and, if any extension is connectable, the script.
    func attach(_ controller: WKUserContentController) {
        // Called again for every page built from the same extension configuration: once is enough.
        guard !controllers.contains(controller) else { return }
        controllers.add(controller)
        controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
        if let script { controller.addUserScript(script) }
    }

    func extensionLoaded(_ id: String, manifest: [String: Any]) {
        if let connectable = manifest["externally_connectable"] as? [String: Any] {
            let patterns = connectable["matches"] as? [String] ?? []
            let ids = connectable["ids"] as? [String] ?? []
            allowedIDs[id] = Set(ids)
            let changed = (matches[id] ?? []) != patterns
            matches[id] = patterns.isEmpty ? nil : patterns
            if changed { rebuildScript() }
        } else {
            // Chrome default when `externally_connectable` is omitted: all extensions allowed, no web pages.
            allowedIDs[id] = .some(nil)
            if matches.removeValue(forKey: id) != nil { rebuildScript() }
        }
    }

    func extensionUnloaded(_ id: String) {
        for (request, entry) in pending where entry.targetExtensionID == id || entry.senderExtensionID == id {
            complete(request, json: nil, error: Self.noReceiver)
        }
        let closing = ports.values.filter { port in
            if port.targetExtensionID == id { return true }
            if case .extensionSender(let sender) = port.endpoint, sender == id { return true }
            return false
        }
        for port in closing {
            ports.removeValue(forKey: port.portID)
            if port.targetExtensionID == id {
                notifyEndpointDisconnect(port)
            } else {
                ExtensionEventPush.shared.emit(Self.portDisconnectEvent, args: [port.portID], to: port.targetExtensionID)
            }
        }
        allowedIDs.removeValue(forKey: id)
        if matches.removeValue(forKey: id) != nil { rebuildScript() }
    }

    /// Whether `senderExtensionID` is allowed to send external messages/connections to `targetExtensionID`.
    func allowsExtension(senderID: String, targetID: String) -> Bool {
        guard senderID != targetID else { return false }
        guard let policy = allowedIDs[targetID] else { return false }
        guard let explicit = policy else { return true } // `externally_connectable` omitted -> all extensions
        return explicit.contains("*") || explicit.contains(senderID)
    }

    private func rebuildScript() {
        let old = script
        let include = Array(Set(matches.values.flatMap { $0 })).sorted()
        script = include.isEmpty ? nil : ExtensionContentScripts.makeScript(
            source: Self.pageScript, time: .atDocumentStart, mainFrameOnly: false, include: include, exclude: [], world: .page)
        for controller in controllers.allObjects {
            if let old, controller.responds(to: Self.removeSelector) { controller.perform(Self.removeSelector, with: old) }
            if let script { controller.addUserScript(script) }
        }
    }

    // MARK: Messages & ports from web pages

    @MainActor
    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        guard let body = message.body as? [String: Any] else { return (nil, Self.noReceiver) }
        let op = body["op"] as? String ?? "sendMessage"
        ExtensionManager.shared.trace("external \(op) from \(message.frameInfo.request.url?.absoluteString ?? "-") main=\(message.frameInfo.isMainFrame) \(String((body["json"] as? String ?? "").prefix(200)))")

        switch op {
        case "sendMessage":
            guard let id = body["id"] as? String,
                  let json = body["json"] as? String, json.utf8.count <= 16_000_000,
                  let (index, sender) = validatedPageSender(for: id, message: message),
                  let payload = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
            else { return (nil, Self.noReceiver) }
            return await dispatchMessage(payload: payload, sender: sender, targetID: id, senderExtensionID: nil, senderTabIndex: index)

        case "connect":
            guard let id = body["id"] as? String,
                  let portID = body["portId"] as? String, !portID.isEmpty,
                  let webView = message.webView,
                  let (index, sender) = validatedPageSender(for: id, message: message)
            else { return (nil, Self.noReceiver) }
            let name = body["name"] as? String ?? ""
            ports[portID] = ExternalPort(portID: portID, targetExtensionID: id, endpoint: .page(PageRef(webView: webView, frame: message.frameInfo)))
            ExtensionEventPush.shared.emitWhenListening(
                Self.connectEvent, args: [portID, name, sender], to: id,
                extra: index.map { ["senderTabIndex": $0] } ?? [:])
            return (["ok": true], nil)

        case "portMessage":
            guard let portID = body["portId"] as? String,
                  let json = body["json"] as? String, json.utf8.count <= 16_000_000,
                  let port = ports[portID],
                  case .page(let page) = port.endpoint, page.webView === message.webView,
                  let payload = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
            else { return (nil, "Attempting to use a disconnected port object") }
            ExtensionEventPush.shared.emit(Self.portMessageEvent, args: [portID, payload], to: port.targetExtensionID)
            return (["ok": true], nil)

        case "portDisconnect":
            guard let portID = body["portId"] as? String,
                  let port = ports[portID],
                  case .page(let page) = port.endpoint, page.webView === message.webView
            else { return (["ok": true], nil) }
            closeFromSender(port)
            return (["ok": true], nil)

        default:
            return (nil, Self.noReceiver)
        }
    }

    /// The sender of a page's message, if it may talk to the extension: a frame of a tab, or a site framed in
    /// that extension's own side panel (Claude's panel is claude.ai in an iframe and asks the extension from
    /// there). The panel has no tab, so then `tabIndex` is nil, as `sender.tab` is undefined in Chrome.
    private func validatedPageSender(for targetID: String, message: WKScriptMessage) -> (tabIndex: Int?, sender: [String: Any])? {
        guard let patterns = matches[targetID], ExtensionManager.shared.contexts[targetID] != nil else { return nil }
        let frame = message.frameInfo
        guard let url = frame.request.url, Self.sameOrigin(frame.securityOrigin, url),
              patterns.contains(where: { Self.matches($0, url) }) else { return nil }
        let all = BrowserState.shared.allTabs
        var index: Int?
        if let found = all.firstIndex(where: { $0.webView === message.webView }) {
            guard all[found].browser === BrowserState.shared, all[found].browser?.isPrivate == false else { return nil }
            index = found
        } else {
            guard let panel = SidePanelManager.shared.host, panel.extensionID == targetID,
                  panel.webView === message.webView else { return nil }
        }
        let origin = Self.origin(of: url)
        return (index, ["url": url.absoluteString, "origin": origin, "frameId": frame.isMainFrame ? 0 : 1])
    }

    private func dispatchMessage(
        payload: Any,
        sender: [String: Any],
        targetID: String,
        senderExtensionID: String?,
        senderTabIndex: Int?
    ) async -> (Any?, String?) {
        await withCheckedContinuation { continuation in
            let request = nextID
            nextID += 1
            pending[request] = (senderExtensionID, targetID, { response, error in
                continuation.resume(returning: (response, error))
            })
            var extra: [String: Any] = ["externalRequest": request]
            if let senderTabIndex { extra["senderTabIndex"] = senderTabIndex }
            ExtensionEventPush.shared.emitWhenListening(
                Self.event, args: [payload, sender], to: targetID, extra: extra)
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.complete(request, json: nil, error: "The message port closed before a response was received.")
            }
        }
    }

    // MARK: Inter-extension messages & ports

    func sendFromExtension(
        targetID: String,
        json: String,
        senderContext: WKWebExtensionContext,
        senderURL: String?,
        finish: @escaping (Any?) -> Void,
        fail: @escaping (Error) -> Void
    ) {
        let senderID = senderContext.uniqueIdentifier
        guard json.utf8.count <= 16_000_000,
              ExtensionManager.shared.contexts[targetID] != nil,
              allowsExtension(senderID: senderID, targetID: targetID),
              let payload = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) else {
            return fail(NSError(domain: "Tuff.External", code: 1, userInfo: [NSLocalizedDescriptionKey: Self.noReceiver]))
        }
        let sender = Self.extensionSenderDict(senderContext: senderContext, senderURL: senderURL)
        let request = nextID
        nextID += 1
        pending[request] = (senderID, targetID, { response, error in
            if let error {
                fail(NSError(domain: "Tuff.External", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
            } else {
                finish(response)
            }
        })
        ExtensionEventPush.shared.emitWhenListening(
            Self.event, args: [payload, sender], to: targetID, extra: ["externalRequest": request])
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            self?.complete(request, json: nil, error: "The message port closed before a response was received.")
        }
    }

    func connectFromExtension(
        targetID: String,
        portID: String,
        name: String,
        senderContext: WKWebExtensionContext,
        senderURL: String?
    ) throws {
        let senderID = senderContext.uniqueIdentifier
        guard !portID.isEmpty,
              ExtensionManager.shared.contexts[targetID] != nil,
              allowsExtension(senderID: senderID, targetID: targetID) else {
            throw NSError(domain: "Tuff.External", code: 1, userInfo: [NSLocalizedDescriptionKey: Self.noReceiver])
        }
        let sender = Self.extensionSenderDict(senderContext: senderContext, senderURL: senderURL)
        ports[portID] = ExternalPort(portID: portID, targetExtensionID: targetID, endpoint: .extensionSender(senderID))
        ExtensionEventPush.shared.emitWhenListening(
            Self.connectEvent, args: [portID, name, sender], to: targetID)
    }

    func clientPortMessage(portID: String, json: String, senderID: String) throws {
        guard json.utf8.count <= 16_000_000,
              let port = ports[portID],
              case .extensionSender(let owner) = port.endpoint, owner == senderID,
              let payload = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) else {
            throw NSError(domain: "Tuff.External", code: 2, userInfo: [NSLocalizedDescriptionKey: "Attempting to use a disconnected port object"])
        }
        ExtensionEventPush.shared.emit(Self.portMessageEvent, args: [portID, payload], to: port.targetExtensionID)
    }

    func clientPortDisconnect(portID: String, senderID: String) {
        guard let port = ports[portID],
              case .extensionSender(let owner) = port.endpoint, owner == senderID else { return }
        closeFromSender(port)
    }

    /// The sender's end closed: the extension hears `onDisconnect`, or, if it never got the
    /// connection (held until it listens), it never will.
    private func closeFromSender(_ port: ExternalPort) {
        ports.removeValue(forKey: port.portID)
        ExtensionEventPush.shared.dropHeld(extensionID: port.targetExtensionID) {
            $0.event == Self.connectEvent && ($0.args.first as? String) == port.portID
        }
        ExtensionEventPush.shared.emit(Self.portDisconnectEvent, args: [port.portID], to: port.targetExtensionID)
    }

    /// A tab's web view closed or moved to a new document: its pages' ports close, as Chrome
    /// closes them on unload, and a port whose web view has already gone goes too.
    func pageGone(_ webView: WKWebView) {
        let closing = ports.values.filter { port in
            guard case .page(let page) = port.endpoint else { return false }
            return page.webView == nil || page.webView === webView
        }
        closing.forEach(closeFromSender)
    }

    private static func extensionSenderDict(senderContext: WKWebExtensionContext, senderURL: String?) -> [String: Any] {
        let urlString = senderURL ?? senderContext.baseURL.absoluteString
        let origin = URL(string: urlString).map(Self.origin) ?? Self.origin(of: senderContext.baseURL)
        return [
            "id": senderContext.uniqueIdentifier,
            "url": urlString,
            "origin": origin,
        ]
    }

    // MARK: Replies and target -> sender port traffic

    /// The extension's `sendResponse` (or its listeners finished without one: `json` is nil).
    func reply(requestID: Int, json: String?, error: String?, extensionID: String) {
        guard pending[requestID]?.targetExtensionID == extensionID else { return }
        complete(requestID, json: json, error: error)
    }

    func targetPortMessage(portID: String, json: String, extensionID: String) {
        guard let port = ports[portID], port.targetExtensionID == extensionID else { return }
        switch port.endpoint {
        case .page(let page):
            guard let webView = page.webView else { closeFromSender(port); return }
            let frame = page.frame
            guard let idData = try? JSONSerialization.data(withJSONObject: [portID]),
                  let idJSON = String(data: idData, encoding: .utf8),
                  let msgData = try? JSONSerialization.data(withJSONObject: [json]),
                  let msgJSON = String(data: msgData, encoding: .utf8) else { return }
            let js = "if (window.__tuffExternalPortDispatch) window.__tuffExternalPortDispatch((\(idJSON))[0], 'message', (\(msgJSON))[0]); void 0;"
            webView.evaluateJavaScript(js, in: frame, in: .page) { _ in }

        case .extensionSender(let senderID):
            guard let payload = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) else { return }
            ExtensionEventPush.shared.emit(Self.clientPortMessageEvent, args: [portID, payload], to: senderID)
        }
    }

    func targetPortDisconnect(portID: String, extensionID: String) {
        guard let port = ports[portID], port.targetExtensionID == extensionID else { return }
        ports.removeValue(forKey: portID)
        notifyEndpointDisconnect(port)
    }

    private func notifyEndpointDisconnect(_ port: ExternalPort) {
        switch port.endpoint {
        case .page(let page):
            guard let webView = page.webView else { return }
            let frame = page.frame
            guard let idData = try? JSONSerialization.data(withJSONObject: [port.portID]),
                  let idJSON = String(data: idData, encoding: .utf8) else { return }
            let js = "if (window.__tuffExternalPortDispatch) window.__tuffExternalPortDispatch((\(idJSON))[0], 'disconnect', null); void 0;"
            webView.evaluateJavaScript(js, in: frame, in: .page) { _ in }

        case .extensionSender(let senderID):
            ExtensionEventPush.shared.emit(Self.clientPortDisconnectEvent, args: [port.portID], to: senderID)
        }
    }

    private func complete(_ request: Int, json: String?, error: String?) {
        guard let entry = pending.removeValue(forKey: request) else { return }
        // An answer (or the time-out) ends it: an extension that only starts listening later
        // mustn't get a message nobody waits for.
        ExtensionEventPush.shared.dropHeld(extensionID: entry.targetExtensionID) {
            ($0.extra["externalRequest"] as? Int) == request
        }
        ExtensionManager.shared.trace("external reply \(request) error=\(error ?? "-") \(String((json ?? "").prefix(300)))")
        if let error { entry.reply(nil, error) } else { entry.reply(json.map { ["json": $0] }, nil) }
    }

    // MARK: Testing helpers

    func openPortCount(for targetID: String) -> Int {
        ports.values.filter { $0.targetExtensionID == targetID }.count
    }

    func registerPortForTesting(portID: String, targetID: String, senderID: String) {
        ports[portID] = ExternalPort(portID: portID, targetExtensionID: targetID, endpoint: .extensionSender(senderID))
    }

    // MARK: Origins

    static func origin(of url: URL) -> String {
        let scheme = url.scheme ?? "", host = url.host ?? ""
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    private static func sameOrigin(_ origin: WKSecurityOrigin, _ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return false }
        let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : 0
        return origin.`protocol`.lowercased() == scheme && origin.host.lowercased() == host
            && (origin.port == 0 ? defaultPort : origin.port) == (url.port ?? defaultPort)
    }

    /// Chrome match patterns (`https://claude.ai/*`, `https://*.example.com/path*`).
    static func matches(_ pattern: String, _ url: URL) -> Bool {
        guard let parsed = try? WKWebExtension.MatchPattern(string: pattern) else { return false }
        return parsed.matches(url)
    }

    // MARK: Page script

    /// Chrome gives a connectable page `chrome.runtime.sendMessage(extensionId, message, options?, callback?)`
    /// and `chrome.runtime.connect(extensionId, connectInfo?)`. Both talk to `tuffExternal` and
    /// support bidirectional long-lived ports (`onConnectExternal`).
    private static let pageScript = #"""
    (function () {
      var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffExternal;
      if (!bridge || typeof bridge.postMessage !== 'function') return;
      var post = bridge.postMessage.bind(bridge);
      if (window.chrome && window.chrome.runtime && window.chrome.runtime.sendMessage) return;
      var runtime = {};
      var ports = new Map();
      var nextPort = 1;
      function fail(e) { return new Error(String((e && e.message) || e)); }
      function makeEvent() {
        var list = [];
        return {
          addListener: function (fn) { if (typeof fn === 'function' && list.indexOf(fn) < 0) list.push(fn); },
          removeListener: function (fn) { var i = list.indexOf(fn); if (i >= 0) list.splice(i, 1); },
          hasListener: function (fn) { return list.indexOf(fn) >= 0; },
          hasListeners: function () { return list.length > 0; },
          _fire: function () {
            var args = Array.prototype.slice.call(arguments);
            var copy = list.slice();
            for (var i = 0; i < copy.length; i++) { try { copy[i].apply(null, args); } catch (e) {} }
          }
        };
      }
      function fireDisconnect(port, errorMessage) {
        if (port._disconnected) return;
        port._disconnected = true;
        ports.delete(port._id);
        if (errorMessage) {
          Object.defineProperty(runtime, 'lastError', { configurable: true, get: function () { return { message: errorMessage }; } });
        }
        try { port.onDisconnect._fire(port); } finally { if (errorMessage) delete runtime.lastError; }
      }
      try {
        Object.defineProperty(window, '__tuffExternalPortDispatch', {
          configurable: true,
          enumerable: false,
          writable: false,
          value: function (portId, op, rawJson) {
            var port = ports.get(portId);
            if (!port) return;
            if (op === 'message') {
              var payload;
              try { payload = typeof rawJson === 'string' ? JSON.parse(rawJson) : undefined; } catch (e) { payload = undefined; }
              if (!port._disconnected) port.onMessage._fire(payload, port);
            } else if (op === 'disconnect') {
              fireDisconnect(port, null);
            }
          }
        });
      } catch (e) {}
      function sendMessage() {
        var args = Array.prototype.slice.call(arguments);
        var callback = typeof args[args.length - 1] === 'function' ? args.pop() : null;
        if (typeof args[0] !== 'string' || args.length < 2 || args.length > 3) {
          throw new TypeError('Error in invocation of runtime.sendMessage(optional string extensionId, any message, optional object options, optional function callback)');
        }
        var json;
        try { json = JSON.stringify(args[1]); } catch (e) {
          throw new TypeError('Error in invocation of runtime.sendMessage(): Could not serialize message.');
        }
        var promise = new Promise(function (resolve, reject) {
          post({ op: 'sendMessage', id: args[0], json: json === undefined ? 'null' : json }).then(function (reply) {
            var value;
            try { value = reply && typeof reply.json === 'string' ? JSON.parse(reply.json) : undefined; } catch (e) { return reject(fail(e)); }
            resolve(value);
          }, function (error) { reject(fail(error)); });
        });
        if (!callback) return promise;
        promise.then(function (response) { callback(response); }, function (error) {
          Object.defineProperty(runtime, 'lastError', { configurable: true, get: function () { return { message: error.message }; } });
          try { callback(); } finally { delete runtime.lastError; }
        });
      }
      function connect(id, info) {
        var targetId = typeof id === 'string' ? id : '';
        var name = info && typeof info.name === 'string' ? info.name : (id && typeof id === 'object' && typeof id.name === 'string' ? id.name : '');
        var portId = 'extp-' + (nextPort++) + '-' + Math.random().toString(36).slice(2);
        var onMessage = makeEvent();
        var onDisconnect = makeEvent();
        var port = {
          name: name,
          sender: undefined,
          onMessage: onMessage,
          onDisconnect: onDisconnect,
          _id: portId,
          _disconnected: false,
          postMessage: function (msg) {
            if (port._disconnected) throw new Error('Attempting to use a disconnected port object');
            var json;
            try { json = JSON.stringify(msg); } catch (e) { throw new TypeError('Could not serialize message.'); }
            post({ op: 'portMessage', portId: portId, json: json === undefined ? 'null' : json }).catch(function () {});
          },
          disconnect: function () {
            if (port._disconnected) return;
            port._disconnected = true;
            ports.delete(portId);
            post({ op: 'portDisconnect', portId: portId }).catch(function () {});
          }
        };
        if (!targetId) {
          setTimeout(function () { fireDisconnect(port, 'Could not establish connection. Receiving end does not exist.'); }, 0);
          return port;
        }
        ports.set(portId, port);
        post({ op: 'connect', id: targetId, portId: portId, name: name }).catch(function (error) {
          fireDisconnect(port, String((error && error.message) || 'Could not establish connection. Receiving end does not exist.'));
        });
        return port;
      }
      runtime.sendMessage = sendMessage;
      runtime.connect = connect;
      try {
        if (!window.chrome) Object.defineProperty(window, 'chrome', { value: {}, configurable: true, writable: true, enumerable: true });
        Object.defineProperty(window.chrome, 'runtime', { value: runtime, configurable: true, writable: true, enumerable: true });
      } catch (e) {}
    })();
    """#
}
