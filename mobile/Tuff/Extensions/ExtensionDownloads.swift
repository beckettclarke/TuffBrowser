import WebKit

/// `chrome.downloads` for extensions, on the same list as the pages' downloads. Files go to Tuff's folder in the Files
/// app; there's nowhere else to ask for, so `saveAs` and folders in a name are left out.
@MainActor
final class ExtensionDownloads {
    static let shared = ExtensionDownloads()
    nonisolated static let events: Set<String> = ["downloads.onCreated", "downloads.onChanged", "downloads.onErased"]

    private var starters: [Int: Starter] = [:]
    /// Each as extensions were last told of it.
    private var told: [Int: [String: AnyHashable]] = [:]
    private var list: Downloads { .shared }

    private func item(_ id: Any?) throws -> Download {
        let id = try ExtensionAPISupport.int(id)
        guard let item = list.items.first(where: { $0.number == id && !$0.isPrivate }) else {
            throw ExtensionAPISupport.APIError("No download with id \(id).")
        }
        return item
    }

    /// Answers a call; false if it isn't one of these.
    func perform(_ method: String, _ args: [String: Any], context: WKWebExtensionContext, finish: @escaping (Any?) -> Void) throws -> Bool {
        switch method {
        case "download": finish(try download(args, context: context))
        case "search": finish(try search(args))
        case "erase":
            let gone = try matching(args).filter { $0.state != .running }
            for item in gone { list.remove(item, deletingFile: false) }
            finish(gone.compactMap(\.number))
        case "cancel":
            let item = try item(args["id"])
            starters.removeValue(forKey: item.number ?? 0)?.cancel()
            if item.isUnfinished { list.cancel(item) }
            finish(nil)
        case "pause":
            list.pause(try item(args["id"]))
            finish(nil)
        case "resume":
            list.resume(try item(args["id"]))
            finish(nil)
        case "removeFile":
            let item = try item(args["id"])
            guard item.state == .finished else { throw ExtensionAPISupport.APIError("The download isn’t complete.") }
            try FileManager.default.removeItem(at: item.file)
            listChanged()
            finish(nil)
        case "open", "show", "showDefaultFolder":
            ExtensionManager.shared.browser?.openSettings(to: .downloads)
            finish(nil)
        default: return false
        }
        return true
    }

    private func download(_ options: [String: Any], context: WKWebExtensionContext) throws -> Int {
        guard let url = (options["url"] as? String).flatMap({ URL(string: $0) }) else { throw ExtensionAPISupport.APIError("url is required.") }
        let name = options["filename"] as? String
        if let name, !ExtensionDownloadRequest.isValidFilename(name) { throw ExtensionAPISupport.APIError("filename must be a safe relative path.") }
        let conflict = options["conflictAction"] as? String ?? "uniquify"
        guard ["uniquify", "overwrite", "prompt"].contains(conflict) else { throw ExtensionAPISupport.APIError("Unknown conflictAction '\(conflict)'.") }
        let request = try ExtensionDownloadRequest.request(url: url, options: options)
        guard let browser = ExtensionManager.shared.browser else { throw ExtensionAPISupport.APIError("Tuff is still starting.") }

        let profile = browser.shownProfileID, store = browser.dataStore(profile: profile)
        let isWeb = ["http", "https"].contains(url.scheme?.lowercased())
        let item = Download(name: "", url: isWeb ? url : nil, isPrivate: false, profileID: profile, store: store)
        item.askedName = name.map { ($0 as NSString).lastPathComponent }
        item.replacesFile = conflict == "overwrite"
        let number = list.add(item)
        let starter = Starter(request: request, store: store, context: context) { [weak self] result in
            guard let self, self.starters.removeValue(forKey: number) != nil else { return }
            switch result {
            case .success(let download): self.list.begin(download, for: item)
            case .failure(let error): self.list.failed(item, error)
            }
        }
        starters[number] = starter
        starter.start()
        return number
    }

    private func matching(_ query: [String: Any]) throws -> [Download] {
        var items = list.items.filter { $0.number != nil && !$0.isPrivate }
        if let id = query["id"] { items = [try item(id)] }
        if let state = query["state"] as? String { items = items.filter { Self.state($0) == state } }
        if let url = query["url"] as? String { items = items.filter { $0.url?.absoluteString == url } }
        if let terms = query["query"] as? [String], !terms.isEmpty {
            items = items.filter { item in
                let text = "\(item.url?.absoluteString ?? "") \(item.name)"
                return terms.allSatisfy { $0.hasPrefix("-") ? !text.localizedCaseInsensitiveContains($0.dropFirst()) : text.localizedCaseInsensitiveContains($0) }
            }
        }
        if let limit = query["limit"] as? Int, limit > 0 { items = Array(items.prefix(limit)) }
        return items
    }

    private func search(_ query: [String: Any]) throws -> [[String: Any]] { try matching(query).map(Self.describe) }

    // MARK: Telling extensions

    /// An extension has begun to listen: what's there already is no news.
    func startMonitoring() {
        guard told.isEmpty else { return }
        for item in visible { told[item.number!] = Self.facts(item) }
    }

    private var visible: [Download] { list.items.filter { $0.number != nil && !$0.isPrivate } }

    /// Something about the downloads has changed: extensions that listen hear what.
    func listChanged() {
        guard ExtensionEventPush.shared.isListening(to: Self.events) else { return told = [:] }
        let items = visible, push = ExtensionEventPush.shared
        for item in items {
            guard let id = item.number else { continue }
            let now = Self.facts(item), before = told.updateValue(now, forKey: id)
            guard let before else { push.emit("downloads.onCreated", args: [Self.describe(item)]); continue }
            var delta: [String: Any] = [:]
            for (name, value) in now where before[name] != value { delta[name] = ["current": value.base, "previous": before[name]?.base ?? NSNull()] }
            guard !delta.isEmpty else { continue }
            delta["id"] = id
            push.emit("downloads.onChanged", args: [delta])
        }
        let ids = Set(items.compactMap(\.number))
        for id in told.keys where !ids.contains(id) {
            told[id] = nil
            push.emit("downloads.onErased", args: [id])
        }
    }

    // MARK: Chrome's shapes

    static func state(_ item: Download) -> String {
        switch item.state {
        case .running, .paused: "in_progress"
        case .finished: "complete"
        case .failed: "interrupted"
        }
    }

    /// What `onChanged` tells of.
    private static func facts(_ item: Download) -> [String: AnyHashable] {
        var facts: [String: AnyHashable] = [
            "state": state(item), "paused": item.state == .paused, "url": item.url?.absoluteString ?? "",
            "filename": item.name.isEmpty ? "" : item.file.path, "totalBytes": item.total,
            "exists": FileManager.default.fileExists(atPath: item.file.path),
        ]
        if case .failed(let reason) = item.state { facts["error"] = reason }
        return facts
    }

    static func describe(_ item: Download) -> [String: Any] {
        let address = item.url?.absoluteString ?? ""
        var dictionary: [String: Any] = facts(item).mapValues(\.base)
        dictionary.merge([
            "id": item.number ?? 0, "finalUrl": address, "bytesReceived": item.received, "fileSize": item.total, "incognito": false, "danger": "safe",
            "startTime": item.started.ISO8601Format(), "canResume": item.state == .paused || item.resumeData != nil || item.transferState != nil,
        ]) { $1 }
        return dictionary
    }

    // MARK: Starting one

    /// Opens an address out of sight and turns whatever it gives into a download, with the profile's cookies.
    private final class Starter: NSObject, WKNavigationDelegate {
        private let request: URLRequest
        private var view: WKWebView?
        /// The extension's address, for a blob of its own: only a page there can read it.
        private var origin: URL?
        private var done: ((Result<WKDownload, Error>) -> Void)?

        init(request: URLRequest, store: WKWebsiteDataStore, context: WKWebExtensionContext, done: @escaping (Result<WKDownload, Error>) -> Void) {
            self.request = request
            self.done = done
            super.init()
            let configuration: WKWebViewConfiguration
            if request.url?.scheme?.lowercased() == "blob", let own = context.webViewConfiguration {
                configuration = ExtensionManager.extensionPageConfiguration(own)
                origin = context.baseURL
            } else {
                configuration = WebEngine.makeConfiguration(store: store)
            }
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
            view.navigationDelegate = self
            self.view = view
        }

        func start() {
            if let origin { view?.loadHTMLString("", baseURL: origin) } else { view?.load(request) }
        }

        func cancel() {
            done = nil
            view?.stopLoading()
            view = nil
        }

        private func finish(_ result: Result<WKDownload, Error>) {
            let done = done
            self.done = nil
            done?(result)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            response.isForMainFrame && origin == nil ? .download : .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard origin != nil else { return }
            origin = nil
            webView.startDownload(using: request) { [weak self] download in MainActor.assumeIsolated { self?.finish(.success(download)) } }
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { finish(.success(download)) }
        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { finish(.success(download)) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { failed(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { failed(error) }

        /// Turning into a download ends a load with an error too, so that gets to say so first.
        private func failed(_ error: Error) {
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                self.finish(.failure(error))
            }
        }
    }
}
