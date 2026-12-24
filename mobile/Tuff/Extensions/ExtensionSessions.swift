import Foundation

/// `chrome.sessions`: the tabs closed last, and those open on the user's other devices.
@MainActor
enum ExtensionSessions {
    static func changed() { ExtensionEventPush.shared.emit("sessions.onChanged", args: []) }

    static func recentlyClosed(in browser: Browser, limit: Int) -> [[String: Any]] {
        browser.closedTabs.reversed().prefix(max(0, limit)).map { described($0) }
    }

    private static func described(_ closed: Browser.ClosedTab) -> [String: Any] {
        ["lastModified": closed.closedAt.timeIntervalSince1970 * 1000,
         "tab": ["sessionId": closed.id.uuidString, "url": closed.url.absoluteString, "title": closed.title, "index": 0]]
    }

    /// Opens the tab `id` names, or the one closed last.
    static func restore(_ id: String?, in browser: Browser) throws -> [String: Any]? {
        for device in Sync.devices {
            for (index, tab) in device.tabs.enumerated() where id == "\(device.id):\(index)" {
                browser.showPage(browser.newTab(url: tab.url))
                return nil
            }
        }
        guard let closed = id.map({ id in browser.closedTabs.first { $0.id.uuidString == id } }) ?? browser.closedTabs.last else {
            throw ExtensionAPISupport.APIError("No recently closed session to restore.")
        }
        browser.reopenClosedTab(closed.id)
        return described(closed)
    }

    static func devices(limit: Int) -> [[String: Any]] {
        Sync.devices.map { device in
            let tabs = device.tabs.prefix(max(1, limit)).enumerated().map { index, tab in
                ["index": index, "windowId": -1, "url": tab.url.absoluteString, "title": tab.title, "active": index == 0, "highlighted": index == 0, "selected": index == 0,
                 "pinned": false, "incognito": false, "discarded": false, "autoDiscardable": true, "groupId": -1, "sessionId": "\(device.id):\(index)"] as [String: Any]
            }
            return ["deviceName": device.name, "sessions": [[
                "lastModified": Int(device.tabs.first?.lastUsed.timeIntervalSince1970 ?? 0),
                "window": ["id": -1, "focused": false, "incognito": false, "alwaysOnTop": false, "type": "normal", "state": "normal", "sessionId": device.id, "tabs": tabs] as [String: Any],
            ] as [String: Any]]]
        }
    }
}
