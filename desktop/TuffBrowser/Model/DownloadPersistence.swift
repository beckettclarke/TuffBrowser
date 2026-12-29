import AppKit
import WebKit

/// The downloads list survives relaunches, and a stopped or failed download can be retried —
/// resumed from where it stopped when WebKit kept the data to do so.
extension DownloadManager {
    struct Saved: Codable {
        var filename: String
        var destination: URL?
        var url: URL?
        var finished: Bool
        var reason: String?
        var bytesReceived: Int64
        var totalBytes: Int64
        var startedAt: Date
        var finishedAt: Date?
        var resumeData: Data?
        /// The multi-connection engine's ranges, to carry on after a relaunch.
        var transfer: HTTPTransfer.State?
        /// The temporary file a download replacing an existing one writes to (`partialFile`).
        var partialFile: URL?
        /// Whether what `resumeData` carries on from is at `destination` itself. Nil in lists
        /// saved by older versions, which couldn't tell; their destination is then never deleted.
        var incompleteAtDestination: Bool?
        /// False for a download whose request Retry can't repeat (`DownloadItem.retryable`).
        var retryable: Bool?
        /// `DownloadItem.profileID`.
        var profile: UUID?
    }

    private static let file = Paths.appSupport.appendingPathComponent("downloads.json")
    private static let saveLimit = 100
    private static let saver = Debouncer(delay: 1)
    private static let persistenceQueue = DispatchQueue(label: "tuff.downloads-save", qos: .utility)
    private static let inlineURLPersistLimit = 64 * 1024

    /// The list is kept only while history is: not with "Save history" off, and not past a
    /// quit when history is cleared on quit.
    private static var keepsList: Bool {
        let privacy = AppSettings.shared.privacy
        return privacy.saveHistory && !privacy.clearHistoryOnQuit
    }

    func loadSaved() {
        guard Self.keepsList else { return }
        Self.persistenceQueue.async { [weak self] in
            guard let decoded = DataFile.loadList(Saved.self, from: Self.file).value else { return }
            var droppedInlineURL = false
            let saved = decoded.map { entry in
                var entry = entry
                let fields = Self.persistenceFields(url: entry.url, retryable: entry.retryable ?? true)
                droppedInlineURL = droppedInlineURL || fields.url != entry.url
                entry.url = fields.url
                entry.retryable = fields.retryable ? nil : false
                return entry
            }
            let destinationsExist = saved.map { entry in
                entry.destination.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            }
            DispatchQueue.main.async {
                guard let self, Self.keepsList else { return }
                let restored = saved.enumerated().map { index, entry in
                    let item = DownloadItem(filename: entry.filename)
                    item.destination = entry.destination
                    item.url = entry.url
                    item.bytesReceived = entry.bytesReceived
                    item.totalBytes = entry.totalBytes
                    item.startedAt = entry.startedAt
                    item.finishedAt = entry.finishedAt
                    item.resumeData = entry.resumeData
                    item.transferState = entry.transfer
                    item.partialFile = entry.partialFile
                    item.incompleteAtDestination = entry.incompleteAtDestination ?? false
                    item.retryable = entry.retryable ?? true
                    item.profileID = entry.profile
                    item.chromeID = self.reserveChromeID()
                    if entry.finished {
                        let exists = destinationsExist[index]
                        item.state = exists ? .finished : .failed("Moved or deleted")
                        item.fraction = exists ? 1 : 0
                    } else {
                        // A saved queue has no active transfer left to advance it.
                        item.state = .failed(entry.reason == DownloadItem.queuedReason ? "Paused when Tuff quit" : entry.reason ?? "Failed")
                    }
                    return item
                }
                // A download can start while the old list is being decoded; don't replace it.
                self.items.append(contentsOf: restored)
                restored.forEach { ExtensionDownloads.shared.observed($0) }
                if droppedInlineURL { self.scheduleSave() }
            }
        }
    }

    func scheduleSave() {
        Self.saver.schedule { [weak self] in self?.saveNow() }
    }

    static func persistenceFields(url: URL?, retryable: Bool) -> (url: URL?, retryable: Bool) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "data" || scheme == "blob",
              url.absoluteString.utf8.count > inlineURLPersistLimit else { return (url, retryable) }
        return (nil, false)
    }

    /// Limit the history, but keep the information needed to finish older downloads.
    static func itemsToSave(_ items: [DownloadItem]) -> [DownloadItem] {
        var remaining = saveLimit
        return items.filter { item in
            guard !item.isPrivate else { return false }
            if !item.isClearable || item.resumeData != nil || item.transferState?.partPath != nil { return true }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }

    /// Writes the list. Snapshots come from the main thread; JSON encoding and disk I/O use a
    /// serial utility queue. At quit the final write waits, after any writes already queued.
    func saveNow(quitting: Bool = false) {
        Self.saver.cancel()
        guard Self.keepsList else {
            let remove = { _ = try? FileManager.default.removeItem(at: Self.file) }
            if quitting { Self.persistenceQueue.sync(execute: remove) } else { Self.persistenceQueue.async(execute: remove) }
            return
        }
        let list: [Saved] = Self.itemsToSave(items).compactMap { item in
            let fields = Self.persistenceFields(url: item.url, retryable: item.retryable)
            let retryable = fields.retryable ? nil : false
            switch item.state {
            case .running:
                // The engine's ranges are worth keeping at any time: a crash can resume from them.
                guard quitting || item.transfer != nil else { return nil }
                return Saved(
                    filename: item.filename, destination: item.destination, url: fields.url, finished: false,
                    reason: "Paused when Tuff quit", bytesReceived: item.bytesReceived, totalBytes: item.totalBytes,
                    startedAt: item.startedAt, finishedAt: nil, resumeData: nil, transfer: item.transfer?.snapshot() ?? item.transferState,
                    retryable: retryable, profile: item.profileID
                )
            case .finished, .failed:
                var reason: String?
                if case .failed(let why) = item.state { reason = why }
                return Saved(
                    filename: item.filename, destination: item.destination, url: fields.url, finished: item.state == .finished,
                    reason: reason, bytesReceived: item.bytesReceived, totalBytes: item.totalBytes,
                    startedAt: item.startedAt, finishedAt: item.finishedAt, resumeData: item.resumeData,
                    transfer: item.state == .finished ? nil : item.transferState,
                    partialFile: item.state == .finished ? nil : item.partialFile,
                    incompleteAtDestination: item.resumeData == nil ? nil : item.partialFile == nil && item.incompleteAtDestination,
                    retryable: retryable, profile: item.profileID
                )
            }
        }
        let write = {
            guard let data = try? JSONEncoder().encode(list) else { return }
            try? data.write(to: Self.file, options: .atomic)
        }
        if quitting { Self.persistenceQueue.sync(execute: write) } else { Self.persistenceQueue.async(execute: write) }
    }

    /// Stops every running download for quitting, keeping what WebKit hands back so each can
    /// carry on from where it was next time (Retry in the list). Calls back once all have
    /// stopped, or after a few seconds whatever happens.
    func pauseAllForQuit(then done: @escaping () -> Void) {
        // Freeing a slot must not start another download on the way out.
        for item in items where item.transfer != nil || item.startPending || item.isQueued {
            pause(item, startNext: false)
            item.state = .failed("Paused when Tuff quit")
        }
        let running = items.filter { $0.state == .running && $0.download != nil }
        guard !running.isEmpty else { done(); return }
        var called = false
        let finish = {
            guard !called else { return }
            called = true
            done()
        }
        let group = DispatchGroup()
        for item in running {
            guard let download = item.download else { continue }
            group.enter()
            flushDownloadProgress(item)
            item.download = nil
            item.observation = nil
            download.cancel { data in
                DispatchQueue.main.async {
                    item.resumeData = data
                    item.state = .failed("Paused when Tuff quit")
                    group.leave()
                }
            }
        }
        group.notify(queue: .main, execute: finish)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: finish)
    }

    // MARK: Retry / resume

    /// Starts a stopped or failed download again: from where it stopped if WebKit kept resume
    /// data, else from the start (with the website data it was first made with).
    func retry(_ item: DownloadItem) {
        guard item.state != .running else { return }
        if resumeTransfer(item) { bumpPulse(isPrivate: item.isPrivate); return }
        guard let store = store(for: item) else {
            item.state = .failed(DownloadItem.incognitoClosedReason)
            bumpPulse(isPrivate: item.isPrivate)
            return
        }
        let key = ObjectIdentifier(store)
        let view = Self.helperWebView(for: store)
        if let data = item.resumeData {
            item.state = .running
            Self.pendingHelperStarts[key, default: 0] += 1
            view.resumeDownload(fromResumeData: data) { [weak self, weak item] download in
                Self.decrementPendingHelperStart(key)
                guard let self, let item else { self?.releaseIdleHelpers(); return }
                self.attach(download, to: item)
            }
        } else if let url = item.url, item.retryable {
            Self.discardIncompleteFile(item)
            item.destination = nil
            item.fraction = 0
            item.bytesReceived = 0
            item.state = .running
            item.startedAt = Date()
            Self.pendingHelperStarts[key, default: 0] += 1
            view.startDownload(using: URLRequest(url: url)) { [weak self, weak item] download in
                Self.decrementPendingHelperStart(key)
                guard let self, let item else { self?.releaseIdleHelpers(); return }
                self.attach(download, to: item)
            }
        }
        bumpPulse(isPrivate: item.isPrivate)
    }

    /// The cookies a download uses when it starts again: those it was made with, never another
    /// window's. An Incognito download whose window's store is gone gets none (nil), and one
    /// from a deleted profile gets an empty store rather than another profile's cookies.
    func store(for item: DownloadItem) -> WKWebsiteDataStore? {
        if let store = item.dataStore { return store }
        if item.isPrivate { return nil }
        guard let id = item.profileID else { return BrowserState.shared.currentProfile.dataStore }
        if let profile = BrowserState.shared.profiles.first(where: { $0.id == id }) { return profile.dataStore }
        return Self.cookielessStore
    }

    private static let cookielessStore = WKWebsiteDataStore.nonPersistent()

    /// Whether Retry can do anything for this item.
    func canRetry(_ item: DownloadItem) -> Bool {
        guard case .failed = item.state else { return false }
        return item.resumeData != nil || item.transferState != nil
            || (item.retryable && item.url.map { ["http", "https"].contains($0.scheme?.lowercased() ?? "") } == true)
    }

    /// Hidden web views that start retried downloads, one per website data store.
    private static var helpers: [ObjectIdentifier: WKWebView] = [:]
    private static var pendingHelperStarts: [ObjectIdentifier: Int] = [:]

    private static func decrementPendingHelperStart(_ key: ObjectIdentifier) {
        let remaining = (pendingHelperStarts[key] ?? 1) - 1
        if remaining > 0 { pendingHelperStarts[key] = remaining } else { pendingHelperStarts.removeValue(forKey: key) }
    }

    private static func helperWebView(for store: WKWebsiteDataStore) -> WKWebView {
        if let view = helpers[ObjectIdentifier(store)] { return view }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.applicationNameForUserAgent = WebEngine.userAgentApplicationName
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
        helpers[ObjectIdentifier(store)] = view
        return view
    }

    /// Lets go of the hidden web views made for `stores`, so an Incognito store's data can be
    /// dropped, a deleted profile's store removed from disk, and idle helper processes reclaimed.
    /// One still starting or running a download is kept until the next call.
    func releaseHelpers(for stores: (WKWebsiteDataStore) -> Bool) {
        for (key, view) in Self.helpers {
            let store = view.configuration.websiteDataStore
            guard stores(store),
                  (Self.pendingHelperStarts[key] ?? 0) == 0,
                  !items.contains(where: { $0.state == .running && $0.dataStore === store }) else { continue }
            WebEngine.closeWebView(view)
            Self.helpers[key] = nil
        }
    }

    func releaseIdleHelpers() {
        releaseHelpers { _ in true }
    }

    /// Deletes the part-downloaded file a stopped download left behind for Resume (the list
    /// entry is being cleared, so nothing will resume it).
    static func discardIncompleteFile(_ item: DownloadItem) {
        if case .failed = item.state, let part = item.transferState?.partPath {
            try? FileManager.default.removeItem(atPath: part)
            item.transferState = nil
            return
        }
        guard case .failed = item.state, item.resumeData != nil else { return }
        if let partial = item.partialFile {
            try? FileManager.default.removeItem(at: partial)
            item.partialFile = nil
        } else if item.incompleteAtDestination, let destination = item.destination {
            // Only when the unfinished download itself is at the destination: a download that was
            // replacing a file keeps its part in `partialFile`, and the file there is the user's.
            try? FileManager.default.removeItem(at: destination)
        }
        item.resumeData = nil
    }
}
