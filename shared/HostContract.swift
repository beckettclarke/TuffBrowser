import Foundation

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
