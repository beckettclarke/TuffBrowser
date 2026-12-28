import UserNotifications
import WebKit

/// What the app does around `ExtensionEventPush`: it starts watching for what an extension begins to listen to.
enum ExtensionEventHost {
    static func subscribed(to event: String, extensionID: String, context: WKWebExtensionContext) {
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

    /// The extension's relay is up, and it's about to get what was held for it.
    static func listenerAdded(for event: String, extensionID: String) {
        if event == ExtensionDeclarativeContent.applyEvent { ExtensionDeclarativeContent.shared.listenerAdded(extensionID: extensionID) }
    }

    static func unsubscribed(from event: String) {
        if event == ExtensionDNR.debugEvent { ExtensionDNR.shared.updateDebugMonitoring() }
    }

    /// The tab's place in the main window, which is how the shim is told of tabs. Nil for any other window's: an
    /// Incognito tab never reaches an extension this way.
    static func index(of tab: any WKWebExtensionTab) -> Int? {
        guard let tab = tab as? Tab, tab.browser === BrowserState.shared, !(tab.browser?.isPrivate ?? true) else { return nil }
        return BrowserState.shared.allTabs.firstIndex { $0 === tab }
    }

    static func index(of webView: WKWebView) -> Int? {
        let all = BrowserState.shared.allTabs
        guard let index = all.firstIndex(where: { $0.webView === webView }), all[index].browser === BrowserState.shared,
              all[index].browser?.isPrivate == false else { return nil }
        return index
    }
    static func isSidePanel(_ webView: WKWebView, of extensionID: String) -> Bool {
        guard let panel = SidePanelManager.shared.host else { return false }
        return panel.extensionID == extensionID && panel.webView === webView
    }
    static func page(at index: Any?) throws -> ExtensionTargetPage { ExtensionTargetPage(try ExtensionFind.tab(index)) }
    static var webPages: [ExtensionTargetPage] {
        BrowserState.shared.allTabs.filter { index(of: $0) != nil && $0.webView != nil && $0.hostExtension == nil }.map { ExtensionTargetPage($0) }
    }

    static var bookmarksProfileID: UUID? { BrowserState.shared.bookmarksProfileID }
    static let notificationSettingsName = "System Settings › Notifications"

    /// A website's notification, which shares the one delegate the system allows.
    static func answered(_ response: UNNotificationResponse) -> Bool {
        guard WebNotifications.isWebNotification(response.notification.request.identifier) else { return false }
        MainActor.assumeIsolated { WebNotifications.shared.handle(response) }
        return true
    }
}

extension ExtensionTargetPage {
    init(_ tab: Tab) {
        self.init(webView: tab.webView, addresses: [tab.webView?.url, tab.url, tab.pendingURL].compactMap { $0 },
                  isOwn: InternalPage.isInternal, tab: tab)
    }
}
