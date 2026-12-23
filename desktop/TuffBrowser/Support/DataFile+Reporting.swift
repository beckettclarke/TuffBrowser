import AppKit

// The desktop app's side of `DataFile` (shared/TuffKit/Support/DataFile.swift): telling the user
// when a file couldn't be read or saved, and sync.

/// How the desktop app tells the user about its data files: `DataFile` (shared) calls these from any
/// thread, and they show Tuff's card on the main thread. Unit tests run without them.
enum DataFileNotices {
    static func damaged(_ item: BackupItem, dropped: Int, resync: Bool) {
        onMain { DamageNotice.add(item, dropped: dropped, resync: resync) }
    }

    static func saveFailed(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)?) {
        onMain { SaveFailureNotice.add(item, error: error, retry: retry) }
    }

    static func saveSucceeded(_ item: BackupItem) {
        onMain { SaveFailureNotice.succeeded(item) }
    }

    private static func onMain(_ body: @escaping @MainActor () -> Void) {
        guard NSClassFromString("XCTestCase") == nil else { return }
        let work = { MainActor.assumeIsolated { body() } }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

extension DataFile {
    /// Human-readable recovery guidance tailored to the underlying write error.
    static func saveGuidance(for error: Error) -> String {
        let ns = error as NSError
        let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        let errors = [ns, underlying].compactMap { $0 }
        let outOfSpace = errors.contains {
            ($0.domain == NSCocoaErrorDomain && $0.code == NSFileWriteOutOfSpaceError)
                || ($0.domain == NSPOSIXErrorDomain && ($0.code == Int(ENOSPC) || $0.code == Int(EDQUOT)))
        }
        if outOfSpace {
            return "This Mac is out of disk space. Free up space, then try saving again so your changes aren’t lost when you quit."
        }
        let noPermission = errors.contains {
            ($0.domain == NSCocoaErrorDomain && ($0.code == NSFileWriteNoPermissionError || $0.code == NSFileWriteVolumeReadOnlyError))
                || ($0.domain == NSPOSIXErrorDomain && ($0.code == Int(EACCES) || $0.code == Int(EPERM) || $0.code == Int(EROFS)))
        }
        if noPermission {
            return "Tuff doesn’t have permission to write to its data folder. Check the folder’s permissions in Finder, then try saving again."
        }
        return "Check that this Mac has free disk space and that Tuff’s data folder is writable, then try saving again."
    }
}

/// Tracks active and pending browser-data save failures so repeated writes never spam the user
/// and recovery is acknowledged once saving works again.
struct SaveFailureTracker {
    struct Entry {
        var item: BackupItem
        var reason: String
        var guidance: String
        var retry: (@MainActor () -> Void)?
    }

    private(set) var active: [BackupItem: Entry] = [:]
    private var notified: Set<BackupItem> = []
    private var pending: Set<BackupItem> = []

    /// Records a failure; returns true when this item hasn't been reported since its last success.
    @discardableResult
    mutating func recordFailure(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)? = nil) -> Bool {
        active[item] = Entry(
            item: item,
            reason: error.localizedDescription,
            guidance: DataFile.saveGuidance(for: error),
            retry: retry
        )
        guard !notified.contains(item) else { return false }
        notified.insert(item)
        pending.insert(item)
        return true
    }

    /// Records a successful save; returns true when every previously reported failure has recovered.
    @discardableResult
    mutating func recordSuccess(_ item: BackupItem) -> Bool {
        let wasNotified = notified.remove(item) != nil
        active.removeValue(forKey: item)
        pending.remove(item)
        return wasNotified && active.isEmpty
    }

    /// Returns newly failing items in stable order and clears the pending batch.
    mutating func drainPending() -> [Entry] {
        let entries = BackupItem.allCases.compactMap { pending.contains($0) ? active[$0] : nil }
        pending.removeAll()
        return entries
    }

    /// Allows a failed retry to notify the user again.
    mutating func prepareRetry(for items: [BackupItem]) {
        for item in items { notified.remove(item) }
    }
}

@MainActor
private enum SaveFailureNotice {
    private static var tracker = SaveFailureTracker()
    private static var scheduled = false

    static func add(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)?) {
        guard tracker.recordFailure(item, error: error, retry: retry), !scheduled else { return }
        scheduled = true
        // Gathers simultaneous write failures (e.g. disk full) into one recovery card.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { show() }
    }

    static func succeeded(_ item: BackupItem) {
        if tracker.recordSuccess(item) {
            BrowserState.active.show(Toast(symbol: "checkmark.circle.fill", text: "Your browser data is saving again"))
        }
    }

    private static func show() {
        guard BrowserState.shared.window != nil || BrowserState.all.contains(where: { $0.window != nil }) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { show() }
            return
        }
        scheduled = false
        let entries = tracker.drainPending()
        guard !entries.isEmpty else { return }

        let title: String
        if entries.count == 1 {
            let item = entries[0].item
            title = item == .spaces ? "Couldn’t save your tabs and spaces" : "Couldn’t save \(item.title.lowercased())"
        } else {
            title = "Couldn’t save some of your browser data"
        }
        let message = entries[0].guidance + " Your changes stay in memory while Tuff is open."
        var seenReasons = Set<String>()
        let reasons = entries.map(\.reason).filter { !$0.isEmpty && seenReasons.insert($0).inserted }
        let hasRetry = entries.contains { $0.retry != nil }

        let prompt = Prompt(
            browser: BrowserState.active,
            symbol: "exclamationmark.triangle.fill",
            symbolColor: .systemOrange,
            title: title,
            message: message,
            itemsHeading: "Not saved to disk",
            items: entries.map { Prompt.Item(symbol: $0.item.symbol, text: $0.item.title) },
            note: reasons.isEmpty ? nil : reasons.joined(separator: "\n"),
            confirmTitle: hasRetry ? "Try Again" : "Open Data Folder",
            cancelTitle: hasRetry ? "Dismiss" : "OK",
            alternateTitle: hasRetry ? "Open Data Folder" : nil
        )
        Task {
            let result = await PromptPresenter.ask(prompt)
            if hasRetry {
                if result.confirmed {
                    tracker.prepareRetry(for: entries.map(\.item))
                    for entry in entries { entry.retry?() }
                } else if result.alternate {
                    NSWorkspace.shared.open(Paths.appSupport)
                }
            } else if result.confirmed {
                NSWorkspace.shared.open(Paths.appSupport)
            }
        }
    }
}

@MainActor
private enum DamageNotice {
    private static var pending: [(item: BackupItem, dropped: Int, resync: Bool)] = []
    private static var told: Set<BackupItem> = []
    private static var scheduled = false

    static func add(_ item: BackupItem, dropped: Int, resync: Bool) {
        if resync { Sync.localDataUnreadable(item) }
        guard [.bookmarks, .passwords, .history].contains(item), !told.contains(item) else { return }
        told.insert(item)
        pending.append((item, dropped, resync))
        guard !scheduled else { return }
        scheduled = true
        // Gathers what else turns up while launching into one card, once the window is up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { show() }
    }

    private static func show() {
        guard BrowserState.shared.restored, BrowserState.shared.window != nil else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { show() }
            return
        }
        let shown = pending
        pending = []
        scheduled = false
        guard !shown.isEmpty else { return }
        let items = shown.map { entry -> Prompt.Item in
            let what: String
            if entry.dropped > 0 {
                what = "\(entry.item.title): \(entry.dropped) \(entry.dropped == 1 ? "entry" : "entries") couldn’t be read"
            } else if !entry.resync {
                what = "\(entry.item.title): couldn’t be opened just now; nothing was changed"
            } else {
                what = "\(entry.item.title): couldn’t be read"
            }
            return Prompt.Item(symbol: entry.item.symbol, text: what)
        }
        var message = "Tuff kept the damaged files in its data folder, marked “unreadable”, and went on without what it couldn’t read."
        if !shown.contains(where: { $0.resync }) {
            message = "Tuff left the files as they are and will try again when something changes."
        } else if Sync.isSignedIn {
            message += " Sync will bring back what your \(SyncManager.shared.isSignedIn ? "Mozilla account" : "iCloud") has."
        }
        Task {
            await PromptPresenter.present(Prompt(
                symbol: "exclamationmark.triangle.fill",
                symbolColor: .systemOrange,
                title: "Some of your data couldn’t be read",
                message: message,
                items: items,
                confirmTitle: "OK",
                cancelTitle: nil
            ))
        }
    }
}
