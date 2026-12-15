import Foundation

/// Native backing for `chrome.storage.sync` / `browser.storage.sync`, persisted on disk and
/// synchronized across devices through Firefox Sync's standard `extension-storage` collection
/// (`SyncManager`).
///
/// Enforces Chrome's `storage.sync` quotas (`QUOTA_BYTES = 102400`, `QUOTA_BYTES_PER_ITEM = 8192`,
/// `MAX_ITEMS = 512`), emits `storage.sync.__changed` for both local and remote changes, and
/// performs a three-way per-key JSON merge so concurrent edits to different keys across Macs
/// never clobber each other.
final class ExtensionSyncStorage {
    static let shared = ExtensionSyncStorage()

    static let quotaBytes = 102_400
    static let quotaBytesPerItem = 8_192
    static let maxItems = 512
    static let changedEvent = "storage.sync.__changed"
    static let didChange = Notification.Name("ExtensionSyncStorageDidChange")

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct Persisted: Codable {
        /// syncKey -> (storageKey -> canonical JSON string)
        var stores: [String: [String: String]] = [:]
        /// Extensions that already ran one-time migration from WebKit's local storage.sync.
        var migrated: Set<String> = []
    }

    /// Maps an extension's runtime uniqueIdentifier to its canonical sync key (`gecko.id` for
    /// Firefox add-ons when present so settings sync with Firefox/Zen, otherwise `extensionID`).
    private var syncKeyByExtension: [String: String] = [:]
    private var extensionsBySyncKey: [String: Set<String>] = [:]
    private var persisted = Persisted()
    private let file: URL
    private let emitEvents: Bool

    init(
        file: URL = Paths.appSupport.appendingPathComponent("extension-sync-storage.json"),
        emitEvents: Bool = true
    ) {
        self.file = file
        self.emitEvents = emitEvents
        let loaded = DataFile.load(Persisted.self, from: file)
        if let decoded = loaded.value { persisted = decoded }
        // Sync merges afresh, so what couldn't be read isn't deleted from the account.
        if loaded.damaged { DataFile.reportDamage(.extensions, dropped: loaded.dropped) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(persisted) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Canonical sync key for an extension (Firefox `gecko.id` when declared, else `extensionID`).
    static func syncKey(extensionID: String, manifest: [String: Any]?) -> String {
        if let bss = manifest?["browser_specific_settings"] as? [String: Any],
           let gecko = bss["gecko"] as? [String: Any],
           let id = gecko["id"] as? String, !id.isEmpty {
            return id
        }
        if let apps = manifest?["applications"] as? [String: Any],
           let gecko = apps["gecko"] as? [String: Any],
           let id = gecko["id"] as? String, !id.isEmpty {
            return id
        }
        return extensionID
    }

    private func registerMapping(extensionID: String, manifest: [String: Any]?) -> String {
        let key = Self.syncKey(extensionID: extensionID, manifest: manifest)
        syncKeyByExtension[extensionID] = key
        extensionsBySyncKey[key, default: []].insert(extensionID)
        return key
    }

    func extensionLoaded(_ extensionID: String, manifest: [String: Any]?) {
        _ = registerMapping(extensionID: extensionID, manifest: manifest)
    }

    /// With a Mozilla account, the extension's `storage.sync` data stays: it belongs to the
    /// account (other devices may still use the extension), so removing it here would sync as
    /// deleting it everywhere, and reinstalling gets it back. Tuff already keeps the account's
    /// data for extensions installed only elsewhere. Without an account it goes, as before.
    /// An extension's own `remove` / `clear` still syncs as a deletion.
    func extensionUninstalled(_ extensionID: String, keepingSyncedData: Bool) {
        let key = syncKeyByExtension.removeValue(forKey: extensionID) ?? extensionID
        extensionsBySyncKey[key]?.remove(extensionID)
        if extensionsBySyncKey[key]?.isEmpty == true {
            extensionsBySyncKey.removeValue(forKey: key)
        }
        persisted.migrated.remove(extensionID)
        guard !keepingSyncedData, extensionsBySyncKey[key] == nil else {
            save()
            return
        }
        // Not signed in: nothing to tell sync (signing in later merges what is here then).
        persisted.stores.removeValue(forKey: key)
        save()
    }

    // MARK: - JSON Serialization Helpers

    static func encodeJSON(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static func decodeJSON(_ text: String) -> Any {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return NSNull()
        }
        return obj
    }

    static func itemBytes(key: String, json: String) -> Int {
        key.utf8.count + json.utf8.count
    }

    // MARK: - Chrome / Firefox storage.sync API

    func isMigrated(extensionID: String) -> Bool {
        persisted.migrated.contains(extensionID)
    }

    /// One-time migration from WebKit's local `storage.sync` into Tuff's synced store.
    /// Never overwrites keys already present (e.g. from Firefox Sync).
    func seedFromLocalIfNeeded(_ items: [String: Any], extensionID: String, manifest: [String: Any]?) {
        guard !persisted.migrated.contains(extensionID) else { return }
        persisted.migrated.insert(extensionID)
        let syncKey = registerMapping(extensionID: extensionID, manifest: manifest)
        var store = persisted.stores[syncKey] ?? [:]
        var changed = false
        for (k, v) in items where store[k] == nil && !(v is NSNull) {
            if let encoded = try? Self.encodeJSON(v) {
                store[k] = encoded
                changed = true
            }
        }
        if changed {
            persisted.stores[syncKey] = store
            save()
            notifyLocalChange()
        } else {
            save()
        }
    }

    func get(keys: Any?, extensionID: String, manifest: [String: Any]?) -> [String: Any] {
        let syncKey = registerMapping(extensionID: extensionID, manifest: manifest)
        let store = persisted.stores[syncKey] ?? [:]
        if keys == nil || keys is NSNull {
            return store.mapValues(Self.decodeJSON)
        }
        if let key = keys as? String {
            if let raw = store[key] { return [key: Self.decodeJSON(raw)] }
            return [:]
        }
        if let list = keys as? [String] {
            var out: [String: Any] = [:]
            for k in list {
                if let raw = store[k] { out[k] = Self.decodeJSON(raw) }
            }
            return out
        }
        if let defaults = keys as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, fallback) in defaults {
                if let raw = store[k] {
                    out[k] = Self.decodeJSON(raw)
                } else {
                    out[k] = fallback
                }
            }
            return out
        }
        return store.mapValues(Self.decodeJSON)
    }

    func getKeys(extensionID: String, manifest: [String: Any]?) -> [String] {
        let syncKey = registerMapping(extensionID: extensionID, manifest: manifest)
        return (persisted.stores[syncKey] ?? [:]).keys.sorted()
    }

    func getBytesInUse(keys: Any?, extensionID: String, manifest: [String: Any]?) -> Int {
        let syncKey = registerMapping(extensionID: extensionID, manifest: manifest)
        let store = persisted.stores[syncKey] ?? [:]
        let selected: [String]
        if keys == nil || keys is NSNull {
            selected = Array(store.keys)
        } else if let k = keys as? String {
            selected = store[k] != nil ? [k] : []
        } else if let list = keys as? [String] {
            selected = list.filter { store[$0] != nil }
        } else {
            selected = []
        }
        return selected.reduce(0) { sum, k in
            sum + Self.itemBytes(key: k, json: store[k] ?? "")
        }
    }

    @discardableResult
    func set(items: [String: Any], extensionID: String, manifest: [String: Any]?) throws -> [String: [String: Any]] {
        let syncKey = registerMapping(extensionID: extensionID, manifest: manifest)
        var next = persisted.stores[syncKey] ?? [:]
        var changes: [String: [String: Any]] = [:]

        for (k, value) in items {
            let encoded = try Self.encodeJSON(value)
            if Self.itemBytes(key: k, json: encoded) > Self.quotaBytesPerItem {
                throw Failure("QUOTA_BYTES_PER_ITEM quota exceeded for key '\(k)'.")
            }
            let oldEncoded = next[k]
            if oldEncoded != encoded {
                var change: [String: Any] = ["newValue": Self.decodeJSON(encoded)]
                if let oldEncoded { change["oldValue"] = Self.decodeJSON(oldEncoded) }
                changes[k] = change
                next[k] = encoded
            }
        }

        if next.count > Self.maxItems {
            throw Failure("MAX_ITEMS quota exceeded.")
        }
        let totalBytes = next.reduce(0) { $0 + Self.itemBytes(key: $1.key, json: $1.value) }
        if totalBytes > Self.quotaBytes {
            throw Failure("QUOTA_BYTES quota exceeded.")
        }

        if !changes.isEmpty {
            persisted.stores[syncKey] = next
            save()
            emitChanges(changes, forSyncKey: syncKey)
            notifyLocalChange()
        }
        return changes
    }

    @discardableResult
    func remove(keys: [String], extensionID: String, manifest: [String: Any]?) -> [String: [String: Any]] {
        let syncKey = registerMapping(extensionID: extensionID, manifest: manifest)
        guard var store = persisted.stores[syncKey] else { return [:] }
        var changes: [String: [String: Any]] = [:]
        for k in keys {
            if let oldEncoded = store.removeValue(forKey: k) {
                changes[k] = ["oldValue": Self.decodeJSON(oldEncoded)]
            }
        }
        if !changes.isEmpty {
            if store.isEmpty {
                persisted.stores.removeValue(forKey: syncKey)
            } else {
                persisted.stores[syncKey] = store
            }
            save()
            emitChanges(changes, forSyncKey: syncKey)
            notifyLocalChange()
        }
        return changes
    }

    @discardableResult
    func clear(extensionID: String, manifest: [String: Any]?) -> [String: [String: Any]] {
        let syncKey = registerMapping(extensionID: extensionID, manifest: manifest)
        guard let old = persisted.stores.removeValue(forKey: syncKey), !old.isEmpty else { return [:] }
        var changes: [String: [String: Any]] = [:]
        for (k, raw) in old {
            changes[k] = ["oldValue": Self.decodeJSON(raw)]
        }
        save()
        emitChanges(changes, forSyncKey: syncKey)
        notifyLocalChange()
        return changes
    }

    // MARK: - Firefox Sync (`extension-storage`) Integration

    /// Snapshot of all local extension sync stores (`extId -> [key: canonicalJSON]`).
    func allStores() -> [String: [String: String]] {
        persisted.stores
    }

    /// Encodes one extension's store as a JSON string (`data` field in Firefox Sync's `extension-storage` BSO).
    static func serializeStore(_ store: [String: String]) throws -> String {
        let dict = store.mapValues(decodeJSON)
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes a Firefox Sync `extension-storage` `data` JSON string into `[key: canonicalJSON]`.
    static func deserializeStore(_ jsonString: String) -> [String: String]? {
        guard let data = jsonString.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var out: [String: String] = [:]
        for (k, v) in dict {
            if let encoded = try? encodeJSON(v) { out[k] = encoded }
        }
        return out
    }

    /// Three-way per-key merge of one extension's `storage.sync` store.
    /// - Returns the merged store and whether the server needs an upload.
    static func merge(
        base: [String: String],
        local: [String: String],
        remote: [String: String]
    ) -> (merged: [String: String], needsUpload: Bool) {
        let allKeys = Set(base.keys).union(local.keys).union(remote.keys)
        var merged: [String: String] = [:]
        for key in allKeys {
            let b = base[key]
            let l = local[key]
            let r = remote[key]
            if l == r {
                if let v = l { merged[key] = v }
            } else if r == b {
                // Only local changed (or deleted).
                if let v = l { merged[key] = v }
            } else if l == b {
                // Only remote changed (or deleted).
                if let v = r { merged[key] = v }
            } else {
                // Both changed concurrently: remote wins (matches Firefox webext-storage).
                if let v = r { merged[key] = v }
            }
        }
        return (merged, merged != remote)
    }

    /// Applies merged stores from `SyncManager`, emitting `storage.onChanged` for any changed keys.
    func applySync(_ mergedStores: [String: [String: String]]) {
        var didModify = false
        let allKeys = Set(persisted.stores.keys).union(mergedStores.keys)
        for syncKey in allKeys {
            let old = persisted.stores[syncKey] ?? [:]
            let next = mergedStores[syncKey] ?? [:]
            guard old != next else { continue }
            didModify = true
            if next.isEmpty {
                persisted.stores.removeValue(forKey: syncKey)
            } else {
                persisted.stores[syncKey] = next
            }
            var changes: [String: [String: Any]] = [:]
            for k in Set(old.keys).union(next.keys) where old[k] != next[k] {
                var change: [String: Any] = [:]
                if let o = old[k] { change["oldValue"] = Self.decodeJSON(o) }
                if let n = next[k] { change["newValue"] = Self.decodeJSON(n) }
                changes[k] = change
            }
            if !changes.isEmpty {
                emitChanges(changes, forSyncKey: syncKey)
            }
        }
        if didModify { save() }
    }

    private func emitChanges(_ changes: [String: [String: Any]], forSyncKey syncKey: String) {
        guard emitEvents else { return }
        let targets = extensionsBySyncKey[syncKey] ?? [syncKey]
        for extID in targets {
            ExtensionEventPush.shared.emit(Self.changedEvent, args: [changes], to: extID)
        }
    }

    private func notifyLocalChange() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}
