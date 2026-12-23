import AppKit
import WebKit

/// Pushes native-API events (`history.onVisited`, `downloads.onCreated`, `notifications.onClicked`, …)
/// into extensions. WebKit has no public way to run script in an extension's background context, so
/// each listening extension gets a tiny always-alive relay page of its own; Tuff scripts that page to
/// call `chrome.runtime.sendMessage`, which is a wake event for the service worker. The compatibility
/// shim receives the message and dispatches it to the event's registered listeners.
///
/// Extensions subscribe (via the shim) when they add their first listener for an event, so Tuff only
/// creates relays and wakes workers for extensions that actually listen.
final class ExtensionEventPush {
    static let shared = ExtensionEventPush()

    /// extension id -> the events it has listeners for.
    private var subscriptions: [String: Set<String>] = [:]
    /// Persisted subscriptions from previous launches so pushed events can wake a deferred worker.
    private var savedSubscriptions: [String: Set<String>] = [:]
    private let subscriptionsFile = Paths.appSupport.appendingPathComponent("extension-event-subscriptions.json")
    private let saver = Debouncer(delay: 1)
    /// extension id -> its relay page.
    private var relays: [String: EventRelay] = [:]
    /// extension id -> events waiting for it to listen (see `emitWhenListening`).
    private var held: [String: [(event: String, args: [Any], extra: [String: Any])]] = [:]

    private init() {
        let decoded = DataFile.load([String: [String]].self, from: subscriptionsFile).value ?? [:]
        for (id, events) in decoded where !events.isEmpty {
            savedSubscriptions[id] = Set(events)
        }
    }

    func savedEvents(for id: String) -> Set<String>? { savedSubscriptions[id] }

    func restoreSavedEvents(_ events: Set<String>?, for id: String) {
        savedSubscriptions[id] = events
        persistSubscriptions()
    }

    /// Drops what an extension subscribed to in earlier runs: it was uninstalled, or updated and
    /// its new worker says again what it listens for when it starts (as on a first install).
    /// Otherwise a listener an update took out would wake the worker for that event forever.
    func forgetSavedSubscriptions(_ extensionID: String) {
        guard savedSubscriptions.removeValue(forKey: extensionID) != nil else { return }
        persistSubscriptions()
    }

    /// Restores an extension's saved event subscriptions when it loads, without starting its relay
    /// or background worker until an event actually arrives (or background load runs after first paint).
    func extensionLoaded(_ extensionID: String, context: WKWebExtensionContext) {
        guard let events = savedSubscriptions[extensionID], !events.isEmpty else { return }
        subscriptions[extensionID, default: []].formUnion(events)
        for event in events {
            startMonitorIfNeeded(event: event, extensionID: extensionID, context: context)
        }
    }

    private func startMonitorIfNeeded(event: String, extensionID: String, context: WKWebExtensionContext) {
        if event == "idle.onStateChanged" { ExtensionSystem.shared.startIdleMonitoring() }
        if event.hasPrefix("system.storage.") { ExtensionSystem.shared.startVolumeMonitoring() }
        if event == "system.display.onDisplayChanged" { ExtensionSystem.shared.startDisplayMonitoring() }
        if event.hasPrefix("captivePortal.") { ExtensionCaptivePortal.shared.startMonitoring() }
        if event == "notifications.onPermissionLevelChanged" { ExtensionNotifications.shared.startPermissionMonitoring() }
        if event == "menus.onShown" { ExtensionMenus.shared.startMonitoring() }
        if event == "storage.managed.onChanged" {
            ExtensionManagedStorage.shared.startMonitoring(extensionID: extensionID, manifest: context.webExtension.manifest)
        }
        if event == ExtensionDNR.debugEvent {
            ExtensionDNR.shared.updateDebugMonitoring()
        }
        if event.hasPrefix("gcm.") || event.hasPrefix("instanceID.") {
            ExtensionGCM.shared.startListeningIfNeeded()
        }
        if event.hasPrefix("bookmarks.") { _ = ExtensionBookmarks.shared }
    }

    private func relay(for extensionID: String) -> EventRelay? {
        if let existing = relays[extensionID] { return existing }
        guard let context = ExtensionManager.shared.contexts[extensionID] else { return nil }
        ExtensionManager.shared.ensureBackgroundLoaded(extensionID)
        let url = context.baseURL.appendingPathComponent(ExtensionCompat.eventRelayPage)
        let created = EventRelay(configuration: context.webViewConfiguration, url: url)
        relays[extensionID] = created
        return created
    }

    private func persistSubscriptions() {
        let snapshot = savedSubscriptions.mapValues { $0.sorted() }.filter { !$0.value.isEmpty }
        let file = subscriptionsFile
        saver.schedule {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }

    func subscribe(extensionID: String, event: String, context: WKWebExtensionContext) {
        let inserted = subscriptions[extensionID, default: []].insert(event).inserted
        if inserted || savedSubscriptions[extensionID]?.contains(event) != true {
            savedSubscriptions[extensionID, default: []].insert(event)
            persistSubscriptions()
        }
        startMonitorIfNeeded(event: event, extensionID: extensionID, context: context)
        if relays[extensionID] == nil {
            let url = context.baseURL.appendingPathComponent(ExtensionCompat.eventRelayPage)
            relays[extensionID] = EventRelay(configuration: context.webViewConfiguration, url: url)
        }
        if event == ExtensionDeclarativeContent.applyEvent { ExtensionDeclarativeContent.shared.listenerAdded(extensionID: extensionID) }
        if let waiting = held[extensionID]?.filter({ $0.event == event }), !waiting.isEmpty {
            held[extensionID]?.removeAll { $0.event == event }
            for item in waiting where allows(extensionID, event) { relays[extensionID]?.send(event: event, args: item.args, extra: item.extra) }
        }
    }

    func unsubscribe(extensionID: String, event: String) {
        subscriptions[extensionID]?.remove(event)
        if savedSubscriptions[extensionID]?.remove(event) != nil {
            if savedSubscriptions[extensionID]?.isEmpty == true { savedSubscriptions.removeValue(forKey: extensionID) }
            persistSubscriptions()
        }
        if event == ExtensionDNR.debugEvent {
            ExtensionDNR.shared.updateDebugMonitoring()
        }
    }

    /// Whether any extension listens for one of `events`, so the work of producing them can be skipped.
    func isListening(to events: Set<String>) -> Bool {
        subscriptions.values.contains { !$0.isDisjoint(with: events) }
    }

    func isListening(extensionID: String, to event: String) -> Bool {
        subscriptions[extensionID]?.contains(event) == true
    }

    func listeners(for event: String) -> Set<String> {
        var matched = Set<String>()
        for (id, events) in subscriptions where events.contains(event) && allows(id, event) {
            matched.insert(id)
        }
        return matched
    }

    /// Sends an event to every extension listening for it. `extra` asks the shim to fill
    /// something in first (`groupWindow`: the window id of the tab group in the first argument).
    private func allows(_ id: String, _ event: String) -> Bool {
        guard let context = ExtensionManager.shared.contexts[id] else { return false }
        guard let permission = ExtensionAPIPermissions.event(event) else { return true }
        return ExtensionAPIPermissions.granted(permission, in: context.currentPermissions)
    }

    func emit(_ event: String, args: [Any], extra: [String: Any] = [:]) {
        for (id, events) in subscriptions where events.contains(event) && allows(id, event) {
            relay(for: id)?.send(event: event, args: args, extra: extra)
        }
    }

    /// Sends an event about a tab to the extensions that listen and that `allowed` lets see it.
    /// Extensions name tabs by WebKit's ids, which Tuff doesn't know, so the tabs are passed by
    /// their index in the window (`tabs`: field of the first argument → tab) and the shim fills
    /// in the matching ids. Incognito tabs never reach extensions.
    func emit(_ event: String, details: [String: Any], tabs: [String: Tab], allowed: (WKWebExtensionContext) -> Bool = { _ in true }) {
        guard tabs.values.allSatisfy({ $0.browser === BrowserState.shared && !($0.browser?.isPrivate ?? true) }) else { return }
        let all = BrowserState.shared.allTabs
        var indexes: [String: Int] = [:]
        for (field, tab) in tabs {
            guard let index = all.firstIndex(where: { $0 === tab }) else { return }
            indexes[field] = index
        }
        for (id, events) in subscriptions where events.contains(event) {
            guard allows(id, event), let context = ExtensionManager.shared.contexts[id], allowed(context) else { continue }
            relay(for: id)?.send(event: event, args: [details], extra: ["tabs": indexes])
        }
    }

    /// Sends a tab event to one extension, if it listens; returns whether it was sent. The tab
    /// travels as in `emit(_:details:tabs:allowed:)`.
    @discardableResult
    func emit(_ event: String, details: [String: Any], tab: Tab, to extensionID: String) -> Bool {
        guard tab.browser === BrowserState.shared, !(tab.browser?.isPrivate ?? true),
              let index = BrowserState.shared.allTabs.firstIndex(where: { $0 === tab }),
              subscriptions[extensionID]?.contains(event) == true, allows(extensionID, event),
              let relay = relay(for: extensionID) else { return false }
        relay.send(event: event, args: [details], extra: ["tabs": ["tabId": index]])
        return true
    }

    /// Notifies extensions listening to `tabs.onUpdated` that a tab's `favIconUrl` resolved or
    /// changed. Only delivered to extensions permitted to see that tab's URL (`tabs` permission or
    /// host/activeTab access). Incognito tabs are never pushed.
    func emitFavIconUpdated(_ tab: Tab, favIconURL: String) {
        guard tab.browser === BrowserState.shared, !(tab.browser?.isPrivate ?? true) else { return }
        let event = "tabs.onFavIconUpdated"
        let listening = listeners(for: event)
        guard !listening.isEmpty,
              let index = BrowserState.shared.allTabs.firstIndex(where: { $0 === tab }),
              let pageURL = tab.webView?.url ?? tab.url else { return }
        for id in listening {
            guard let context = ExtensionManager.shared.contexts[id],
                  context.currentPermissions.contains(.tabs) || context.hasAccess(to: pageURL, in: tab) else { continue }
            relay(for: id)?.send(event: event, args: [favIconURL], extra: ["favIconTabIndex": index])
        }
    }

    /// Sends a window event; the shim passes the listener the window as `windows.getLastFocused`
    /// reports it (Tuff has the one).
    func emitWindowEvent(_ event: String) {
        for (id, events) in subscriptions where events.contains(event) && allows(id, event) {
            relay(for: id)?.send(event: event, args: [], extra: ["window": true])
        }
    }

    /// Sends an event to one extension (e.g. a notification click to its owner), if it listens.
    func emit(_ event: String, args: [Any], extra: [String: Any] = [:], to extensionID: String) {
        guard subscriptions[extensionID]?.contains(event) == true, allows(extensionID, event) else { return }
        relay(for: extensionID)?.send(event: event, args: args, extra: extra)
    }

    /// Sends an event to one extension once it listens: straight away if it already does, or when
    /// it adds its first listener. For an event that belongs to the extension's start
    /// (`runtime.onInstalled`), which comes before its worker has run.
    func emitWhenListening(_ event: String, args: [Any], to extensionID: String, extra: [String: Any] = [:]) {
        if subscriptions[extensionID]?.contains(event) == true {
            emit(event, args: args, extra: extra, to: extensionID)
        } else {
            var queue = held[extensionID, default: []]
            queue.append((event, args, extra))
            // An extension that never listens mustn't collect events forever.
            if queue.count > Self.heldLimit { queue.removeFirst(queue.count - Self.heldLimit) }
            held[extensionID] = queue
        }
    }

    static let heldLimit = 100

    /// Takes held events that no longer mean anything (a message that timed out, a port whose
    /// page closed) out of an extension's queue.
    func dropHeld(extensionID: String, where stale: ((event: String, args: [Any], extra: [String: Any])) -> Bool) {
        held[extensionID]?.removeAll(where: stale)
        if held[extensionID]?.isEmpty == true { held[extensionID] = nil }
    }

    func heldCount(for extensionID: String) -> Int { held[extensionID]?.count ?? 0 }

    func extensionUnloaded(_ id: String) {
        held.removeValue(forKey: id)
        subscriptions.removeValue(forKey: id)
        relays.removeValue(forKey: id)?.stop()
    }
}

/// A hidden, never-throttled extension page used only as a place to run `chrome.runtime.sendMessage`.
private final class EventRelay: NSObject, WKNavigationDelegate {
    private static let pendingLimit = 100
    private static let idleInterval: TimeInterval = 120

    private var webView: WKWebView?
    private let configuration: WKWebViewConfiguration?
    private let url: URL
    private let relayID = UUID().uuidString
    private var nextMessageID = 1
    private var pending: [[String: Any]] = []
    private var ready = false
    private var sending = false
    private var generation = 0
    private var idleTimer: DispatchSourceTimer?

    init(configuration: WKWebViewConfiguration?, url: URL) {
        self.configuration = configuration.map(ExtensionManager.hiddenPageConfiguration)
        self.url = url
        super.init()
        start()
    }

    private func start() {
        guard webView == nil, let configuration else { return }
        cancelIdleTimer()
        ready = false
        sending = false
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
        view.navigationDelegate = self
        webView = view
        view.load(URLRequest(url: url))
        scheduleIdleTimer()
    }

    func send(event: String, args: [Any], extra: [String: Any] = [:]) {
        guard configuration != nil else { return }
        start()
        cancelIdleTimer()
        var message: [String: Any] = [
            "__tuffEvent": event, "args": args, "__tuffDelivery": relayID + ":\(nextMessageID)",
        ]
        nextMessageID += 1
        message.merge(extra) { a, _ in a }
        pending.append(message)
        let overflow = pending.count - Self.pendingLimit
        if overflow > 0 {
            let firstWaiting = sending ? 1 : 0
            pending.removeSubrange(firstWaiting..<(firstWaiting + overflow))
        }
        deliverNext()
    }

    private func deliverNext() {
        guard ready, !sending, !pending.isEmpty, let webView else {
            scheduleIdleTimer()
            return
        }
        let message = pending[0]
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let json = String(data: data, encoding: .utf8) else {
            pending.removeFirst()
            deliverNext()
            return
        }
        sending = true
        cancelIdleTimer()
        let generation = self.generation
        // Ends in `void 0`: the script's value would otherwise be sendMessage's promise, which
        // evaluateJavaScript can't return and reports as an error (resending the same event forever).
        webView.evaluateJavaScript("try { chrome.runtime.sendMessage(\(json)); } catch (e) {} void 0;") { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.sending = false
                guard error == nil else {
                    self.ready = false
                    self.webView?.reload()
                    return
                }
                if !self.pending.isEmpty { self.pending.removeFirst() }
                self.deliverNext()
            }
        }
    }

    private func scheduleIdleTimer() {
        guard idleTimer == nil, webView != nil, pending.isEmpty, !sending else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.idleInterval)
        timer.setEventHandler { [weak self] in self?.tearDownIdle() }
        idleTimer = timer
        timer.resume()
    }

    private func cancelIdleTimer() {
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func tearDownIdle() {
        guard pending.isEmpty, !sending else { return }
        cancelIdleTimer()
        generation += 1
        ready = false
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        ready = true
        sending = false
        deliverNext()
    }

    func stop() {
        cancelIdleTimer()
        generation += 1
        ready = false
        sending = false
        pending.removeAll()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        cancelIdleTimer()
        generation += 1
        ready = false
        sending = false
        webView.load(URLRequest(url: url))
    }
}