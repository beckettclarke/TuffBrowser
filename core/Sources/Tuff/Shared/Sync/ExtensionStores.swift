import Foundation

/// What extensions keep in `storage.sync`, as sync sends and merges it (the desktop app's `ExtensionSyncStorage`
/// keeps it).
enum ExtensionStores {
    static let didChange = Notification.Name("ExtensionSyncStorageDidChange")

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
}
