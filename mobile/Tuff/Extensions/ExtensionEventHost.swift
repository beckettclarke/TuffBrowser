import WebKit

/// What Tuff does as extensions start to listen to events it sends them (`ExtensionEventPush`).
enum ExtensionEventHost {
    static func subscribed(to event: String, extensionID: String, context: WKWebExtensionContext) {}
    static func listenerAdded(for event: String, extensionID: String) {}
    static func unsubscribed(from event: String) {}

    /// A tab's place among the ordinary ones, which is how the shim is told of it. An Incognito tab has none.
    static func index(of tab: any WKWebExtensionTab) -> Int? {
        MainActor.assumeIsolated {
            guard let tab = (tab as? ExtensionTab)?.tab, !tab.isPrivate else { return nil }
            return ExtensionManager.shared.window.tabs.firstIndex { $0 === tab }
        }
    }
}
