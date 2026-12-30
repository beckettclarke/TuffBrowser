import AppKit
import WebKit

/// The parts of `ExtensionDebugger` that look into a page's frames, watch it and hand it files:
/// - script contexts: `Page.createIsolatedWorld`, `Runtime.evaluate`'s `contextId` and object handles, in any frame
/// - `DOM.setFileInputFiles`
/// - `Runtime.enable`: the page's console and uncaught errors
/// - `Page.captureScreenshot` with `captureBeyondViewport`
/// - Tuff's own `Tuff.waitForSettled`, `Tuff.startTrace` and `Tuff.stopTrace`, which Chrome answers as unknown methods
extension ExtensionDebugger {
    // MARK: Script contexts

    /// A world of one frame's scripts that the caller had made. The numbers of the nodes and objects found in it say
    /// which one they're from (`idSpan` numbers each), so later commands find their way back.
    struct ScriptContext {
        let id: Int
        /// WebKit's number for the frame.
        let frame: UInt64?
        let name: String
        /// Kept, or WebKit drops the world and everything in it.
        let world: WKContentWorld
    }

    /// The page's own world in its main frame.
    static let mainContextID = 1
    private static let idSpan = 10_000_000

    private static func contextID(in params: [String: Any]) -> Int? {
        for key in ["contextId", "executionContextId"] { if let id = params[key] as? Int { return id } }
        for key in ["nodeId", "backendNodeId"] { if let id = params[key] as? Int { return id / idSpan } }
        if let id = params["objectId"] as? String { return Int(id.split(separator: "-").dropFirst().first ?? "").map { $0 / idSpan } }
        return nil
    }

    private struct Place {
        var frame: WKFrameInfo?
        var world = WKContentWorld.page
        /// Where its nodes' numbers start.
        var base = 0
    }

    /// The frame and world the parameters name; the page itself if they name none.
    private func place(for params: [String: Any], webView: WKWebView, _ completion: @escaping (Result<Place, Error>) -> Void) {
        guard let id = Self.contextID(in: params), id > Self.mainContextID else { return completion(.success(Place())) }
        guard let session = session(for: webView), let context = session.contexts[id] else {
            return completion(.failure(Failure.server("Cannot find context with specified id")))
        }
        guard let number = context.frame else { return completion(.success(Place(world: context.world, base: id * Self.idSpan))) }
        webView.allFrames { frames in
            guard let frame = frames?.first(where: { $0.number == number }) else {
                return completion(.failure(Failure.server("Cannot find context with specified id")))
            }
            completion(.success(Place(frame: frame, world: context.world, base: id * Self.idSpan)))
        }
    }

    func createIsolatedWorld(_ params: [String: Any], session: Session, webView: WKWebView, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        let frameID = params["frameId"] as? String ?? Self.mainFrameID
        let make = { [weak self] (frame: UInt64?) in
            let name = params["worldName"] as? String ?? ""
            let context: ScriptContext
            if let same = session.contexts.values.first(where: { $0.frame == frame && $0.name == name }) {
                context = same
            } else {
                context = ScriptContext(id: session.nextContext, frame: frame, name: name, world: .world(name: "TuffDebugger \(session.extensionID) \(name)"))
                session.nextContext += 1
                session.contexts[context.id] = context
                if session.runtimeEvents { self?.announce(context.id, name: name, frameID: frameID, isDefault: false, session: session, webView: webView) }
            }
            finish(["executionContextId": context.id])
        }
        guard frameID != Self.mainFrameID else { return make(nil) }
        webView.allFrames { frames in
            guard let frame = frames?.first(where: { !$0.isMainFrame && Self.frameID($0) == frameID }), let number = frame.number else {
                return fail(Failure.server("No frame for given id found"))
            }
            // A page the extension may use can hold frames of sites it may not.
            if let context = ExtensionManager.shared.contexts[session.extensionID], let tab = session.tab {
                let url = frame.request.url
                let own = url?.scheme.map { ["about", "data", "blob"].contains($0.lowercased()) } ?? true
                guard own || Self.canAccess(url: url, tab: tab, context: context) else {
                    return fail(Failure("Cannot access contents of the frame. Extension manifest must request permission to access this host."))
                }
            }
            make(number)
        }
    }

    static func frameID(_ frame: WKFrameInfo) -> String {
        frame.isMainFrame ? mainFrameID : "frame-\(frame.number ?? 0)"
    }

    /// Runs `script` where the parameters say. It finds the state it keeps there under `base`.
    func run(
        _ script: String, arguments: [String: Any], at params: [String: Any], webView: WKWebView,
        _ completion: @escaping (Result<Any?, Error>) -> Void
    ) {
        place(for: params, webView: webView) { place in
            switch place {
            case .failure(let error): completion(.failure(error))
            case .success(let place):
                webView.callAsyncJavaScript(script, arguments: arguments.merging(["base": place.base]) { a, _ in a }, in: place.frame, in: place.world) { result in
                    switch result {
                    case .success(let value): completion(.success(value))
                    case .failure(let error): completion(.failure(error))
                    }
                }
            }
        }
    }

    /// A script that isn't an expression, as a page's own would run.
    func runPlainScript(_ source: String, at params: [String: Any], webView: WKWebView, _ completion: @escaping (Result<Any?, Error>) -> Void) {
        place(for: params, webView: webView) { place in
            switch place {
            case .failure(let error): completion(.failure(error))
            case .success(let place):
                webView.evaluateJavaScript(source, in: place.frame, in: place.world) { result in
                    switch result {
                    case .success(let value): completion(.success(value))
                    case .failure(let error): completion(.failure(error))
                    }
                }
            }
        }
    }

    // MARK: Files

    /// `DOM.setFileInputFiles`: the files go through WebKit's own file picking, unshown, so the page gets real ones of any size
    /// and the events it gets when a person picks them.
    func setFileInputFiles(_ params: [String: Any], session: Session, webView: WKWebView, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) throws {
        guard let paths = params["files"] as? [String] else { throw Failure.invalid("files: array expected") }
        guard let webView = webView as? TuffWebView, let tab = session.tab else { throw Failure.server("The tab isn’t loaded.") }
        if ExtensionManager.shared.records.first(where: { $0.id == session.extensionID })?.fileAccess == false { throw Failure.server("Not allowed") }
        let files = paths.map { URL(fileURLWithPath: $0).standardizedFileURL }
        for (path, file) in zip(paths, files) {
            guard path.hasPrefix("/"), FileManager.default.isReadableFile(atPath: file.path) else { throw Failure.server("File not found: \(path)") }
        }
        let target = params.filter { ["nodeId", "backendNodeId", "objectId"].contains($0.key) }
        guard !target.isEmpty else { throw Failure.invalid("Either nodeId, backendNodeId or objectId must be specified") }
        Task { @MainActor in
            do {
                let about = try await dom("fileInput", target, webView) as? [String: Any] ?? [:]
                if files.count > 1, about["multiple"] as? Bool != true { throw Failure.server("Non-multiple file input can only accept single file!") }
                if files.isEmpty {
                    _ = try await dom("clearFiles", target, webView)
                    return finish([String: Any]())
                }
                guard await mayUpload(files, to: about["host"] as? String ?? "", session: session, tab: tab) else {
                    throw Failure.server("The user didn’t allow the upload.")
                }
                guard webView.filesToPick == nil else { throw Failure.server("Another upload is on its way.") }
                let picked = TuffWebView.FilesToPick(files: files, frame: Self.contextID(in: target).flatMap { session.contexts[$0]?.frame })
                webView.filesToPick = picked
                defer { webView.filesToPick = nil }
                _ = try await dom("pickFiles", target, webView)
                guard picked.taken else { throw Failure.server("The page didn’t take the file.") }
                finish([String: Any]())
            } catch {
                fail(error)
            }
        }
    }

    @MainActor private func dom(_ action: String, _ args: [String: Any], _ webView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            runDOMScript(webView, action: action, args: args, finish: { continuation.resume(returning: $0) }, fail: { continuation.resume(throwing: $0) })
        }
    }

    @MainActor private func mayUpload(_ files: [URL], to host: String, session: Session, tab: Tab) async -> Bool {
        if let approve = session.approveUpload { return await approve(files, host) }
        let extensions = ExtensionManager.shared
        guard let record = extensions.records.first(where: { $0.id == session.extensionID }) else { return true }
        if record.uploadsWithoutAsking == true { return true }
        guard let browser = tab.browser else { return false }
        let answer = await PromptPresenter.ask(Prompt(
            browser: browser,
            icon: extensions.actions(for: tab).first { $0.id == record.id }?.icon, symbol: "doc.badge.arrow.up",
            title: files.count == 1 ? "Upload this file?" : "Upload \(files.count) files?",
            subtitle: "\(record.name) wants to give \(files.count == 1 ? "it" : "them") to \(host.isEmpty ? "this page" : host)",
            items: files.prefix(8).map { Prompt.Item(symbol: "doc", text: ($0.path as NSString).abbreviatingWithTildeInPath) },
            note: files.count > 8 ? "And \(files.count - 8) more." : nil,
            confirmTitle: "Upload", checkbox: "Don’t ask again for \(record.name)"
        ))
        guard answer.confirmed else { return false }
        if answer.checked { extensions.setUploadsWithoutAsking(true, id: record.id) }
        return true
    }

    // MARK: Console and errors

    /// `Runtime.enable`: from now on the page's console and uncaught errors are events. Pages carry nothing for this otherwise.
    func enableRuntime(_ session: Session, webView: WKWebView, done: @escaping () -> Void) {
        let isNew = !session.runtimeEvents
        session.runtimeEvents = true
        if isNew { announce(Self.mainContextID, name: "", frameID: Self.mainFrameID, isDefault: true, session: session, webView: webView) }
        watchConsole(session, webView: webView, done: done)
    }

    func watchConsole(_ session: Session, webView: WKWebView, done: @escaping () -> Void) {
        guard session.console == nil else { return done() }
        let watch = ConsoleWatch(webView: webView) { [weak self, weak session] payload in
            guard let self, let session else { return }
            self.consoleMessage(payload, session: session)
        }
        session.console = watch
        watch.start(done)
    }

    private func announce(_ id: Int, name: String, frameID: String, isDefault: Bool, session: Session, webView: WKWebView) {
        sendEvent(session, "Runtime.executionContextCreated", ["context": [
            "id": id, "origin": webView.url.map { "\($0.scheme ?? "")://\($0.host ?? "")" } ?? "", "name": name, "uniqueId": "\(session.tabID).\(id)",
            "auxData": ["isDefault": isDefault, "type": isDefault ? "default" : "isolated", "frameId": frameID],
        ]])
    }

    /// A new document: what was found in the last one is gone.
    func contextsCleared(_ session: Session, webView: WKWebView) {
        session.contexts.removeAll()
        guard session.runtimeEvents else { return }
        sendEvent(session, "Runtime.executionContextsCleared", [:])
        announce(Self.mainContextID, name: "", frameID: Self.mainFrameID, isDefault: true, session: session, webView: webView)
    }

    private func consoleMessage(_ payload: [String: Any], session: Session) {
        let level = payload["level"] as? String ?? "log", text = payload["text"] as? String ?? ""
        let url = payload["url"] as? String ?? "", line = payload["line"] as? Int ?? 0, column = payload["column"] as? Int ?? 0
        session.trace?.add(level == "uncaught" ? "error" : "console", text, detail: level == "uncaught" ? "\(url):\(line)" : level)
        guard session.runtimeEvents else { return }
        let now = Date().timeIntervalSince1970 * 1000
        if level == "uncaught" {
            sendEvent(session, "Runtime.exceptionThrown", ["timestamp": now, "exceptionDetails": [
                "exceptionId": 1, "text": "Uncaught", "lineNumber": max(0, line - 1), "columnNumber": max(0, column - 1), "url": url,
                "exception": ["type": "object", "subtype": "error", "className": text.split(separator: ":").first.map(String.init) ?? "Error", "description": text],
            ] as [String: Any]])
        } else {
            let args = (payload["args"] as? [Any] ?? []).map(Self.remoteObject)
            sendEvent(session, "Runtime.consoleAPICalled", [
                "type": level == "warn" ? "warning" : level, "args": args, "executionContextId": Self.mainContextID, "timestamp": now,
            ])
        }
    }

    // MARK: Pictures of the whole page

    /// `captureBeyondViewport`: WebKit only draws what's in the view, so the view is as tall as the page for a moment. Sections as tall as the
    /// window keep their height, and a picture of the page covers it meanwhile.
    @MainActor func captureBeyondViewport(_ params: [String: Any], session: Session, webView: WKWebView, scale: Double) async throws -> (NSImage, Double) {
        if let tab = session.tab, tab.pdf?.isReady == true {
            let configuration = WKSnapshotConfiguration()
            var scale = scale
            let hasClip = params["clip"] is [String: Any]
            if let clip = params["clip"] as? [String: Any] {
                let number = { (key: String) in (clip[key] as? NSNumber)?.doubleValue ?? 0 }
                configuration.rect = CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height"))
                if number("scale") > 0 { scale *= number("scale") }
            }
            let image: NSImage = try await withCheckedThrowingContinuation { continuation in
                tab.captureSnapshot(configuration: configuration, backingScale: scale, wholeContent: !hasClip) { image, error in
                    if let image { continuation.resume(returning: image) }
                    else { continuation.resume(throwing: error ?? Failure.server("Unable to capture screenshot")) }
                }
            }
            return (image, scale)
        }
        guard let webView = webView as? TuffWebView else { throw Failure.server("Unable to capture screenshot") }
        @MainActor func measure() async throws -> [Double] {
            let script = "const d = document.documentElement, b = document.body; return [scrollX, scrollY, Math.max(d.scrollWidth, b ? b.scrollWidth : 0), Math.max(d.scrollHeight, b ? b.scrollHeight : 0)];"
            let value = try await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient)
            guard let list = value as? [NSNumber], list.count == 4 else { throw Failure.server("Unable to capture screenshot") }
            return list.map(\.doubleValue)
        }
        let before = try await measure()
        let zoom = webView.pageZoom * webView.magnification
        var area = CGRect(x: 0, y: 0, width: before[2], height: before[3])
        var scale = scale
        if let clip = params["clip"] as? [String: Any] {
            let number = { (key: String) in (clip[key] as? NSNumber)?.doubleValue ?? 0 }
            area = CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height"))
            if number("scale") > 0 { scale *= number("scale") }
        }
        guard area.width >= 1, area.height >= 1 else { throw Failure.server("Unable to capture screenshot") }
        let size = webView.frame.size
        // Past this, only the part asked for.
        let tallest = 30_000.0
        area.size.height = min(area.height, tallest / zoom)
        let height = max(size.height, area.maxY * zoom <= tallest ? min(before[3] * zoom, tallest) : area.height * zoom)
        let width = max(size.width, area.maxX * zoom)
        let grows = height > size.height + 1 || width > size.width + 1
        let cover = grows ? await webView.cover() : nil
        if grows { webView.stretch(to: NSSize(width: min(width, 8_000), height: height)) }
        @MainActor func putBack() async {
            guard grows else { return }
            webView.endStretch(size)
            _ = try? await webView.callAsyncJavaScript("scrollTo({ left: x, top: y, behavior: 'instant' });", arguments: ["x": before[0], "y": before[1]], in: nil, contentWorld: .defaultClient)
            cover?.removeFromSuperview()
        }
        do {
            if area.minY * zoom + area.height * zoom > height {
                _ = try await webView.callAsyncJavaScript("scrollTo({ left: 0, top: y, behavior: 'instant' });", arguments: ["y": area.minY], in: nil, contentWorld: .defaultClient)
            }
            let now = try await measure()
            let configuration = WKSnapshotConfiguration()
            configuration.rect = CGRect(x: (area.minX - now[0]) * zoom, y: (area.minY - now[1]) * zoom, width: area.width * zoom, height: area.height * zoom)
            // A very long page is drawn smaller: as many pixels as it asks for wouldn't fit in memory.
            let most = (60_000_000 / (configuration.rect.width * configuration.rect.height)).squareRoot()
            let own = Double(webView.window?.backingScaleFactor ?? 2)
            if most < own { configuration.snapshotWidth = NSNumber(value: configuration.rect.width * most / own) }
            let image = try await webView.takeSnapshot(configuration: configuration)
            await putBack()
            return (image, most < own ? own * min(1, scale / most) : scale)
        } catch {
            await putBack()
            throw error
        }
    }

    // MARK: Settled

    /// `Tuff.waitForSettled`: answers once the page has stood still for `quiet` ms with no request open, or after `timeout` ms.
    /// `since` (a time from an event) leaves out requests from before it.
    @MainActor func waitForSettled(_ params: [String: Any], session: Session, webView: WKWebView) async throws -> [String: Any] {
        let start = ProcessInfo.processInfo.systemUptime
        let quiet = min(max((params["quiet"] as? NSNumber)?.doubleValue ?? 80, 10), 5_000)
        let deadline = start + min(max((params["timeout"] as? NSNumber)?.doubleValue ?? 5_000, 50), 60_000) / 1000
        let since = (params["since"] as? NSNumber)?.doubleValue ?? 0
        watchNetwork(session, webView: webView)
        var changes = 0
        var still = false
        while true {
            let left = max(0, (deadline - ProcessInfo.processInfo.systemUptime) * 1000)
            let value = try? await webView.callAsyncJavaScript(Self.stillScript, arguments: ["quiet": quiet, "cap": left], in: nil, contentWorld: .defaultClient)
            // Nil: the page went away meanwhile, for the next one.
            let result = value as? [String: Any]
            changes += result?["changes"] as? Int ?? (result == nil ? 1 : 0)
            still = result?["still"] as? Bool ?? false
            let viewerBusy = {
                guard let pdf = session.tab?.pdf else { return false }
                return pdf.phase == .downloading || (pdf.phase == .ready && pdf.image?.fullReady == false)
            }
            let hadRequests = session.network?.waitingFor(since: since).isEmpty == false || viewerBusy()
            while (session.network?.waitingFor(since: since).isEmpty == false || viewerBusy()), ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(nanoseconds: 8_000_000)
            }
            guard session.tab?.webView === webView else { throw Failure.server("The tab isn’t loaded.") }
            if still, !hadRequests || ProcessInfo.processInfo.systemUptime >= deadline { break }
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            if result == nil { try await Task.sleep(nanoseconds: 15_000_000) }
        }
        let open = session.network?.waitingFor(since: since) ?? []
        // One that takes this long is most likely a stream or a long poll: not waited for again for a while.
        session.network?.leaveOut(open)
        let took = ((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded()
        session.trace?.add("settled", still && open.isEmpty ? "The page settled" : "The page was still busy", took: took)
        return ["settled": still && open.isEmpty, "elapsed": took, "changes": changes, "still": still, "requests": open.map(\.url)]
    }

    private static let stillScript = """
    let last = performance.now(), changes = 0;
    const end = last + cap;
    // Inline styles change all the time in animations.
    const watch = new MutationObserver((list) => {
      for (const m of list) { if (m.type === 'attributes' && m.attributeName === 'style') continue; changes++; last = performance.now(); }
    });
    const options = { childList: true, subtree: true, characterData: true, attributes: true };
    watch.observe(document, options);
    for (const el of document.querySelectorAll('*')) { if (el.shadowRoot) watch.observe(el.shadowRoot, options); }
    try {
      for (;;) {
        const now = performance.now(), still = now - last;
        if (still >= quiet && document.readyState !== 'loading') return { still: true, changes };
        if (now >= end) return { still: false, changes };
        await new Promise((r) => setTimeout(r, Math.max(1, Math.min(quiet - still, end - now, 50))));
      }
    } finally { watch.disconnect(); }
    """

    /// Notes the tab's requests, whether or not the caller has asked for `Network` events.
    func watchNetwork(_ session: Session, webView: WKWebView) {
        guard session.network == nil else { return }
        let observer = NetworkObserver { [weak self, weak session] method, params in
            guard let self, let session else { return }
            session.trace?.network(method, params)
            if session.networkEvents { self.sendEvent(session, method, params) }
        }
        session.network = observer
        TabResourceLoadHub.setDebuggerObserver(observer, on: webView)
    }

    // MARK: Trace

    /// `Tuff.startTrace`: keeps a timeline of what is done to the page, its requests, changes, messages and errors, with a small picture after
    /// each action (`screenshots: false` leaves those out).
    func startTrace(_ params: [String: Any], session: Session, webView: WKWebView, done: @escaping () -> Void) {
        session.trace = DebuggerTrace(pictures: params["screenshots"] as? Bool ?? true)
        session.trace?.add("start", webView.url?.absoluteString ?? "")
        watchNetwork(session, webView: webView)
        watchConsole(session, webView: webView, done: done)
    }

    static let tracedMethods: Set<String> = [
        "Input.dispatchMouseEvent", "Input.dispatchKeyEvent", "Input.insertText", "Input.dispatchDragEvent", "Page.navigate", "Page.reload",
        "Page.handleJavaScriptDialog", "DOM.setFileInputFiles", "Runtime.evaluate",
    ]

    /// An action for the trace, and the picture after it.
    func traced(_ method: String, _ params: [String: Any], session: Session, webView: WKWebView, _ finish: @escaping (Any?) -> Void) -> (Any?) -> Void {
        guard let trace = session.trace, Self.tracedMethods.contains(method), params["type"] as? String != "mouseMoved" else { return finish }
        let start = trace.now
        return { [weak webView, weak tab = session.tab] value in
            finish(value)
            trace.add("action", method, detail: DebuggerTrace.describe(params), took: trace.now - start, at: start)
            guard trace.wantsPicture(after: method, params) else { return }
            let configuration = WKSnapshotConfiguration()
            configuration.snapshotWidth = 480
            let record: (NSImage?, (any Error)?) -> Void = { image, _ in
                guard let image, let data = ExtensionPageCapture.encode(image, scale: 1, jpeg: true, quality: 60) else { return }
                trace.addPicture(data)
            }
            if let tab {
                tab.captureSnapshot(configuration: configuration, completion: record)
            } else if let webView {
                webView.takeSnapshot(with: configuration, completionHandler: record)
            }
        }
    }
}

/// What happened in a tab, in order (`Tuff.startTrace`). Times are in ms from its start.
final class DebuggerTrace {
    private(set) var events: [[String: Any]] = []
    private var pictures = 0
    private let takesPictures: Bool
    private let start = ProcessInfo.processInfo.systemUptime
    private var requests: [String: (at: Double, name: String)] = [:]
    private var lastPicture = -Double.infinity

    init(pictures: Bool) { takesPictures = pictures }

    var now: Double { ((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded() }

    func add(_ kind: String, _ name: String, detail: String = "", took: Double? = nil, at: Double? = nil) {
        guard events.count < 10_000 else { return }
        var event: [String: Any] = ["at": at ?? now, "kind": kind, "name": String(name.prefix(500))]
        if !detail.isEmpty { event["detail"] = String(detail.prefix(300)) }
        if let took { event["ms"] = took }
        events.append(event)
    }

    func addPicture(_ data: Data) {
        events.append(["at": now, "kind": "picture", "name": "", "jpeg": data.base64EncodedString()])
    }

    func wantsPicture(after method: String, _ params: [String: Any]) -> Bool {
        guard takesPictures, pictures < 200, now - lastPicture > 100, method != "Runtime.evaluate",
              !["mousePressed", "keyDown", "rawKeyDown"].contains(params["type"] as? String ?? "") else { return false }
        pictures += 1
        lastPicture = now
        return true
    }

    func network(_ method: String, _ params: [String: Any]) {
        guard let id = params["requestId"] as? String else { return }
        switch method {
        case "Network.requestWillBeSent":
            let request = params["request"] as? [String: Any]
            requests[id] = (now, "\(request?["method"] as? String ?? "GET") \(request?["url"] as? String ?? "")")
        case "Network.loadingFinished", "Network.loadingFailed":
            guard let request = requests.removeValue(forKey: id) else { return }
            add("request", request.name, detail: params["errorText"] as? String ?? params["type"] as? String ?? "", took: now - request.at, at: request.at)
        default: break
        }
    }

    /// Requests still open are part of it too. In the order things started.
    func finished() -> [[String: Any]] {
        for request in requests.values { add("request", request.name, detail: "still open", took: now - request.at, at: request.at) }
        requests.removeAll()
        return events.sorted { ($0["at"] as? Double ?? 0) < ($1["at"] as? Double ?? 0) }
    }

    /// An action in a few words. What was typed isn't kept: it may be a password.
    static func describe(_ params: [String: Any]) -> String {
        var words: [String] = []
        if let type = params["type"] as? String { words.append(type) }
        if let x = params["x"] as? NSNumber, let y = params["y"] as? NSNumber { words.append("at \(x), \(y)") }
        if let key = params["key"] as? String, key.count > 1 { words.append(key) }
        if let text = params["text"] as? String { words.append("\(text.count) characters") }
        if let url = params["url"] as? String { words.append(url) }
        if let files = params["files"] as? [String] { words.append(files.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")) }
        if let expression = params["expression"] as? String { words.append(String(expression.trimmed.prefix(120))) }
        return words.joined(separator: " ")
    }
}

/// Hands on what a page writes to its console and its uncaught errors, while someone listens.
final class ConsoleWatch: NSObject, WKScriptMessageHandler {
    private static let name = "tuffDebuggerConsole"
    private weak var webView: WKWebView?
    private let hear: ([String: Any]) -> Void
    private let script = WKUserScript(source: ConsoleWatch.source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    init(webView: WKWebView, hear: @escaping ([String: Any]) -> Void) {
        self.webView = webView
        self.hear = hear
    }

    func start(_ done: @escaping () -> Void) {
        guard let webView else { return done() }
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.name, contentWorld: .page)
        controller.add(self, contentWorld: .page, name: Self.name)
        controller.addUserScript(script)
        webView.allFrames { frames in
            for frame in (frames ?? []).dropFirst() { webView.evaluateJavaScript(Self.source, in: frame, in: .page) }
            webView.evaluateJavaScript(Self.source, in: nil, in: .page) { _ in done() }
        }
    }

    func stop() {
        guard let webView else { return }
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.name, contentWorld: .page)
        let remove = NSSelectorFromString("_removeUserScript:")
        if controller.responds(to: remove) { controller.perform(remove, with: script) }
        webView.allFrames { frames in
            for frame in frames ?? [] { webView.evaluateJavaScript("window.__tuffConsoleOff && window.__tuffConsoleOff()", in: frame, in: .page) }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // Pop-ups share the page's scripts.
        guard message.webView === webView, let body = message.body as? [String: Any] else { return }
        hear(body)
    }

    static let source = #"""
    (() => {
      if (window.__tuffConsoleOff) return;
      const port = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffDebuggerConsole;
      if (!port) return;
      const plain = (v) => {
        if (v === null || typeof v === 'number' && isFinite(v) || typeof v === 'boolean') return v;
        if (typeof v === 'string') return v.slice(0, 4000);
        if (v instanceof Error) return `${v.name}: ${v.message}\n${v.stack || ''}`.slice(0, 4000);
        if (v && v.nodeType === 1) return `<${v.localName}${v.id ? '#' + v.id : ''}>`;
        if (typeof v === 'object') { try { return JSON.stringify(v).slice(0, 4000); } catch (e) {} }
        return String(v);
      };
      const send = (m) => { try { port.postMessage(m); } catch (e) {} };
      const own = {};
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const original = own[level] = console[level];
        console[level] = function (...args) {
          const list = args.slice(0, 20).map(plain);
          send({ level, args: list, text: list.join(' ').slice(0, 4000), url: location.href });
          return original.apply(this, args);
        };
      }
      const failed = (e) => send({ level: 'uncaught', text: e.error ? plain(e.error) : String(e.message), url: e.filename || location.href, line: e.lineno || 0, column: e.colno || 0 });
      const rejected = (e) => send({ level: 'uncaught', text: 'Unhandled rejection: ' + plain(e.reason), url: location.href });
      addEventListener('error', failed);
      addEventListener('unhandledrejection', rejected);
      Object.defineProperty(window, '__tuffConsoleOff', { configurable: true, value: () => {
        Object.assign(console, own);
        removeEventListener('error', failed);
        removeEventListener('unhandledrejection', rejected);
        delete window.__tuffConsoleOff;
      } });
    })();
    """#
}

extension WKFrameInfo {
    /// WebKit's own number for the frame, which stays the same as it goes from page to page.
    var number: UInt64? {
        guard responds(to: NSSelectorFromString("_handle")), let handle = value(forKey: "_handle") as? NSObject,
              handle.responds(to: NSSelectorFromString("frameID")) else { return nil }
        return (handle.value(forKey: "frameID") as? NSNumber)?.uint64Value
    }
}

extension TuffWebView {
    /// Files on their way into a page (`DOM.setFileInputFiles`), which the next file picker of that frame gets instead of the user being asked.
    final class FilesToPick {
        let files: [URL]
        let frame: UInt64?
        fileprivate(set) var taken = false
        init(files: [URL], frame: UInt64?) {
            self.files = files
            self.frame = frame
        }
    }

    func takeFilesToPick(for frame: WKFrameInfo) -> [URL]? {
        guard let waiting = filesToPick, !waiting.taken, waiting.frame == nil ? frame.isMainFrame : frame.number == waiting.frame else { return nil }
        waiting.taken = true
        return waiting.files
    }

    /// A picture of the page over it, while its view is another size. Nil where nobody sees the page.
    @MainActor func cover() async -> NSView? {
        guard let window, window.isVisible, window.alphaValue > 0, let superview, let image = try? await takeSnapshot(configuration: nil) else { return nil }
        let cover = NSImageView(frame: frame)
        cover.image = image
        cover.imageScaling = .scaleAxesIndependently
        superview.addSubview(cover, positioned: .above, relativeTo: self)
        return cover
    }

    func stretch(to size: NSSize) {
        pinViewportUnits(to: frame.size)
        isStretched = true
        setFrameSize(size)
    }

    func endStretch(_ size: NSSize) {
        isStretched = false
        setFrameSize(size)
    }

    /// What `100vh` is (private; WebKit otherwise takes the view's size). There's no taking it back, so from then on it follows the view (`setFrameSize`).
    func pinViewportUnits(to size: NSSize) {
        let selector = NSSelectorFromString("_setViewportSizeForCSSViewportUnits:")
        guard size.width > 0, size.height > 0, let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias Pin = @convention(c) (AnyObject, Selector, CGSize) -> Void
        unsafeBitCast(method_getImplementation(method), to: Pin.self)(self, selector, size)
        viewportUnitsPinned = true
    }
}
