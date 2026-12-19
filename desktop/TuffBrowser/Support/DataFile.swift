import AppKit

/// Reading Tuff's own data files without ever taking a damaged one for an empty one.
///
/// A file that isn't there means "nothing saved yet". A file that is there but can't be read
/// (cut short, damaged, written by a newer Tuff, or a read error) is set aside under
/// `<name>-unreadable-<date>.<ext>` before anything can save over it, and lists are decoded
/// entry by entry (`LossyList`), so one bad entry costs only itself. Only the newest few
/// set-aside copies of each file are kept.
enum DataFile {
    struct Loaded<T> {
        /// Nil when the file isn't there or couldn't be read at all.
        var value: T?
        /// The file was there but all or part of it couldn't be read (a copy was set aside).
        var damaged = false
        /// Entries left out because they couldn't be read (lists only).
        var dropped = 0
    }

    /// How many set-aside copies of one file are kept.
    static let keptCopies = 3

    /// Reads and decodes `url`. Lists inside `T` that use `LossyList` drop bad entries instead
    /// of failing; when any were dropped the file is copied aside, as it will be saved over.
    static func load<T: Decodable>(_ type: T.Type, from url: URL) -> Loaded<T> {
        let files = FileManager.default
        guard files.fileExists(atPath: url.path) else { return Loaded() }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            NSLog("Tuff: couldn’t read \(url.lastPathComponent): \(error.localizedDescription)")
            setAside(url)
            return Loaded(damaged: true)
        }
        let counter = DropCounter()
        let decoder = JSONDecoder()
        decoder.userInfo[DropCounter.key] = counter
        do {
            let value = try decoder.decode(T.self, from: data)
            if counter.count > 0 {
                NSLog("Tuff: \(counter.count) entries of \(url.lastPathComponent) couldn’t be read")
                setAside(url, keepingOriginal: true)
                return Loaded(value: value, damaged: true, dropped: counter.count)
            }
            return Loaded(value: value)
        } catch {
            NSLog("Tuff: couldn’t decode \(url.lastPathComponent): \(error)")
            setAside(url)
            return Loaded(damaged: true)
        }
    }

    /// A JSON array of `Element`, entry by entry.
    static func loadList<Element: Decodable>(_ type: Element.Type, from url: URL) -> Loaded<[Element]> {
        let loaded = load(LossyList<Element>.self, from: url)
        return Loaded(value: loaded.value?.items, damaged: loaded.damaged, dropped: loaded.dropped)
    }

    /// Moves (or copies) a file that couldn't be read out of the way, so the next save can't
    /// overwrite it, and removes all but the newest `keptCopies` set aside before it.
    @discardableResult
    static func setAside(_ url: URL, keepingOriginal: Bool = false, stamp: String = DataFile.stamp()) -> URL? {
        let files = FileManager.default
        let folder = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        let prefix = "\(stem)-unreadable-"
        let aside = folder.appendingPathComponent(prefix + stamp + (ext.isEmpty ? "" : ".\(ext)"))
        try? files.removeItem(at: aside)
        do {
            if keepingOriginal {
                try files.copyItem(at: url, to: aside)
            } else {
                try files.moveItem(at: url, to: aside)
            }
        } catch {
            NSLog("Tuff: couldn’t set \(url.lastPathComponent) aside: \(error.localizedDescription)")
            return nil
        }
        NSLog("Tuff: \(url.lastPathComponent) couldn’t be read; kept it as \(aside.lastPathComponent)")
        let older = ((try? files.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix(prefix) && (ext.isEmpty || $0.hasSuffix(".\(ext)")) }
            .sorted(by: >)
        for name in older.dropFirst(keptCopies) {
            try? files.removeItem(at: folder.appendingPathComponent(name))
        }
        return aside
    }

    /// The copies of `url` that `setAside` kept, newest first.
    static func setAsideCopies(of url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let prefix = url.deletingPathExtension().lastPathComponent + "-unreadable-"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix(prefix) && (ext.isEmpty || $0.hasSuffix(".\(ext)")) }
            .sorted(by: >)
            .map { folder.appendingPathComponent($0) }
    }

    /// Date and time for a set-aside file's name; sorts in time order.
    static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HHmmss"
        return formatter.string(from: date)
    }
}

/// Counts the entries `LossyList` leaves out while one file is decoded.
final class DropCounter {
    static let key = CodingUserInfoKey(rawValue: "tuff.dropCounter")!
    var count = 0
}

/// A JSON array decoded entry by entry: an entry that can't be read is left out (and counted
/// in the decoder's `DropCounter`) instead of failing the whole list.
struct LossyList<Element: Decodable>: Decodable {
    var items: [Element]

    init(_ items: [Element]) { self.items = items }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var items: [Element] = []
        items.reserveCapacity(container.count ?? 0)
        while !container.isAtEnd {
            // `Entry` always decodes, so the container moves on by exactly one either way.
            if let item = try container.decode(Entry.self).value {
                items.append(item)
            } else {
                (decoder.userInfo[DropCounter.key] as? DropCounter)?.count += 1
            }
        }
        self.items = items
    }

    private struct Entry: Decodable {
        let value: Element?
        init(from decoder: Decoder) {
            value = try? decoder.singleValueContainer().decode(Element.self)
        }
    }
}

extension KeyedDecodingContainer {
    /// A list that loses only its bad entries (`LossyList`); nil when the key is missing.
    func decodeLossyList<Element: Decodable>(_ type: Element.Type, forKey key: Key) throws -> [Element]? {
        try decodeIfPresent(LossyList<Element>.self, forKey: key)?.items
    }
}

// MARK: - Telling the user, and sync

extension DataFile {
    /// A file of `item` (bookmarks, passwords, history or extension settings) couldn't be read in
    /// full. With `resync`, that kind's next sync merges as if for the first time, so what is
    /// missing here is never uploaded as deletions and the account's copy comes back. The user
    /// is told once per launch, on Tuff's own card, for the kinds they'd notice.
    static func reportDamage(_ item: BackupItem, dropped: Int, resync: Bool = true) {
        guard NSClassFromString("XCTestCase") == nil else { return }
        let work = {
            MainActor.assumeIsolated { DamageNotice.add(item, dropped: dropped, resync: resync) }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Writes `data` atomically to `url`, optionally sets POSIX permissions, and reports save
    /// failures (with recovery options) or recovery on success.
    @discardableResult
    static func write(
        _ data: Data, to url: URL, item: BackupItem, permissions: Int? = nil,
        retry: (@MainActor () -> Void)? = nil
    ) -> Bool {
        do {
            try data.write(to: url, options: .atomic)
            if let permissions {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
            }
            reportSaveSuccess(item, file: url.lastPathComponent)
            return true
        } catch {
            NSLog("Tuff: couldn’t save \(url.lastPathComponent): \(error.localizedDescription)")
            reportSaveFailure(item, file: url.lastPathComponent, error: error, retry: retry)
            return false
        }
    }

    private static let unsavedLock = NSLock()
    nonisolated(unsafe) private static var unsavedFiles: [String: BackupItem] = [:]

    /// The kinds among `items` with a file whose last save failed: what is on disk is older than
    /// what Tuff holds in memory, so a backup made now would quietly miss the newest changes.
    static func unsaved(among items: Set<BackupItem>) -> Set<BackupItem> {
        unsavedLock.withLock { Set(unsavedFiles.values).intersection(items) }
    }

    private static func markUnsaved(_ item: BackupItem, file: String?, _ failed: Bool) {
        let key = file ?? item.rawValue
        unsavedLock.withLock { unsavedFiles[key] = failed ? item : nil }
    }

    /// Tells the user (batched, once until a save succeeds again) when saving `item` fails, with
    /// recovery actions to retry or open Tuff's data folder. `file` names which of the item's files
    /// failed, so another file of it saving doesn't hide that this one is still behind.
    static func reportSaveFailure(_ item: BackupItem, file: String? = nil, error: Error, retry: (@MainActor () -> Void)? = nil) {
        markUnsaved(item, file: file, true)
        guard NSClassFromString("XCTestCase") == nil else { return }
        let work = {
            MainActor.assumeIsolated { SaveFailureNotice.add(item, error: error, retry: retry) }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Clears any active save-failure state for `item` and confirms recovery once all failing
    /// items are saving again.
    static func reportSaveSuccess(_ item: BackupItem, file: String? = nil) {
        markUnsaved(item, file: file, false)
        guard NSClassFromString("XCTestCase") == nil else { return }
        let work = {
            MainActor.assumeIsolated { SaveFailureNotice.succeeded(item) }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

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
        if resync { SyncManager.shared.localDataUnreadable(item) }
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
        } else if SyncManager.shared.account != nil {
            message += " Sync will bring back what your Mozilla account has."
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
