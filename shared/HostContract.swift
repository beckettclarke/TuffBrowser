import Foundation
import WebKit

// What shared/TuffKit expects each app to provide. `make shared-check` type-checks the shared code
// against this file alone, so code that leans on anything else in one app fails the check. The
// apps' own definitions do the real work; these are only stand-ins with the same shape. Keep this
// list short: a new entry is a promise every app has to keep.

/// Where the app keeps its data and caches (desktop: Support/Utilities.swift).
enum Paths {
    static let appSupport = URL(fileURLWithPath: NSTemporaryDirectory())
    static let caches = URL(fileURLWithPath: NSTemporaryDirectory())
}

/// How the app tells the user that a data file couldn't be read in full or saved (desktop:
/// Support/DataFile+Reporting.swift). Called from any thread; does nothing under unit tests.
enum DataFileNotices {
    static func damaged(_ item: BackupItem, dropped: Int, resync: Bool) {}
    static func saveFailed(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)?) {}
    static func saveSucceeded(_ item: BackupItem) {}
}

/// What the app does around `HistoryStore` (desktop: Model/HistoryHost.swift): whether visits are
/// kept at all, and who hears about them (desktop's extensions).
enum HistoryHost {
    static var isRecording: Bool { true }
    static func visited(_ entry: HistoryEntry) {}
    static func removed(_ urls: [String]) {}
    static func removedAll() {}
}

/// What the content blocker asks of the app (desktop: Web/ContentBlocker+Host.swift): its settings, and how a
/// page script is made (for http and https pages only, in every frame, as the document starts).
enum ContentBlockerHost {
    static var blocksAds: Bool { true }
    /// The app has a switch for trackers beside the one for ads, so their lists are compiled apart.
    static var separatesTrackers: Bool { false }
    static var blocksTrackers: Bool { true }
    static var hidesCookieBanners: Bool { false }
    /// Hosts with ads allowed on every tab (an app may instead say so tab by tab: `ContentBlocker.prepare`).
    static var allowedSites: [String] { [] }
    static var regionalLists: [String] { [] }
    static var scriptWorld: WKContentWorld { .defaultClient }
    static func makeScript(_ source: String, in world: WKContentWorld) -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }
    static func trace(_ message: String) {}
}

/// Where `PasswordStore` keeps its key, and who else is told (desktop: Passwords/PasswordHost.swift).
enum PasswordHost {
    /// The app has no passwords of its own but uses another Tuff's.
    static var borrowedVault: BorrowedVault? { nil }
    /// The Keychain, for a store whose files are in `folder`; nil to keep the key in a file beside them.
    static func keychain(for folder: URL) -> VaultKeyBackend? { nil }
    /// The store was written. Called off the main thread.
    static func saved(_ vault: PasswordStore.Vault, in folder: URL, usingKeychain: Bool) {}
}
