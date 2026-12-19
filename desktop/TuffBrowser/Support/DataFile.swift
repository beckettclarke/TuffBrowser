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
