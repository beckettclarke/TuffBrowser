import Foundation

/// Read the actual payloads without opening any live stores. A normal launch can recover the
/// readable part of a list. A restore must not replace a good file with that partial result.
enum BackupValidation {
    static func validate(items: Set<BackupItem>, files: URL, root: URL, profiles: [BackupManifest.ProfileInfo]) throws {
        for item in items {
            do {
                for path in item.paths where path.hasSuffix(".json") {
                    let file = files.appendingPathComponent(path)
                    if FileManager.default.fileExists(atPath: file.path) || path == "session.json" {
                        try validateJSON(file, profiles: profiles)
                    }
                }
                switch item {
                case .passwords:
                    try validateVault(PasswordStore.Vault.self, in: files, sealed: "passwords.sealed", key: "passwords.key")
                    try validateVault(AutofillStore.Vault.self, in: files, sealed: AutofillStore.fileName, key: AutofillStore.keyName)
                case .settings:
                    try validateJSON(root.appendingPathComponent("settings.json"))
                case .cookies:
                    try validateJSON(root.appendingPathComponent("cookies.json"))
                case .sites:
                    try validateJSON(root.appendingPathComponent("external-app-links.json"))
                default: break
                }
            } catch {
                throw BackupError.failed("The backup’s “\(item.title)” data is missing or damaged. No files were replaced.")
            }
        }
    }

    private static func validateVault<T: Decodable>(_ type: T.Type, in files: URL, sealed: String, key: String) throws {
        let file = files.appendingPathComponent(sealed)
        let keyFile = files.appendingPathComponent(key)
        guard FileManager.default.fileExists(atPath: file.path) || FileManager.default.fileExists(atPath: keyFile.path) else { return }
        // The copy has to open on another Mac, with only the key it carries.
        guard case .opened(_, _, 0) = PasswordStore.openSealed(file: file, keyFile: keyFile, as: type) else {
            throw BackupError.notABackup
        }
    }

    private static func validateJSON(_ file: URL, profiles: [BackupManifest.ProfileInfo] = []) throws {
        let data = try Data(contentsOf: file)
        let decoder = JSONDecoder()
        let dropped = DropCounter()
        decoder.userInfo[DropCounter.key] = dropped
        func check<T: Decodable>(_ type: T.Type) throws {
            _ = try decoder.decode(type, from: data)
        }
        switch file.lastPathComponent {
        case "bookmarks.json":
            let lists = try decoder.decode([String: [Bookmark]].self, from: data)
            guard lists.keys.allSatisfy({ UUID(uuidString: $0) != nil }) else { throw BackupError.notABackup }
        case "session.json":
            let session = try decoder.decode(BrowserState.SessionSnapshot.self, from: data)
            // The profile destinations shown in Settings must be the ones that will exist.
            let saved = session.profiles?.map { BackupManifest.ProfileInfo(id: $0.id, name: $0.name) }
            guard !session.spaces.isEmpty, !profiles.isEmpty, saved == profiles else { throw BackupError.notABackup }
        case "settings.json": try check(AppSettings.Bundle.self)
        case "cookies.json": try check([BackupCookieSet].self)
        case "external-app-links.json": try check([String].self)
        case "custom-bangs.json": try check([Bang].self)
        case "link-routes.json": try check([LinkRouteRule].self)
        case "reading-list.json": try check([String: [ExtensionReadingList.Entry]].self)
        case "history.json": try check([HistoryEntry].self)
        case "downloads.json": try check([DownloadManager.Saved].self)
        case "site-settings.json": try check(SiteSettings.Saved.self)
        case "site-permissions.json": try check([SitePermissions.Entry].self)
        case "site-devices.json": try check([DevicePermissions.Grant].self)
        case "site-mods.json": try check([SiteMod].self)
        case "site-zoom.json": try check([String: Double].self)
        case "extensions.json": try check([ExtensionRecord].self)
        case "extension-settings.json": try check(ExtensionSettings.Saved.self)
        case "extension-commands.json": try check([String: [String: ExtensionCommands.Change]].self)
        case "extension-content-settings.json": try check([String: [ExtensionContentSettings.Change]].self)
        case "extension-dnr-disabled.json": try check([String: [String: [Int]]].self)
        case "extension-sync-storage.json": try check(ExtensionSyncStorage.Persisted.self)
        case "extension-gcm.json": try check(ExtensionGCM.PersistedState.self)
        case "extension-redirects.json": try check([String: [String]].self)
        case "extension-event-subscriptions.json": try check([String: [String]].self)
        case ExtensionCookieAccess.fileName: try check([ExtensionCookieAccess.Relaxed].self)
        case "pkcs11-modules.json": try check([String: ExtensionPKCS11.InstalledRecord].self)
        case "extension-declarative-content.json":
            guard try JSONSerialization.jsonObject(with: data) is [String: [[String: Any]]] else { throw BackupError.notABackup }
        case "extension-session-values.json":
            guard try JSONSerialization.jsonObject(with: data) is [String: [String: [String: Any]]] else { throw BackupError.notABackup }
        default: throw BackupError.notABackup
        }
        guard dropped.count == 0 else { throw BackupError.notABackup }
    }
}
