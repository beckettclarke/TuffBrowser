import BackgroundTasks
import Observation
import UIKit
import WebKit

/// Everything Tuff downloads. WebKit starts each download; a big one from a server that takes ranges goes to the
/// multi-connection engine the Mac app has too (`HTTPTransfer`). Files land in Tuff's folder in the Files app.
@MainActor
@Observable
final class Downloads: NSObject {
    static let shared = Downloads()

    static let folder: URL = {
        let url = Paths.testDataDirectory?.appendingPathComponent("Documents") ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    static let partsFolder: URL = {
        var url = Paths.appSupport.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()
    private static let listFile = Paths.appSupport.appendingPathComponent("downloads.json")

    /// The latest first.
    private(set) var items: [Download] = []
    @ObservationIgnored private var sampling: Task<Void, Never>?
    @ObservationIgnored private lazy var saver = Debouncer(delay: 1)
    /// Smaller ones are left to WebKit: done before another connection would be up.
    static let engineMinimum: Int64 = 2 << 20
    /// How long WebKit's download waits for the engine to take over.
    private static let handoffWait: TimeInterval = 20

    private override init() {
        super.init()
        guard NSClassFromString("XCTestCase") == nil else { return }
        items = (DataFile.loadList(Download.Record.self, from: Self.listFile).value ?? []).map { record in
            Download(record: record, store: Browser.main?.dataStore(profile: record.profileID))
        }
        for item in items.reversed() where item.number == nil { item.number = nextNumber }
    }

    var running: [Download] { items.filter { $0.state == .running } }

    private var nextNumber: Int { (items.compactMap(\.number).max() ?? 0) + 1 }

    /// Puts one on the list, and returns the number extensions know it by.
    @discardableResult
    func add(_ item: Download) -> Int {
        let number = nextNumber
        if !item.isPrivate { item.number = number }
        items.insert(item, at: 0)
        changed()
        return number
    }

    /// WebKit has begun what an extension asked for.
    func begin(_ download: WKDownload, for item: Download) {
        guard item.state == .running else { return download.cancel { _ in } }
        attach(download, to: item)
        sample()
    }

    // MARK: From a page

    /// WebKit has turned a navigation of `tab` into a download.
    func take(_ download: WKDownload, from tab: WebTab?) {
        guard let tab, !tab.isPreview, let browser = tab.browser else { return download.cancel { _ in } }
        let url = download.originalRequest?.url
        let item = Download(name: url?.lastPathComponent ?? "", url: url, isPrivate: tab.isPrivate,
                            profileID: tab.isPrivate ? nil : browser.profileID(of: tab), store: browser.dataStore(for: tab))
        add(item)
        attach(download, to: item)
        sample()
    }

    /// Downloads what a link goes to, as the page would.
    func start(_ url: URL, from tab: WebTab) {
        guard let view = tab.loadedWebView else { return }
        var request = URLRequest(url: url)
        if let referrer = DownloadRequest.referrer(from: view.url, to: url) { request.setValue(referrer, forHTTPHeaderField: "Referer") }
        view.startDownload(using: request) { download in
            MainActor.assumeIsolated { self.take(download, from: tab) }
        }
    }

    private func attach(_ download: WKDownload, to item: Download) {
        item.webKit = download
        download.delegate = self
        item.progress = download.progress.observe(\.completedUnitCount) { [weak item] progress, _ in
            let done = progress.completedUnitCount, total = progress.totalUnitCount
            DispatchQueue.main.async {
                guard let item, item.webKit != nil else { return }
                item.received = done
                if total > 0 { item.total = total }
            }
        }
    }

    private func item(of download: WKDownload) -> Download? {
        items.first { $0.webKit === download || $0.waitingWebKit?.download === download }
    }

    /// `name`, or with a number if a file or another download has it.
    private func freeName(_ suggested: String, for item: Download) -> String {
        var name = suggested.replacingOccurrences(of: "/", with: "-")
        // Hidden otherwise.
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "Download" }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var number = 1, free = name
        while FileManager.default.fileExists(atPath: Self.folder.appendingPathComponent(free).path)
            || items.contains(where: { $0 !== item && $0.isUnfinished && $0.name.caseInsensitiveCompare(free) == .orderedSame }) {
            number += 1
            free = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
        }
        return free
    }

    // MARK: The multi-connection engine

    /// Whether the engine can do what WebKit has started: a plain GET of a big file, from a server that takes ranges.
    private func engineState(_ download: WKDownload, _ response: URLResponse, _ item: Download) -> HTTPTransfer.State? {
        guard AppSettings.shared.downloadConnections > 1, let http = response as? HTTPURLResponse, http.statusCode == 200,
              let url = http.url ?? download.originalRequest?.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              (download.originalRequest?.httpMethod ?? "GET") == "GET", http.expectedContentLength >= Self.engineMinimum,
              http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true,
              ["", "identity"].contains(http.value(forHTTPHeaderField: "Content-Encoding") ?? "") else { return nil }
        var state = HTTPTransfer.State(url: url)
        state.total = http.expectedContentLength
        state.etag = http.value(forHTTPHeaderField: "ETag")
        state.lastModified = http.value(forHTTPHeaderField: "Last-Modified")
        let source = download.originalRequest.map { $0.value(forHTTPHeaderField: "Referer").flatMap(URL.init(string:)) } ?? download.webView?.url
        if let referrer = DownloadRequest.referrer(from: source, to: url) { state.headers["Referer"] = referrer }
        return state
    }

    /// Starts the engine once the cookies for the address have been read.
    private func startEngine(_ item: Download, _ state: HTTPTransfer.State) {
        guard let store = item.store ?? Browser.main?.dataStore(profile: item.profileID) else { return }
        item.store = store
        item.starts += 1
        let start = item.starts
        item.state = .running
        item.interrupted = false
        item.transferState = state
        DownloadRequest.cookieHeader(for: state.url, store: store) { cookie in
            MainActor.assumeIsolated {
                guard item.starts == start, item.state == .running, item.transfer == nil else { return }
                var state = state
                state.headers["Cookie"] = cookie
                state.partPath = item.partFile.path
                state.destination = item.file.path
                self.run(item, state)
            }
        }
        changed()
    }

    private func run(_ item: Download, _ state: HTTPTransfer.State) {
        let store = item.store
        let transfer = HTTPTransfer(state: state, connections: AppSettings.shared.downloadConnections, limiter: nil) { url, done in
            DispatchQueue.main.async {
                guard let store else { return done(nil) }
                DownloadRequest.cookieHeader(for: url, store: store, done: done)
            }
        }
        item.transfer = transfer
        item.received = transfer.received
        item.total = state.total
        if item.waitingWebKit != nil {
            transfer.mustConfirm = true
            transfer.onConfirmed = { [weak item] in
                MainActor.assumeIsolated {
                    guard let item, let waiting = item.waitingWebKit else { return }
                    item.waitingWebKit = nil
                    waiting.carryOn(false)
                }
            }
        }
        transfer.onProgressUpdate = { [weak item, weak transfer] update in
            MainActor.assumeIsolated {
                guard let item, item.transfer === transfer else { return }
                item.received = update.received
                item.total = update.total
                item.connections = update.connections
            }
        }
        transfer.onFinish = { [weak self, weak item, weak transfer] result in
            MainActor.assumeIsolated {
                guard let self, let item, let transfer, item.transfer === transfer else { return }
                item.transferState = transfer.snapshot()
                item.transfer = nil
                item.connections = 0
                switch result {
                case .success: self.arrived(item)
                case .failure where item.waitingWebKit != nil: self.handBack(item)
                case .failure(let error): self.failed(item, error)
                }
            }
        }
        transfer.start()
        sample()
        LongDownloads.ask(for: item)
    }

    /// The engine can't do this one after all: WebKit's download carries on.
    private func handBack(_ item: Download) {
        guard let waiting = item.waitingWebKit else { return }
        item.waitingWebKit = nil
        item.starts += 1
        item.transfer?.onFinish = nil
        item.transfer?.cancel()
        item.transfer = nil
        item.transferState = nil
        item.received = 0
        try? FileManager.default.removeItem(at: item.partFile)
        attach(waiting.download, to: item)
        waiting.carryOn(true)
        changed()
    }

    // MARK: Endings

    /// All of it is there: it goes to Tuff's folder.
    func arrived(_ item: Download) {
        let files = FileManager.default
        do {
            // The engine has moved it already.
            if files.fileExists(atPath: item.partFile.path) { try files.moveItem(at: item.partFile, to: item.file) }
        } catch { return failed(item, error) }
        item.transferState = nil
        item.resumeData = nil
        item.webKit = nil
        item.progress = nil
        item.bytesPerSecond = 0
        item.handedOver = false
        item.interrupted = false
        item.state = .finished
        if let size = (try? files.attributesOfItem(atPath: item.file.path))?[.size] as? Int64 {
            item.received = size
            item.total = size
        }
        Browser.main?.tell("checkmark.circle", "Downloaded \(item.name)") { Browser.main?.openSettings(to: .downloads) }
        changed()
    }

    func failed(_ item: Download, _ error: Error) {
        item.webKit = nil
        item.progress = nil
        item.bytesPerSecond = 0
        item.connections = 0
        // iOS stops connections of an app that isn't open.
        if UIApplication.shared.applicationState == .background, item.transferState != nil || item.resumeData != nil {
            item.state = .paused
            item.interrupted = true
        } else {
            item.state = .failed(error.localizedDescription)
            Browser.main?.tell("exclamationmark.triangle", "Couldn’t download \(item.name)") { Browser.main?.openSettings(to: .downloads) }
        }
        changed()
    }

    // MARK: The user's

    func pause(_ item: Download) {
        guard item.state == .running else { return }
        item.starts += 1
        item.state = .paused
        item.interrupted = false
        item.bytesPerSecond = 0
        if let waiting = item.waitingWebKit {
            item.waitingWebKit = nil
            waiting.carryOn(false)
        }
        stopEngine(item)
        BackgroundDownloads.shared.cancel(item)
        if let download = item.webKit {
            item.webKit = nil
            item.progress = nil
            download.cancel { data in
                MainActor.assumeIsolated {
                    item.resumeData = data
                    self.changed()
                }
            }
        }
        changed()
    }

    private func stopEngine(_ item: Download) {
        guard let transfer = item.transfer else { return }
        transfer.pause()
        item.transferState = transfer.snapshot()
        item.transfer = nil
        item.connections = 0
    }

    /// Goes on with one that was paused or failed, from where it was if the server allows that.
    func resume(_ item: Download) {
        guard item.state != .running, item.state != .finished else { return }
        if let state = item.transferState { return startEngine(item, state) }
        guard let store = item.store ?? Browser.main?.dataStore(profile: item.profileID) else { return }
        item.state = .running
        item.interrupted = false
        // Its tab may be long gone; WebKit wants a web view with the same website data.
        let view = WKWebView(frame: .zero, configuration: WebEngine.makeConfiguration(store: store))
        let began: @MainActor @Sendable (WKDownload) -> Void = { download in
            _ = view
            guard item.state == .running else { return download.cancel { _ in } }
            self.attach(download, to: item)
            self.sample()
        }
        if let data = item.resumeData {
            view.resumeDownload(fromResumeData: data, completionHandler: began)
        } else if let url = item.url {
            try? FileManager.default.removeItem(at: item.partFile)
            view.startDownload(using: URLRequest(url: url), completionHandler: began)
        } else {
            item.state = .failed("The page it came from has gone")
        }
        changed()
    }

    /// Takes it off the list, with its file if `deletingFile`. What isn't finished goes altogether.
    func remove(_ item: Download, deletingFile: Bool) {
        pause(item)
        if item.isUnfinished { try? FileManager.default.removeItem(at: item.partFile) } else if deletingFile { try? FileManager.default.removeItem(at: item.file) }
        items.removeAll { $0 === item }
        changed()
    }

    /// An extension called it off: it stays on the list, as one that didn't arrive.
    func cancel(_ item: Download) {
        pause(item)
        try? FileManager.default.removeItem(at: item.partFile)
        item.transferState = nil
        item.resumeData = nil
        item.state = .failed("Cancelled")
        changed()
    }

    func clearFinished() {
        items.removeAll { $0.state == .finished }
        changed()
    }

    // MARK: Leaving Tuff and coming back

    /// Tuff isn't open any more. iOS gives it a little longer; then it stops, unless it agreed to a long download
    /// (`LongDownloads`), and iOS fetches the rest itself.
    func enteredBackground() {
        saveNow()
        guard !running.isEmpty, !LongDownloads.isRunning else { return }
        var work = UIBackgroundTaskIdentifier.invalid
        let finish = { @MainActor in
            guard work != .invalid else { return }
            if UIApplication.shared.applicationState == .background { self.handOver() }
            UIApplication.shared.endBackgroundTask(work)
            work = .invalid
        }
        work = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { finish() } }
        Task {
            let end = Date(timeIntervalSinceNow: 20)
            while Date() < end, !running.isEmpty, UIApplication.shared.applicationState == .background { try? await Task.sleep(for: .seconds(0.5)) }
            finish()
        }
    }

    func handOver() {
        for item in running where item.transfer != nil && item.waitingWebKit == nil {
            stopEngine(item)
            item.handedOver = BackgroundDownloads.shared.fetchRest(of: item)
            if !item.handedOver { suspend(item) }
        }
        saveNow()
    }

    /// Stopped for now, to go on when Tuff is back.
    func suspend(_ item: Download) {
        stopEngine(item)
        item.state = .paused
        item.interrupted = true
    }

    func enteringForeground() {
        BackgroundDownloads.shared.takeBack(items.filter(\.handedOver))
        for item in items where item.interrupted { resume(item) }
        sample()
    }

    /// iOS has brought what it could of the rest.
    func backgroundEnded(_ item: Download) {
        item.handedOver = false
        guard item.state == .running, let state = item.transferState else { return }
        if state.segments.allSatisfy(\.done) { return arrived(item) }
        item.state = .paused
        item.interrupted = true
        if UIApplication.shared.applicationState != .background { resume(item) }
        changed()
    }

    // MARK: Speed, and the list on disk

    private func sample() {
        guard sampling == nil else { return }
        sampling = Task {
            for item in running { item.lastReceived = item.received }
            while !running.isEmpty {
                try? await Task.sleep(for: .seconds(1))
                for item in running {
                    let now = Double(max(0, item.received - item.lastReceived))
                    item.lastReceived = item.received
                    item.bytesPerSecond = item.bytesPerSecond == 0 ? now : item.bytesPerSecond * 0.7 + now * 0.3
                }
                LongDownloads.report()
            }
            LongDownloads.report()
            sampling = nil
        }
    }

    func changed() {
        ExtensionDownloads.shared.listChanged()
        saver.schedule { [weak self] in MainActor.assumeIsolated { self?.saveNow() } }
    }

    func saveNow() {
        guard NSClassFromString("XCTestCase") == nil, let data = try? JSONEncoder().encode(items.filter { !$0.isPrivate }.map(\.record)) else { return }
        DataFile.write(data, to: Self.listFile, item: .downloads)
    }
}

extension Downloads: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        guard let item = item(of: download) else { return completionHandler(nil) }
        // An error page isn't the file.
        if let code = (response as? HTTPURLResponse)?.statusCode, code >= 400 {
            completionHandler(nil)
            return failed(item, TransferError(errorDescription: code == 404 ? "The file isn’t there" : "The site refused (\(code))"))
        }
        // Tried again, it keeps its name.
        if item.total < 0 || item.name.isEmpty {
            if item.replacesFile, let name = item.askedName {
                try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name))
            }
            item.name = freeName(item.askedName ?? suggestedFilename, for: item)
        }
        item.url = response.url ?? item.url
        item.total = response.expectedContentLength
        changed()
        Browser.main?.tell("arrow.down.circle", "Downloading \(item.name)") { Browser.main?.openSettings(to: .downloads) }
        guard var state = engineState(download, response, item) else { return completionHandler(item.partFile) }
        // WebKit's waits until the engine has shown it gets the same file: a link may work only once, or need a
        // sign-in only WebKit has.
        item.webKit = nil
        item.progress = nil
        item.waitingWebKit = (download, { completionHandler($0 ? item.partFile : nil) })
        Task {
            if let agent = try? await download.webView?.evaluateJavaScript("navigator.userAgent") as? String { state.headers["User-Agent"] = agent }
            guard item.waitingWebKit?.download === download, item.state == .running else { return }
            self.startEngine(item, state)
        }
        Task {
            try? await Task.sleep(for: .seconds(Self.handoffWait))
            if item.waitingWebKit?.download === download { self.handBack(item) }
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(of: download), item.webKit === download else { return }
        arrived(item)
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        guard let item = item(of: download), item.webKit === download else { return }
        item.resumeData = resumeData
        failed(item, error)
    }
}
