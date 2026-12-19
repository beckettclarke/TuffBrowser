import AppKit
import WebKit

/// How web downloads behave: the multi-connection engine and its limits. Saved apart from
/// AppSettings so the downloads page can change them directly.
struct HTTPDownloadSettings {
    /// Large downloads from servers that allow ranges use several connections.
    var turbo = true
    var connections = 8
    /// How many web downloads run at once; the rest wait their turn.
    var maxActive = 5
    /// Bytes per second for all web downloads together; 0 is no limit.
    var speedLimit = 0
    /// .torrent files downloaded from a page open in Tuff's torrent client.
    var openTorrents = true
    /// The downloads page shows everything (peers, trackers, pieces, every setting). Off: just
    /// what most people need.
    var advanced = false

    private static let key = "tuff.httpDownloads"

    static func load() -> HTTPDownloadSettings {
        var s = HTTPDownloadSettings()
        s.apply(UserDefaults.standard.dictionary(forKey: key) ?? [:])
        return s
    }

    var dict: [String: Any] { ["turbo": turbo, "connections": connections, "maxActive": maxActive, "speedLimit": speedLimit, "openTorrents": openTorrents, "advanced": advanced] }

    mutating func apply(_ d: [String: Any]) {
        if let v = d["turbo"] as? Bool { turbo = v }
        if let v = (d["connections"] as? NSNumber)?.intValue { connections = max(1, min(v, 32)) }
        if let v = (d["maxActive"] as? NSNumber)?.intValue { maxActive = max(1, min(v, 50)) }
        if let v = (d["speedLimit"] as? NSNumber)?.intValue { speedLimit = max(0, v) }
        if let v = d["openTorrents"] as? Bool { openTorrents = v }
        if let v = d["advanced"] as? Bool { advanced = v }
    }

    func save() { UserDefaults.standard.set(dict, forKey: Self.key) }
}

extension DownloadItem {
    static let pausedReason = "Paused"
    static let queuedReason = "Queued"
    static let incognitoClosedReason = "Its Incognito window has closed"

    var isPaused: Bool { if case .failed(let r) = state { return r == Self.pausedReason || r == "Paused when Tuff quit" }; return false }
    var isQueued: Bool { if case .failed(let r) = state { return r == Self.queuedReason }; return false }
    /// Finished or failed, and not waiting to carry on: what "Clear Finished" takes away.
    var isClearable: Bool { state != .running && !isPaused && !isQueued && !startPending && transfer == nil }

    /// What sort of file it is, for the downloads page's filters and icons.
    var category: String {
        let ext = (destination?.pathExtension ?? (filename as NSString).pathExtension).lowercased()
        switch ext {
        case "mp4", "mkv", "mov", "avi", "webm", "m4v", "wmv", "flv", "ts": return "video"
        case "mp3", "m4a", "flac", "wav", "aac", "ogg", "opus", "aiff": return "audio"
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "svg", "tiff", "bmp", "avif", "raw": return "image"
        case "zip", "rar", "7z", "gz", "tgz", "bz2", "xz", "tar", "zst": return "archive"
        case "dmg", "pkg", "app", "iso", "exe", "msi", "apk", "ipa": return "app"
        case "pdf", "doc", "docx", "txt", "rtf", "md", "pages", "xls", "xlsx", "csv", "ppt", "pptx", "key", "numbers", "epub": return "document"
        case "torrent": return "torrent"
        default: return "other"
        }
    }
}

extension DownloadManager {
    static var httpSettings = HTTPDownloadSettings.load() {
        didSet {
            httpSettings.save()
            limiter.limit = httpSettings.speedLimit
        }
    }
    static let limiter: SharedLimiter = {
        let l = SharedLimiter()
        l.limit = HTTPDownloadSettings.load().speedLimit
        return l
    }()

    /// WebKit's own user agent with Tuff's application name, as pages see it.
    static var userAgent: String {
        if let custom = AppSettings.shared.advanced.resolvedUserAgent, !custom.isEmpty { return custom }
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) " + WebEngine.userAgentApplicationName
    }

    /// The cookies a request to `url` would carry, from that website data.
    static func cookieHeader(for url: URL, store: WKWebsiteDataStore, done: @escaping (String?) -> Void) {
        store.httpCookieStore.getAllCookies { cookies in
            let matching = FaviconStore.cookies(cookies, for: url)
            done(HTTPCookie.requestHeaderFields(with: matching)["Cookie"])
        }
    }

    /// The Referer for a request to `target` made from `source`, under the default
    /// `strict-origin-when-cross-origin` policy: the full address (no fragment or user info) on the same
    /// origin, only the origin across origins, and nothing from HTTPS to HTTP. Applying it to a Referer
    /// that was already cut down leaves it as it is, so a redirect can't make it longer.
    nonisolated static func referrer(from source: URL?, to target: URL) -> String? {
        guard let source, var parts = URLComponents(url: source, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme), parts.host != nil
        else { return nil }
        if scheme == "https", target.scheme?.lowercased() != "https" { return nil }
        parts.user = nil
        parts.password = nil
        parts.fragment = nil
        let sameOrigin = scheme == target.scheme?.lowercased()
            && parts.host?.lowercased() == target.host?.lowercased()
            && (parts.port ?? Self.defaultPort(scheme)) == (target.port ?? Self.defaultPort(target.scheme?.lowercased() ?? ""))
        if !sameOrigin {
            parts.path = "/"
            parts.query = nil
        } else if parts.path.isEmpty {
            parts.path = "/"
        }
        return parts.string
    }

    nonisolated private static func defaultPort(_ scheme: String) -> Int? {
        scheme == "https" ? 443 : scheme == "http" ? 80 : nil
    }

    // MARK: Taking over from WebKit

    /// A download WebKit has started that the multi-connection engine can do faster: a plain
    /// GET of a big file from a server that takes ranges. Ours starts at the same place while
    /// WebKit's waits; `carryOn(false)` calls WebKit's off once the engine's first answer is a
    /// range of the same file. Any other answer (HTTP sign-in the engine can't repeat, a link
    /// that worked once, a server that has changed its mind) or none within `handoffWait`
    /// hands it back with `carryOn(true)`. Returns false to leave it to WebKit from the start.
    func takeOver(_ download: WKDownload, item: DownloadItem, response: URLResponse, destination: URL, carryOn: @escaping (Bool) -> Void) -> Bool {
        // Not a request the engine can't repeat as it was (an extension's custom headers).
        // An image to convert once it arrives finishes through WebKit, where that happens.
        guard Self.httpSettings.turbo, item.retryable, item.convertTo == nil, store(for: item) != nil, let http = response as? HTTPURLResponse, http.statusCode == 200,
              let url = http.url ?? download.originalRequest?.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              (download.originalRequest?.httpMethod ?? "GET") == "GET", http.expectedContentLength >= 2 << 20,
              http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true,
              http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.isEmpty || $0 == "identity" }) ?? true,
              // It would have to queue, and WebKit's can't wait that long.
              runningTransfers < Self.httpSettings.maxActive
        else { return false }
        item.download = nil
        item.observation = nil
        item.url = url
        var headers = ["User-Agent": download.webView?.customUserAgent.flatMap { $0.isEmpty ? nil : $0 } ?? Self.userAgent]
        // What WebKit sent already follows the page's referrer policy (none at all is a choice too);
        // the page's address is only a stand-in when there is no request to go by.
        let source = download.originalRequest.map { $0.value(forHTTPHeaderField: "Referer").flatMap(URL.init(string:)) }
            ?? download.webView?.url
        if let referer = Self.referrer(from: source, to: url) { headers["Referer"] = referer }
        var state = HTTPTransfer.State(url: url)
        state.total = http.expectedContentLength
        state.etag = http.value(forHTTPHeaderField: "ETag")
        state.lastModified = http.value(forHTTPHeaderField: "Last-Modified")
        state.destination = destination.path
        state.partPath = Self.uniquePartPath(for: destination, excluding: item)
        state.headers = headers
        item.totalBytes = state.total
        guard let store = store(for: item) else { return false }
        item.webKitHandoff = (download, carryOn)
        startWithCookies(item, state, store: store)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handoffWait) { [weak self, weak item, weak download] in
            guard let self, let item, let download, item.webKitHandoff?.download === download else { return }
            self.handBack(item)
        }
        return true
    }

    static let handoffWait: TimeInterval = 20

    /// The engine couldn't show it can do it: stop it, and WebKit's download carries on.
    private func handBack(_ item: DownloadItem) {
        guard let handoff = item.webKitHandoff else { return }
        item.webKitHandoff = nil
        cancelPendingStart(item)
        if let transfer = item.transfer {
            transfer.onFinish = nil
            transfer.cancel()
            item.transfer = nil
        } else if let part = item.transferState?.partPath {
            try? FileManager.default.removeItem(atPath: part)
        }
        item.transferState = nil
        item.connections = 0
        item.transferSegments = []
        item.bytesReceived = 0
        attach(handoff.download, to: item)
        handoff.carryOn(true)
        scheduleSave()
        runQueue()
    }

    /// The engine has it (or the user stopped it first): WebKit's download is called off.
    private func releaseHandoff(_ item: DownloadItem) {
        guard let handoff = item.webKitHandoff else { return }
        item.webKitHandoff = nil
        handoff.carryOn(false)
    }

    /// Starts the engine for `item` once the cookies for its address are read, unless it was
    /// paused, cancelled, removed or started again while they were (only the latest start runs).
    private func startWithCookies(_ item: DownloadItem, _ state: HTTPTransfer.State, store: WKWebsiteDataStore) {
        item.startGeneration += 1
        let generation = item.startGeneration
        item.startPending = true
        Self.cookieHeader(for: state.url, store: store) { [weak self, weak item] cookie in
            guard let self, let item, item.startPending, item.startGeneration == generation,
                  item.transfer == nil, self.items.contains(where: { $0 === item }) else { return }
            item.startPending = false
            var state = state
            if let cookie { state.headers["Cookie"] = cookie }
            self.start(item, state)
        }
    }

    /// Calls off a start still waiting for its cookies.
    func cancelPendingStart(_ item: DownloadItem) {
        guard item.startPending else { return }
        item.startPending = false
        item.startGeneration += 1
    }

    // MARK: Adding by address

    /// Downloads an address typed into a window's downloads page, with that window's cookies
    /// (its profile's, or its own Incognito ones).
    @discardableResult
    func addURL(_ url: URL, from browser: BrowserState?) -> DownloadItem {
        let browser = browser ?? BrowserState.shared
        let isPrivate = browser.isPrivate
        let item = DownloadItem(filename: url.lastPathComponent.isEmpty ? (url.host ?? "Download") : url.lastPathComponent)
        item.url = url
        item.isPrivate = isPrivate
        item.chromeID = isPrivate ? nil : reserveChromeID()
        item.saveLocation = .settings
        let store = browser.currentProfile.dataStore
        item.dataStore = store
        item.profileID = isPrivate ? nil : browser.currentProfile.id
        items.insert(item, at: 0)
        ExtensionDownloads.shared.created(item)
        bumpPulse(isPrivate: isPrivate)
        var state = HTTPTransfer.State(url: url)
        state.headers = ["User-Agent": Self.userAgent]
        item.state = .running
        startWithCookies(item, state, store: store)
        return item
    }

    // MARK: Running

    var runningTransfers: Int { items.filter { $0.transfer != nil && $0.state == .running }.count }

    /// Starts (or queues) the multi-connection engine for an item.
    func start(_ item: DownloadItem, _ state: HTTPTransfer.State) {
        item.transferState = state
        item.resumeData = nil
        guard runningTransfers < Self.httpSettings.maxActive else {
            item.state = .failed(DownloadItem.queuedReason)
            ExtensionDownloads.shared.changed(item)
            scheduleSave()
            return
        }
        let store = item.dataStore
        let transfer = HTTPTransfer(
            state: state, connections: Self.httpSettings.connections, limiter: Self.limiter,
            cookieProvider: { url, done in
                guard let store else { done(nil); return }
                DispatchQueue.main.async { DownloadManager.cookieHeader(for: url, store: store, done: done) }
            }
        )
        item.transfer = transfer
        if item.webKitHandoff != nil {
            transfer.mustConfirm = true
            transfer.onConfirmed = { [weak self, weak item] in
                guard let self, let item else { return }
                self.releaseHandoff(item)
            }
        }
        item.state = .running
        item.lastSampleTime = nil
        item.bytesPerSecond = nil
        item.bytesReceived = transfer.received
        item.totalBytes = state.total
        ExtensionDownloads.shared.changed(item)
        if item.startedAt.timeIntervalSinceNow < -1, state.segments.isEmpty { item.startedAt = Date() }
        transfer.decideDestination = { [weak self, weak item] response, suggested in
            guard let self, let item else { return nil }
            return self.chooseDestination(for: item, suggested: suggested)
        }
        transfer.onProgressUpdate = { [weak item] update in
            guard let item else { return }
            let totalChanged = item.totalBytes != update.total
            item.bytesReceived = update.received
            item.totalBytes = update.total
            item.fraction = update.total > 0 ? Double(update.received) / Double(update.total) : 0
            item.connections = update.connections
            item.transferSegments = update.segments
            item.transferAcceptsRanges = update.acceptsRanges
            item.transferETag = update.etag
            item.transferLastModified = update.lastModified
            if totalChanged { ExtensionDownloads.shared.changed(item) }
        }
        transfer.onFinish = { [weak self, weak item, weak transfer] result in
            guard let self, let item, let transfer, item.transfer === transfer else { return }
            if case .failure = result, item.webKitHandoff != nil {
                self.handBack(item)
                return
            }
            item.transferState = transfer.snapshot()
            item.transfer = nil
            item.connections = 0
            switch result {
            case .success(let url): self.transferFinished(item, at: url)
            case .failure(let error):
                let why = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                item.state = .failed(why)
                if why == "Cancelled" { item.transferState = nil }
                ExtensionDownloads.shared.changed(item)
                self.scheduleSave()
            }
            self.runQueue()
        }
        transfer.start()
        startSpeedSamplingIfNeeded()
        scheduleSave()
    }

    /// Where a multi-connection download goes, once its name is known.
    private func chooseDestination(for item: DownloadItem, suggested: String) -> URL? {
        let destination = Self.preferredDestination(for: item, suggested: suggested)
        item.filename = destination.lastPathComponent
        item.destination = destination
        guard Self.shouldAsk(for: item, destination: destination) else {
            return Self.prepareDestination(destination) ? destination : nil
        }
        Self.prepareDestination(destination)
        let panel = NSSavePanel()
        panel.directoryURL = destination.deletingLastPathComponent()
        panel.nameFieldStringValue = destination.lastPathComponent
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url, Self.prepareDestination(url) else { return nil }
        item.filename = url.lastPathComponent
        item.destination = url
        return url
    }

    private func transferFinished(_ item: DownloadItem, at url: URL) {
        item.destination = url
        item.filename = url.lastPathComponent
        item.transferState = nil
        didFinish(item, counted: item.bytesReceived)
    }

    /// After any download finishes: torrent files go to the torrent client.
    func fileDidFinish(_ item: DownloadItem) {
        guard let url = item.destination, Self.httpSettings.openTorrents, url.pathExtension.lowercased() == "torrent" else { return }
        TorrentBridge.offer(file: url, isPrivate: item.isPrivate)
    }

    /// Lets queued downloads start as others finish or pause.
    func runQueue() {
        for item in items.reversed() where item.isQueued {
            guard runningTransfers < Self.httpSettings.maxActive, let state = item.transferState else { break }
            start(item, state)
        }
    }

    // MARK: Pause / resume

    func pause(_ item: DownloadItem) {
        releaseHandoff(item)
        if item.startPending {
            cancelPendingStart(item)
            item.state = .failed(DownloadItem.pausedReason)
            ExtensionDownloads.shared.changed(item)
            scheduleSave()
        } else if let transfer = item.transfer {
            transfer.pause()
            item.transferState = transfer.snapshot()
            item.transfer = nil
            item.connections = 0
            item.state = .failed(DownloadItem.pausedReason)
            item.bytesPerSecond = nil
            ExtensionDownloads.shared.changed(item)
            scheduleSave()
            runQueue()
        } else if item.state == .running, let download = item.download {
            item.download = nil
            item.observation = nil
            item.state = .failed(DownloadItem.pausedReason)
            ExtensionDownloads.shared.changed(item)
            download.cancel { [weak self, weak item] data in
                DispatchQueue.main.async {
                    item?.resumeData = data
                    if data == nil, let item {
                        if item.partialFile != nil {
                            Self.discardPartialFile(of: item)
                        } else if let destination = item.destination {
                            try? FileManager.default.removeItem(at: destination)
                        }
                    }
                    self?.scheduleSave()
                }
            }
        } else if item.isQueued {
            item.state = .failed(DownloadItem.pausedReason)
            ExtensionDownloads.shared.changed(item)
        }
    }

    /// Resumes a paused, queued or failed item: the engine carries on from its ranges.
    func resumeTransfer(_ item: DownloadItem) -> Bool {
        guard let state = item.transferState, item.transfer == nil else { return false }
        // Already on its way (Resume clicked twice): one transfer per item.
        if item.startPending { return true }
        // Cookies may have changed (signed in again): take today's.
        guard let store = store(for: item) else {
            item.state = .failed(DownloadItem.incognitoClosedReason)
            ExtensionDownloads.shared.changed(item)
            return true
        }
        item.state = .running
        ExtensionDownloads.shared.changed(item)
        startWithCookies(item, state, store: store)
        return true
    }

    func pauseAll(isPrivate: Bool) {
        for item in items where item.isPrivate == isPrivate && (item.state == .running || item.isQueued) { pause(item) }
    }

    func resumeAll(isPrivate: Bool) {
        for item in items where item.isPrivate == isPrivate && item.isPaused { retry(item) }
    }

    /// Takes an item off the list, optionally moving its file to the Trash.
    func remove(_ item: DownloadItem, deleteFile: Bool) {
        releaseHandoff(item)
        cancelPendingStart(item)
        if let transfer = item.transfer { transfer.cancel(); item.transfer = nil }
        if item.state == .running, item.download != nil { item.download?.cancel(); item.download = nil }
        if let part = item.transferState?.partPath { try? FileManager.default.removeItem(atPath: part) }
        if deleteFile, let url = item.destination, item.state == .finished {
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } else if item.state != .finished {
            Self.discardIncompleteFile(item)
        }
        items.removeAll { $0 === item }
        scheduleSave()
        runQueue()
    }

    // MARK: Checksums

    /// SHA-256 (or SHA-1 / MD5 by length of `expected`) of a finished file, off the main thread.
    static func checksum(of url: URL, kind: String, done: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let handle = try? FileHandle(forReadingFrom: url) else { DispatchQueue.main.async { done(nil) }; return }
            defer { try? handle.close() }
            var sha256 = CryptoHash.SHA256(), sha1 = CryptoHash.SHA1(), md5 = CryptoHash.MD5()
            while let chunk = try? handle.read(upToCount: 4 << 20), !chunk.isEmpty {
                switch kind {
                case "sha1": sha1.update(data: chunk)
                case "md5": md5.update(data: chunk)
                default: sha256.update(data: chunk)
                }
            }
            let digest: String = switch kind {
            case "sha1": sha1.finalize().map { String(format: "%02x", $0) }.joined()
            case "md5": md5.finalize().map { String(format: "%02x", $0) }.joined()
            default: sha256.finalize().map { String(format: "%02x", $0) }.joined()
            }
            DispatchQueue.main.async { done(digest) }
        }
    }
}

import CryptoKit

enum CryptoHash {
    typealias SHA256 = CryptoKit.SHA256
    typealias SHA1 = Insecure.SHA1
    typealias MD5 = Insecure.MD5
}
