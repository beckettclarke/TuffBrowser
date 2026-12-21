import Foundation

/// The desktop app's side of `HistoryStore` (shared/TuffKit/Model/History.swift): whether visits
/// are kept (Settings → Privacy), and telling extensions (`chrome.history` events) what changed.
enum HistoryHost {
    static var isRecording: Bool { AppSettings.shared.privacy.saveHistory }

    static func visited(_ entry: HistoryEntry) {
        ExtensionEventPush.shared.emit("history.onVisited", args: [[
            "id": entry.url.absoluteString,
            "url": entry.url.absoluteString,
            "title": entry.title,
            "lastVisitTime": entry.lastVisit.timeIntervalSince1970 * 1000,
            "visitCount": entry.visits,
            "typedCount": 0,
        ]])
    }

    static func removed(_ urls: [String]) {
        ExtensionEventPush.shared.emit("history.onVisitRemoved", args: [["allHistory": false, "urls": urls]])
    }

    static func removedAll() {
        ExtensionEventPush.shared.emit("history.onVisitRemoved", args: [["allHistory": true, "urls": [String]()]])
    }
}
