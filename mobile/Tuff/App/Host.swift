import Foundation
import os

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

/// Telling the user that a data file couldn't be read in full or saved. For now only logged: the
/// app's own card (an iPhone `Prompt`) comes with step 5 of mobile/PLAN.md.
enum DataFileNotices {
    private static let log = Logger(subsystem: "ca.beckettclarke.TuffBrowser", category: "data")

    static func damaged(_ item: BackupItem, dropped: Int, resync: Bool) {
        log.error("\(item.rawValue, privacy: .public): \(dropped) entries couldn’t be read")
    }

    static func saveFailed(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)?) {
        log.error("\(item.rawValue, privacy: .public) couldn’t be saved: \(error.localizedDescription, privacy: .public)")
    }

    static func saveSucceeded(_ item: BackupItem) {}
}

/// What happens around `HistoryStore`: whether visits are kept (Settings). Nothing else listens yet.
enum HistoryHost {
    static var isRecording: Bool { AppSettings.shared.saveHistory }
    static func visited(_ entry: HistoryEntry) {}
    static func removed(_ urls: [String]) {}
    static func removedAll() {}
}
