import AppKit
import UniformTypeIdentifiers
import WebKit

/// Native `chrome.downloads` for extensions, backed by the same items as page downloads.
final class ExtensionDownloads {
    static let shared = ExtensionDownloads()

    private var initiators: [Int: DownloadInitiator] = [:]
    private var previous: [ObjectIdentifier: Snapshot] = [:]
    private var activeDragSource: DownloadDragSource?

    private final class FilenameDetermination {
        var remaining: Set<String>
        var filename: String?
        var conflictAction: DownloadConflictAction?
        let completion: (String?, DownloadConflictAction?) -> Void
        var finished = false

        init(listeners: Set<String>, completion: @escaping (String?, DownloadConflictAction?) -> Void) {
            self.remaining = listeners
            self.completion = completion
        }

        func complete() {
            guard !finished else { return }
            finished = true
            completion(filename, conflictAction)
        }
    }

    private var pendingFilenames: [Int: FilenameDetermination] = [:]
    private var nextFilenameRequestID = 1

    /// Asks listening extensions (`downloads.onDeterminingFilename`) for an optional filename and
    /// conflict action override before deciding where a download lands.
    func determineFilename(
        for item: DownloadItem, suggestedFilename: String, mimeType: String?,
        completion: @escaping (String?, DownloadConflictAction?) -> Void
    ) {
        let listeners = ExtensionEventPush.shared.listeners(for: "downloads.onDeterminingFilename")
        guard !listeners.isEmpty else { completion(nil, nil); return }
        let requestID = nextFilenameRequestID
        nextFilenameRequestID += 1
        let state = FilenameDetermination(listeners: listeners, completion: completion)
        pendingFilenames[requestID] = state

        var dict = Self.chromeItem(item)
        dict["filename"] = suggestedFilename
        if let mimeType, !mimeType.isEmpty { dict["mime"] = mimeType }
        for extID in listeners {
            ExtensionEventPush.shared.emit(
                "downloads.onDeterminingFilename",
                args: [dict],
                extra: ["filenameRequest": requestID],
                to: extID
            )
        }

        // Never stall a download forever if an extension fails to call suggest().
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, let pending = self.pendingFilenames.removeValue(forKey: requestID) else { return }
            pending.complete()
        }
    }

    /// Answer from one extension's `downloads.onDeterminingFilename` listener.
    func suggestFilename(requestID: Int, extensionID: String, filename: String?, conflictAction: String?) {
        guard let state = pendingFilenames[requestID] else { return }
        if let filename, !filename.isEmpty, Self.isValidFilename(filename) {
            state.filename = filename
        }
        if let conflictAction, let action = DownloadConflictAction(rawValue: conflictAction) {
            state.conflictAction = action
        }
        state.remaining.remove(extensionID)
        if state.remaining.isEmpty {
            pendingFilenames.removeValue(forKey: requestID)
            state.complete()
        }
    }

    private struct Snapshot: Equatable {
        var state: String
        var filename: String
        var paused: Bool
        var totalBytes: Int64
        var url: String
        var error: String?
        var exists: Bool

        init(_ item: DownloadItem) {
            state = ExtensionDownloads.chromeState(item)
            filename = item.destination?.path ?? ""
            paused = item.isPaused
            totalBytes = item.totalBytes
            url = item.url?.absoluteString ?? ""
            if case .failed(let reason) = item.state, !item.isPaused && !item.isQueued { error = reason }
            exists = item.destination.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        }
    }

    func observed(_ item: DownloadItem) {
        guard item.chromeID != nil, !item.isPrivate else { return }
        previous[ObjectIdentifier(item)] = Snapshot(item)
    }

    func created(_ item: DownloadItem) {
        guard item.chromeID != nil, !item.isPrivate else { return }
        observed(item)
        ExtensionEventPush.shared.emit("downloads.onCreated", args: [Self.chromeItem(item)])
    }

    func changed(_ item: DownloadItem) {
        guard item.chromeID != nil, !item.isPrivate else { return }
        let key = ObjectIdentifier(item)
        let now = Snapshot(item)
        if let id = item.chromeID, let old = previous[key] {
            var delta: [String: Any] = ["id": id]
            func change(_ name: String, _ old: Any?, _ now: Any?) {
                guard let now else { return }
                delta[name] = ["current": now, "previous": old ?? NSNull()]
            }
            if old.state != now.state { change("state", old.state, now.state) }
            if old.filename != now.filename { change("filename", old.filename, now.filename) }
            if old.paused != now.paused { change("paused", old.paused, now.paused) }
            if old.totalBytes != now.totalBytes { change("totalBytes", old.totalBytes, now.totalBytes) }
            if old.url != now.url { change("url", old.url, now.url) }
            if old.error != now.error { change("error", old.error, now.error) }
            if old.exists != now.exists { change("exists", old.exists, now.exists) }
            if delta.count > 1 { ExtensionEventPush.shared.emit("downloads.onChanged", args: [delta]) }
        } else if item.chromeID != nil {
            previous[key] = now
            return
        }
        previous[key] = now
    }

    func erased(_ item: DownloadItem) {
        previous.removeValue(forKey: ObjectIdentifier(item))
        if let id = item.chromeID { ExtensionEventPush.shared.emit("downloads.onErased", args: [id]) }
    }

    private var manager: DownloadManager { .shared }

    private func error(_ message: String) -> Error {
        NSError(domain: "Tuff.Downloads", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func item(id: Int) -> DownloadItem? {
        manager.items.first { $0.chromeID == id }
    }

    // MARK: Methods

    /// `context` is the extension asking: a `blob:` URL it made is only reachable from its own pages.
    func download(
        options: [String: Any], context: WKWebExtensionContext? = nil,
        finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void
    ) {
        guard let urlString = options["url"] as? String, let url = URL(string: urlString) else {
            fail(error("url is required."))
            return
        }
        let requested = options["filename"] as? String
        if let requested, !Self.isValidFilename(requested) {
            fail(error("filename must be a safe relative path."))
            return
        }
        let conflict = options["conflictAction"] as? String ?? "uniquify"
        guard let conflictAction = DownloadConflictAction(rawValue: conflict) else {
            fail(error("Unknown conflictAction '\(conflict)'."))
            return
        }
        let request: URLRequest
        do {
            request = try Self.request(url: url, options: options)
        } catch {
            fail(error)
            return
        }
        let id = manager.reserveChromeID()
        let store = BrowserState.shared.currentProfile.dataStore
        let item = DownloadItem(filename: requested.map { ($0 as NSString).lastPathComponent } ?? (url.lastPathComponent.isEmpty ? (url.host ?? "Download") : url.lastPathComponent))
        item.chromeID = id
        item.url = url
        item.dataStore = store
        item.profileID = BrowserState.shared.currentProfile.id
        item.requestedFilename = requested
        item.conflictAction = conflictAction
        item.saveLocation = options["saveAs"] as? Bool == true ? .ask : .downloadsFolder
        // Retry repeats only a plain GET; a POST or custom headers can't be sent again from the list,
        // and a blob is gone once the extension lets it go.
        item.retryable = request.httpMethod == "GET" && (request.allHTTPHeaderFields ?? [:]).isEmpty
            && url.scheme?.lowercased() != "blob"
        manager.items.insert(item, at: 0)
        created(item)
        // A blob URL the extension made (SingleFile saves each page as one, from its offscreen
        // document) can only be read from a page of the extension's own.
        let extensionPage = url.scheme?.lowercased() == "blob"
            ? context.flatMap { context in context.webViewConfiguration.map { ($0, context.baseURL) } } : nil
        let initiator = DownloadInitiator(request: request, dataStore: store, extensionPage: extensionPage)
        initiator.onDownload = { [weak self, weak item] download in
            guard let self, let item, self.initiators.removeValue(forKey: id) != nil else { return }
            self.manager.attach(download, to: item)
        }
        initiator.onFail = { [weak self, weak item] error in
            guard let self, let item, self.initiators.removeValue(forKey: id) != nil else { return }
            item.state = .failed(error.localizedDescription)
            item.finishedAt = Date()
            self.changed(item)
            self.manager.saveNow()
        }
        initiators[id] = initiator
        initiator.start()
        // Chrome answers with the id as soon as the download is created, not when it finishes.
        finish(id)
    }

    /// Headers Chrome refuses in `downloads.download` (the browser sets them itself). Like
    /// `fetch`, anything starting `Proxy-` or `Sec-` is refused too.
    private static let forbiddenHeaders: Set<String> = [
        "accept-charset", "accept-encoding", "access-control-request-headers", "access-control-request-method",
        "connection", "content-length", "cookie", "cookie2", "date", "dnt", "expect", "host", "keep-alive",
        "origin", "referer", "te", "trailer", "transfer-encoding", "upgrade", "user-agent", "via",
    ]

    /// The request `downloads.download` asks for: `method` (GET or POST), `headers` and `body`,
    /// checked the way Chrome checks them, so nothing asked for is silently dropped.
    static func request(url: URL, options: [String: Any]) throws -> URLRequest {
        func failure(_ message: String) -> Error {
            NSError(domain: "Tuff.Downloads", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard ["http", "https", "data", "blob"].contains(url.scheme?.lowercased() ?? "") else {
            throw failure("Invalid URL.")
        }
        var request = URLRequest(url: url)
        let method = (options["method"] as? String ?? "GET").uppercased()
        guard method == "GET" || method == "POST" else { throw failure("method must be GET or POST.") }
        request.httpMethod = method
        if let headers = options["headers"] {
            guard let list = headers as? [[String: Any]] else { throw failure("headers must be a list of {name, value}.") }
            for header in list {
                guard let name = header["name"] as? String, !name.isEmpty,
                      name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~".contains($0)) }) else {
                    throw failure("Invalid header name.")
                }
                let lower = name.lowercased()
                guard !forbiddenHeaders.contains(lower), !lower.hasPrefix("proxy-"), !lower.hasPrefix("sec-") else {
                    throw failure("Unsafe request header: \(name)")
                }
                let value = header["value"] as? String ?? ""
                // By scalar: "\r\n" is one Character, so a Character search misses its "\r".
                guard !value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else {
                    throw failure("Invalid value for header \(name).")
                }
                request.addValue(value, forHTTPHeaderField: name)
            }
        }
        if let body = options["body"] {
            guard let text = body as? String else { throw failure("body must be a string.") }
            guard method == "POST" else { throw failure("A body can only be sent with POST.") }
            request.httpBody = Data(text.utf8)
        }
        return request
    }

    func search(query: [String: Any], finish: @escaping (Any?) -> Void) {
        var items = manager.items.filter { $0.chromeID != nil }
        if let id = query["id"] as? Int { items = items.filter { $0.chromeID == id } }
        if let state = query["state"] as? String { items = items.filter { Self.chromeState($0) == state } }
        if let terms = query["query"] as? [String], !terms.isEmpty {
            items = items.filter { item in
                let haystack = (item.url?.absoluteString ?? "") + " " + item.filename
                return terms.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
            }
        }
        if let limit = query["limit"] as? Int, limit > 0 { items = Array(items.prefix(limit)) }
        finish(items.map(Self.chromeItem))
    }

    func cancel(id: Int, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let item = item(id: id) else { fail(error("No download with id \(id).")); return }
        initiators.removeValue(forKey: id)?.cancel()
        manager.cancel(item)
        finish(nil)
    }

    func erase(query: [String: Any], finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        if let id = query["id"] as? Int {
            guard let item = item(id: id) else { fail(error("No download with id \(id).")); return }
            guard item.state != .running else { fail(error("Cannot erase an in-progress download.")); return }
            // Same cleanup as the downloads page: a stopped download's part file goes too.
            manager.remove(item, deleteFile: false)
            erased(item)
            manager.saveNow()
            finish([id])
        } else {
            let finished = manager.items.filter { $0.chromeID != nil && $0.state != .running }
            let erased = finished.compactMap { $0.chromeID }
            for item in finished {
                manager.remove(item, deleteFile: false)
                self.erased(item)
            }
            manager.saveNow()
            finish(erased)
        }
    }

    func open(id: Int, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let item = item(id: id), let url = item.destination else {
            fail(error("No downloaded file for id \(id)."))
            return
        }
        NSWorkspace.shared.open(url)
        finish(nil)
    }

    func show(id: Int, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let item = item(id: id), let url = item.destination else {
            fail(error("No downloaded file for id \(id)."))
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        finish(true)
    }

    func pause(id: Int, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let item = item(id: id) else { fail(error("No download with id \(id).")); return }
        guard item.state == .running || item.isQueued else { fail(error("Download \(id) is not running.")); return }
        guard item.download != nil || item.transfer != nil || item.isQueued else {
            fail(error("Download \(id) is still being started.")); return
        }
        manager.pause(item)
        finish(nil)
    }

    func resume(id: Int, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let item = item(id: id) else { fail(error("No download with id \(id).")); return }
        guard item.isPaused else { fail(error("Download \(id) is not paused.")); return }
        manager.retry(item)
        finish(nil)
    }

    /// Deletes a finished download's file (the entry stays, with `exists: false`).
    func removeFile(id: Int, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let item = item(id: id) else { fail(error("No download with id \(id).")); return }
        guard item.state == .finished, let url = item.destination else { fail(error("Download \(id) must be complete.")); return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            fail(error)
            return
        }
        changed(item)
        finish(nil)
    }

    /// The icon Finder shows for the file, as a PNG data URL of `size` (16 or 32) points.
    func fileIcon(id: Int, size: Int, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let item = item(id: id) else { fail(error("No download with id \(id).")); return }
        let side = CGFloat(size == 16 ? 16 : 32)
        let icon: NSImage
        if let url = item.destination, FileManager.default.fileExists(atPath: url.path) {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: (item.filename as NSString).pathExtension) ?? .data)
        }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side * scale), pixelsHigh: Int(side * scale),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            fail(error("The icon couldn’t be drawn."))
            return
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        icon.draw(in: NSRect(x: 0, y: 0, width: side * scale, height: side * scale))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { fail(error("The icon couldn’t be drawn.")); return }
        finish("data:image/png;base64," + png.base64EncodedString())
    }

    /// Initiates a native macOS file drag session (`chrome.downloads.drag`) for a completed download.
    func drag(id: Int, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let item = item(id: id), let url = item.destination,
              FileManager.default.fileExists(atPath: url.path) else {
            fail(error("No downloaded file for id \(id)."))
            return
        }
        guard let window = NSApp.keyWindow ?? BrowserState.shared.window,
              let contentView = window.contentView else {
            finish(nil)
            return
        }
        let mouseScreen = NSEvent.mouseLocation
        let windowPoint = window.convertPoint(fromScreen: mouseScreen)
        let viewPoint = contentView.convert(windowPoint, from: nil)
        let event: NSEvent
        if let current = NSApp.currentEvent,
           current.type == .leftMouseDown || current.type == .leftMouseDragged {
            event = current
        } else if let synthetic = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ) {
            event = synthetic
        } else {
            finish(nil)
            return
        }

        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 48, height: 48)
        let draggingItem = NSDraggingItem(pasteboardWriter: url as NSURL)
        let frame = NSRect(x: viewPoint.x - 24, y: viewPoint.y - 24, width: 48, height: 48)
        draggingItem.setDraggingFrame(frame, contents: icon)

        let source = DownloadDragSource { [weak self] in
            self?.activeDragSource = nil
        }
        activeDragSource = source
        contentView.beginDraggingSession(with: [draggingItem], event: event, source: source)
        finish(nil)
    }

    static func isValidFilename(_ filename: String) -> Bool {
        let trimmed = filename.trimmed
        guard !trimmed.isEmpty, trimmed == filename, !filename.hasPrefix("/"), !filename.contains("\0") else { return false }
        let parts = filename.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    // MARK: Chrome shapes

    static func chromeState(_ item: DownloadItem) -> String {
        if item.isPaused || item.isQueued { return "in_progress" }
        return switch item.state {
        case .running: "in_progress"
        case .finished: "complete"
        case .failed: "interrupted"
        }
    }

    static func chromeItem(_ item: DownloadItem) -> [String: Any] {
        var dict: [String: Any] = [
            "id": item.chromeID ?? 0,
            "url": item.url?.absoluteString ?? "",
            "filename": item.destination?.path ?? "",
            "state": chromeState(item),
            "bytesReceived": item.bytesReceived,
            "totalBytes": item.totalBytes,
            "exists": item.destination.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
            "paused": item.isPaused,
        ]
        if case .failed(let reason) = item.state, !item.isPaused && !item.isQueued { dict["error"] = reason }
        return dict
    }
}

/// Loads one URL off-screen and turns the response into a `WKDownload`, so an extension can start a
/// download with the profile's cookies. Redirects are followed; the final response is forced to
/// download even if it is a type the browser would normally render.
private final class DownloadInitiator: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private let request: URLRequest
    private var delivered = false
    /// The extension's address, for a blob of its own: the view shows an empty page there first.
    private var extensionOrigin: URL?
    var onDownload: ((WKDownload) -> Void)?
    var onFail: ((Error) -> Void)?

    init(request: URLRequest, dataStore: WKWebsiteDataStore, extensionPage: (WKWebViewConfiguration, URL)? = nil) {
        self.request = request
        super.init()
        let configuration: WKWebViewConfiguration
        if let (extensionConfiguration, origin) = extensionPage {
            configuration = ExtensionManager.hiddenPageConfiguration(extensionConfiguration)
            extensionOrigin = origin
        } else {
            configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = dataStore
        }
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
        view.navigationDelegate = self
        webView = view
    }

    func start() {
        if let extensionOrigin {
            // WebKit keeps blob URLs per data store and per top-level origin: only a page of the
            // extension's own, in its store, can read one it made.
            webView?.loadHTMLString("", baseURL: extensionOrigin)
            return
        }
        // WebKit follows redirects as a browser does: 301/302/303 turn a POST into a GET,
        // 307/308 send it again with its body.
        webView?.load(request)
    }

    func cancel() {
        delivered = true
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if let http = navigationResponse.response as? HTTPURLResponse, (300..<400).contains(http.statusCode) {
            decisionHandler(.allow)
            return
        }
        decisionHandler(navigationResponse.isForMainFrame ? .download : .allow)
    }

    private func deliver(_ download: WKDownload) {
        guard !delivered else { return }
        delivered = true
        onDownload?(download)
    }

    private func failed(_ error: Error) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, !self.delivered else { return }
            self.delivered = true
            self.onFail?(error)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard extensionOrigin != nil, !delivered else { return }
        extensionOrigin = nil
        webView.startDownload(using: request) { [weak self] download in
            self?.deliver(download)
        }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        deliver(download)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        deliver(download)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }
}

private final class DownloadDragSource: NSObject, NSDraggingSource {
    private let onEnd: () -> Void
    init(onEnd: @escaping () -> Void) { self.onEnd = onEnd }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link] : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onEnd()
    }
}