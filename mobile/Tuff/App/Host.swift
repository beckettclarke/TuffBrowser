import Foundation
import os
import WebKit

// The iPhone app's side of shared/HostContract.swift: what shared/TuffKit expects every app to have.

/// Where the app keeps its data and caches.
enum Paths {
    /// Set for automated runs (debug builds only): everything goes in this folder.
    static let testDataDirectory: URL? = {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["TUFF_DATA_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        #endif
        return nil
    }()

    static let appSupport: URL = folder(in: .applicationSupportDirectory)
    static let caches: URL = folder(in: .cachesDirectory, test: "Caches")

    private static func folder(in directory: FileManager.SearchPathDirectory, test: String? = nil) -> URL {
        let dir: URL
        if let testDataDirectory {
            dir = test.map { testDataDirectory.appendingPathComponent($0, isDirectory: true) } ?? testDataDirectory
        } else {
            dir = FileManager.default.urls(for: directory, in: .userDomainMask)[0]
                .appendingPathComponent("Tuff", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// Telling the user that a data file couldn't be read in full or saved, on Tuff's card. Called from any thread.
enum DataFileNotices {
    private static let log = Logger(subsystem: "ca.beckettclarke.TuffBrowser", category: "data")

    static func damaged(_ item: BackupItem, dropped: Int, resync: Bool) {
        log.error("\(item.rawValue, privacy: .public): \(dropped) entries couldn’t be read")
        onMain {
            // Its next sync brings back what's missing, instead of deleting it everywhere.
            if resync { Sync.localDataUnreadable(item) }
            DataNotices.damaged(item)
        }
    }

    static func saveFailed(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)?) {
        log.error("\(item.rawValue, privacy: .public) couldn’t be saved: \(error.localizedDescription, privacy: .public)")
        onMain { DataNotices.saveFailed(item, error: error, retry: retry) }
    }

    static func saveSucceeded(_ item: BackupItem) {
        onMain { DataNotices.failing.remove(item) }
    }

    private static func onMain(_ body: @escaping @MainActor () -> Void) {
        guard NSClassFromString("XCTestCase") == nil else { return }
        DispatchQueue.main.async(execute: body)
    }
}

@MainActor
private enum DataNotices {
    /// What couldn't be saved, and the user has been told so. Not told again until it has worked.
    static var failing: Set<BackupItem> = []
    private static var damaged: Set<BackupItem> = []

    static func damaged(_ item: BackupItem) {
        // Several files may be found damaged as the app opens: one card for all of them.
        let first = damaged.isEmpty
        damaged.insert(item)
        guard first else { return }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let names = BackupItem.allCases.filter(damaged.contains).map(\.title)
            damaged = []
            await PromptPresenter.present(Prompt(
                symbol: "exclamationmark.triangle.fill", symbolColor: .orange, title: "Some data couldn’t be read",
                message: "Part of this was damaged: \(names.formatted(.list(type: .and))). Tuff set the damaged copy aside and kept what it could.",
                confirmTitle: "OK", cancelTitle: nil))
        }
    }

    static func saveFailed(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)?) {
        guard failing.insert(item).inserted else { return }
        let full = (error as NSError).code == NSFileWriteOutOfSpaceError
        Task {
            let again = await PromptPresenter.present(Prompt(
                symbol: "externaldrive.badge.exclamationmark", symbolColor: .orange, title: "\(item.title) couldn’t be saved",
                message: full ? "This device is out of storage. Free some up, or your changes are lost when Tuff closes."
                    : "\(error.localizedDescription) Your changes are lost when Tuff closes if they can’t be saved.",
                confirmTitle: retry == nil ? "OK" : "Try Again", cancelTitle: retry == nil ? nil : "Later"))
            guard again, let retry else { return }
            failing.remove(item)
            retry()
        }
    }
}

/// What happens around `HistoryStore`: whether visits are kept (Settings), and extensions that listen to them.
enum HistoryHost {
    static var isRecording: Bool { AppSettings.shared.saveHistory }
    static func visited(_ entry: HistoryEntry) {
        let url = entry.url.absoluteString
        ExtensionEventPush.shared.emit("history.onVisited", args: [[
            "id": url, "url": url, "title": entry.title, "lastVisitTime": entry.lastVisit.timeIntervalSince1970 * 1000,
            "visitCount": entry.visits, "typedCount": 0,
        ]])
    }
    static func removed(_ urls: [String]) { ExtensionEventPush.shared.emit("history.onVisitRemoved", args: [["allHistory": false, "urls": urls]]) }
    static func removedAll() { ExtensionEventPush.shared.emit("history.onVisitRemoved", args: [["allHistory": true, "urls": [String]()]]) }
}

/// The content blocker's settings, and how its page scripts are made. Ads and trackers have a switch each here;
/// which sites are left alone is in `SiteOptions`.
enum ContentBlockerHost {
    static var blocksAds: Bool { AppSettings.shared.blockAds }
    static let separatesTrackers = true
    static var blocksTrackers: Bool { AppSettings.shared.blockTrackers }
    static var hidesCookieBanners: Bool { AppSettings.shared.hideCookieBanners }
    static var allowedSites: [String] { [] }
    static var regionalLists: [String] { AppSettings.shared.regionalLists }
    static var scriptWorld: WKContentWorld { WebEngine.scriptWorld }

    static func makeScript(_ source: String, in world: WKContentWorld) -> WKUserScript {
        // Public WebKit can't give a script address patterns, so it looks for itself.
        WKUserScript(source: "if (/^https?:$/.test(location.protocol)) {\n\(source)\n}", injectionTime: .atDocumentStart,
                     forMainFrameOnly: false, in: world)
    }

    private static let log = Logger(subsystem: "ca.beckettclarke.TuffBrowser", category: "blocker")
    static func trace(_ message: String) { log.info("\(message, privacy: .public)") }
}
