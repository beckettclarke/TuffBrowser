import UserNotifications
import WebKit

/// What Tuff does as extensions start to listen to events it sends them (`ExtensionEventPush`).
enum ExtensionEventHost {
    static func subscribed(to event: String, extensionID: String, context: WKWebExtensionContext) {
        if event == "notifications.onPermissionLevelChanged" { ExtensionNotifications.shared.startPermissionMonitoring() }
        if event == "idle.onStateChanged" { MainActor.assumeIsolated { ExtensionPresence.shared.startMonitoring() } }
        if ExtensionDownloads.events.contains(event) { MainActor.assumeIsolated { ExtensionDownloads.shared.startMonitoring() } }
        if event.hasPrefix("bookmarks.") { _ = ExtensionBookmarks.shared }
    }
    static func listenerAdded(for event: String, extensionID: String) {}
    static func unsubscribed(from event: String) {}

    /// A tab's place among the ordinary ones, which is how the shim is told of it. An Incognito tab has none.
    static func index(of tab: any WKWebExtensionTab) -> Int? {
        MainActor.assumeIsolated {
            guard let tab = (tab as? ExtensionTab)?.tab, !tab.isPrivate else { return nil }
            return ExtensionManager.shared.window.tabs.firstIndex { $0 === tab }
        }
    }

    static func index(of webView: WKWebView) -> Int? {
        MainActor.assumeIsolated { ExtensionManager.shared.window.tabs.firstIndex { $0.loadedWebView === webView } }
    }

    static func isSidePanel(_ webView: WKWebView, of extensionID: String) -> Bool {
        MainActor.assumeIsolated { ExtensionSidePanel.shared.pages(of: extensionID).contains { $0.webView === webView } }
    }

    static func page(at index: Any?) throws -> ExtensionTargetPage {
        try MainActor.assumeIsolated {
            let tab = try ExtensionAPIBridge.shared.tab(index)
            return ExtensionTargetPage(webView: tab.loadedWebView, addresses: [tab.loadedWebView?.url, tab.url].compactMap { $0 }, tab: tab.extensionTab)
        }
    }

    static var webPages: [ExtensionTargetPage] {
        MainActor.assumeIsolated {
            ExtensionManager.shared.window.tabs.filter { !$0.isPrivate && $0.loadedWebView != nil && $0.hostExtension == nil }
                .map { ExtensionTargetPage(webView: $0.loadedWebView, addresses: [], tab: $0.extensionTab) }
        }
    }

    static var bookmarksProfileID: UUID? { MainActor.assumeIsolated { ExtensionManager.shared.browser?.shownProfileID } }
    static let notificationSettingsName = "Settings › Notifications › Tuff"
    static func answered(_ response: UNNotificationResponse) -> Bool { false }
}

/// Nothing to add here: workers run as pages (`ExtensionCompat.runWorkerInPage`), and iOS shows apps no devices.
enum ExtensionShimHost {
    static let workerScript = ""
}
