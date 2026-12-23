import Foundation
#if canImport(FoundationNetworking)
@_exported import FoundationNetworking
#endif

// The Windows app's side of shared/HostContract.swift. What only the app itself knows (its settings, its tabs) it sends
// over the pipe, and `HostState` keeps; what the user should be told goes back as events.

/// Where the app keeps its data and caches: the app says, in `TUFF_DATA_DIR` and `TUFF_CACHE_DIR`.
enum Paths {
    static let appSupport = folder("TUFF_DATA_DIR", or: .applicationSupportDirectory)
    static let caches = folder("TUFF_CACHE_DIR", or: .cachesDirectory)

    private static func folder(_ variable: String, or directory: FileManager.SearchPathDirectory) -> URL {
        let dir: URL
        if let path = ProcessInfo.processInfo.environment[variable], !path.isEmpty {
            dir = URL(fileURLWithPath: path, isDirectory: true)
        } else if NSClassFromXCTest {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("TuffCoreTests/\(variable)", isDirectory: true)
        } else {
            dir = FileManager.default.urls(for: directory, in: .userDomainMask)[0].appendingPathComponent("Tuff", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Unit tests never touch a real profile.
    private static var NSClassFromXCTest: Bool {
        let name = CommandLine.arguments.first ?? ""
        return name.contains("xctest") || name.contains("PackageTests")
    }
}

/// What the app told the core about itself. Read from any thread.
final class HostState: @unchecked Sendable {
    static let shared = HostState()
    private let lock = NSLock()
    private var settings = Settings()

    struct Settings {
        var savesHistory = true
        var includesOpenTabs = false
        var isActive = true
    }

    var current: Settings { lock.withLock { settings } }
    func update(_ change: (inout Settings) -> Void) { lock.withLock { change(&settings) } }
}

enum DataFileNotices {
    static func damaged(_ item: BackupItem, dropped: Int, resync: Bool) {
        if resync { DispatchQueue.main.async { MainActor.assumeIsolated { Sync.localDataUnreadable(item) } } }
        CoreEvents.send("data.damaged", ["item": item.rawValue, "title": item.title, "dropped": dropped, "resync": resync])
    }

    static func saveFailed(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)?) {
        CoreEvents.send("data.saveFailed", ["item": item.rawValue, "title": item.title, "error": error.localizedDescription])
    }

    static func saveSucceeded(_ item: BackupItem) {
        CoreEvents.send("data.saved", ["item": item.rawValue])
    }
}

enum HistoryHost {
    static var isRecording: Bool { HostState.shared.current.savesHistory }
    static func visited(_ entry: HistoryEntry) {}
    static func removed(_ urls: [String]) { CoreEvents.send("history.removed", ["urls": urls]) }
    static func removedAll() { CoreEvents.send("history.removed", ["all": true]) }
}

enum PasswordHost {
    static var borrowedVault: BorrowedVault? { nil }
    static var borrowedAutofill: BorrowedAutofill? { nil }

    static func keychain(for folder: URL) -> VaultKeyBackend? {
        #if os(Windows)
        return ProtectedKeyBackend(folder: folder)
        #else
        return nil
        #endif
    }

    static func saved(_ vault: PasswordStore.Vault, in folder: URL, usingKeychain: Bool) {}
    static func saved(addresses: [SavedAddress], cards: [SavedCard], in folder: URL, usingKeychain: Bool) {}
}
