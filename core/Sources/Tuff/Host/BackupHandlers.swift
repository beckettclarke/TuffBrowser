import CryptoKit
import Foundation

// The core's part of Backup & Restore. The app packs and unpacks the files (windows/Tuff.App/Services/Backups.cs); only the
// core can open the vaults, and it's the one that would write over what was restored.

extension CoreHandlers {
    static let backup: [String: CoreServer.Handler] = [
        /// Writes everything down, and says how much there is. `keys` also asks for the vaults' keys: a backup of the
        /// passwords is useless without them, and the ones on disk open only for this Windows user.
        "backup.prepare": { p in
            saveEverything()
            func pages(_ list: [Bookmark]) -> Int { list.reduce(0) { $0 + ($1.isFolder ? $1.pages.count : $1.isSeparator ? 0 : 1) } }
            var answer: [String: Any] = [
                "bookmarks": BookmarkStore.shared.lists.values.reduce(0) { $0 + pages($1) },
                "history": HistoryStore.shared.count,
                "passwords": PasswordStore.shared.logins.count,
            ]
            if p.bool("keys") {
                answer["passwordsKey"] = json(PasswordStore.shared.exportKeyData()?.base64EncodedString())
                answer["autofillKey"] = json(AutofillStore.shared.exportKeyData()?.base64EncodedString())
            }
            return answer
        },
        /// Whether the vaults in an unpacked backup open with the keys beside them.
        "backup.check": { p in
            let folder = URL(fileURLWithPath: try p.string("folder"), isDirectory: true)
            func opens<Contents: Decodable>(_ name: String, as type: Contents.Type) -> Bool {
                switch PasswordStore.openSealed(file: folder.appendingPathComponent("\(name).sealed"), keyFile: folder.appendingPathComponent("\(name).key"), as: type) {
                case .missing, .opened: true
                case .unavailable, .unreadable: false
                }
            }
            return opens("passwords", as: PasswordStore.Vault.self) && opens("autofill", as: AutofillStore.Vault.self)
        },
        /// Moves the data of profiles that aren't there any more to others: `map` is from ID to ID.
        "backup.move": { p in
            let items = Set(p.strings("items").compactMap(BackupItem.init(rawValue:)))
            for (from, to) in p["map"] as? [String: String] ?? [:] {
                guard let from = UUID(uuidString: from), let to = UUID(uuidString: to), from != to else { continue }
                if items.contains(.bookmarks) { BookmarkStore.shared.moveAll(from: from, to: to) }
                if items.contains(.history) { HistoryStore.shared.moveAll(from: from, to: to) }
                if items.contains(.passwords) { AutofillStore.shared.moveAll(from: from, to: to) }
            }
            saveEverything()
            return true
        },
    ]

    /// The app put a backup's files in place just before it started the core. Before sync reads what it remembers of the
    /// old ones, or it would delete from the other devices what the backup hasn't got.
    nonisolated static func noticeRestore() {
        let file = Paths.appSupport.appendingPathComponent("restored-items.json")
        guard let data = try? Data(contentsOf: file) else { return }
        let items = (try? JSONDecoder().decode([String].self, from: data)) ?? BackupItem.allCases.map(\.rawValue)
        SyncManager.resetForRestore(Set(items.compactMap(BackupItem.init(rawValue:))))
        try? FileManager.default.removeItem(at: file)
    }
}
