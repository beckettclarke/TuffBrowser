import Foundation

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

// MARK: - Saving, and telling the user (through the app's `DataFileNotices`)

extension DataFile {
    /// A file of `item` (bookmarks, passwords, history or extension settings) couldn't be read in
    /// full. With `resync`, that kind's next sync merges as if for the first time, so what is
    /// missing here is never uploaded as deletions and the account's copy comes back. The user
    /// is told once per launch, by the app (`DataFileNotices`), for the kinds they'd notice.
    static func reportDamage(_ item: BackupItem, dropped: Int, resync: Bool = true) {
        DataFileNotices.damaged(item, dropped: dropped, resync: resync)
    }

    /// Writes `data` atomically to `url`, optionally sets POSIX permissions, and reports save
    /// failures (the app offers recovery options) or recovery on success.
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

    /// Tells the user (the app batches it, once until a save succeeds again) when saving `item`
    /// fails, with recovery actions. `file` names which of the item's files failed, so another file
    /// of it saving doesn't hide that this one is still behind.
    static func reportSaveFailure(_ item: BackupItem, file: String? = nil, error: Error, retry: (@MainActor () -> Void)? = nil) {
        markUnsaved(item, file: file, true)
        DataFileNotices.saveFailed(item, error: error, retry: retry)
    }

    /// Clears any active save-failure state for `item` and confirms recovery once all failing
    /// items are saving again.
    static func reportSaveSuccess(_ item: BackupItem, file: String? = nil) {
        markUnsaved(item, file: file, false)
        DataFileNotices.saveSucceeded(item)
    }
}
