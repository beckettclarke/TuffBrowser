import AppKit
import CommonCrypto
import CryptoKit
import WebKit

/// One kind of data a backup can hold. Each is a switch in Settings → Backup & Restore.
enum BackupItem: String, CaseIterable, Identifiable, Codable {
    case settings, spaces, tabs, bookmarks, history, passwords, cookies, extensions, sites, downloads
    var id: String { rawValue }

    var title: String {
        switch self {
        case .settings: "Settings & appearance"
        case .spaces: "Spaces, profiles & pinned tabs"
        case .tabs: "Open tabs"
        case .bookmarks: "Bookmarks"
        case .history: "History"
        case .passwords: "Passwords"
        case .cookies: "Cookies & logins"
        case .extensions: "Extensions"
        case .sites: "Site permissions & settings"
        case .downloads: "Downloads list"
        }
    }

    var detail: String {
        switch self {
        case .settings: "Every setting, the theme and the layout."
        case .spaces: "Spaces, profiles, favourites, folders and pinned tabs."
        case .tabs: "Each space’s open tabs. Include History to keep back and forward pages, closed tabs and the archive."
        case .bookmarks: "Every profile’s bookmarks and folders."
        case .history: "Every profile’s browsing history. Tab history also requires Open tabs."
        case .passwords: "Saved logins, addresses and cards, with the keys that unlock them."
        case .cookies: "Cookies of every profile, so you stay signed in to sites."
        case .extensions: "Installed extensions and their settings, not what they store inside pages."
        case .sites: "Camera, location and other permissions, zoom levels and per-site settings."
        case .downloads: "The list of downloads and torrents, not the downloaded files."
        }
    }

    var symbol: String {
        switch self {
        case .settings: "gearshape"
        case .spaces: "square.stack.3d.up"
        case .tabs: "square.on.square"
        case .bookmarks: "bookmark"
        case .history: "clock.arrow.circlepath"
        case .passwords: "key"
        case .cookies: "lock.open"
        case .extensions: "puzzlepiece.extension"
        case .sites: "hand.raised"
        case .downloads: "arrow.down.circle"
        }
    }

    /// Anyone holding the backup could sign in as you with this: it deserves a password.
    var isSensitive: Bool { self == .passwords || self == .cookies }

    /// Files and folders in Application Support that this item replaces, relative to it.
    /// Settings, open tabs and cookies live elsewhere or inside another item's file.
    var paths: [String] {
        switch self {
        case .settings: ["custom-bangs.json", "my-filters.txt"]
        case .tabs, .cookies: []
        case .spaces: ["session.json", "SessionHistory", "link-routes.json"]
        case .bookmarks: ["bookmarks.json", "reading-list.json"]
        case .history: ["history.json"]
        case .passwords: ["passwords.sealed", "passwords.key", AutofillStore.fileName, AutofillStore.keyName]
        case .extensions: [
            "extensions.json", "Extensions", "Unpacked", "extension-settings.json", "extension-commands.json",
            "extension-content-settings.json", "extension-declarative-content.json",
            "extension-dnr-disabled.json", "extension-sync-storage.json", "extension-gcm.json",
            "extension-session-values.json", "extension-event-subscriptions.json", ExtensionCookieAccess.fileName,
            "pkcs11-modules.json", "ManagedStorage", "PKCS11Modules",
        ]
        case .sites: ["site-permissions.json", "site-settings.json", "site-zoom.json", "site-mods.json"]
        case .downloads: ["downloads.json", "Torrents"]
        }
    }

    /// Open tabs go with the spaces they are in.
    var requires: BackupItem? { self == .tabs ? .spaces : nil }
}

/// What is inside a backup file (`manifest.json`).
struct BackupManifest: Codable {
    struct ProfileInfo: Codable {
        var id: UUID
        var name: String
    }

    static let currentFormat = 1

    var format = Self.currentFormat
    var appVersion: String
    var created: Date
    var items: [BackupItem]
    /// A short line per item ("142 bookmarks") for the restore list.
    var summaries: [String: String]
    var profiles: [ProfileInfo]
    /// Application Support paths and top-level payloads. Older backups recorded only
    /// Application Support paths or had no inventory at all.
    var files: [String]? = nil
}

struct BackupCookie: Codable {
    var name: String
    var value: String
    var domain: String
    var path: String
    var expires: Double?
    var secure: Bool
    var httpOnly: Bool
    var sameSite: String?

    init(_ cookie: HTTPCookie) {
        name = cookie.name
        value = cookie.value
        domain = cookie.domain
        path = cookie.path
        expires = cookie.expiresDate?.timeIntervalSince1970
        secure = cookie.isSecure
        httpOnly = cookie.isHTTPOnly
        sameSite = cookie.sameSitePolicy?.rawValue
    }

    var httpCookie: HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path,
        ]
        if let expires {
            let date = Date(timeIntervalSince1970: expires)
            guard date > Date() else { return nil }
            properties[.expires] = date
        }
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { properties[.sameSitePolicy] = HTTPCookieStringPolicy(rawValue: sameSite) }
        return HTTPCookie(properties: properties)
    }
}

/// One profile's cookies.
struct BackupCookieSet: Codable {
    var profile: UUID
    /// The profile used the browser's original website data store.
    var shared: Bool
    var cookies: [BackupCookie]
}

enum BackupError: LocalizedError {
    case notABackup
    case newerFormat
    case wrongPassword
    case unencryptedSensitiveRequiresConfirmation
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notABackup: "That file isn’t a Tuff backup."
        case .newerFormat: "This backup was made by a newer Tuff. Update Tuff to open it."
        case .wrongPassword: "That password is wrong."
        case .unencryptedSensitiveRequiresConfirmation:
            "Confirm creating an unencrypted backup before including passwords or cookies without a password."
        case .failed(let reason): reason
        }
    }
}

// MARK: - Password protection

/// A backup protected with a password: `TUFFBKUP`, a version byte, a salt, then the zip sealed
/// with AES-GCM under a key derived from the password.
enum BackupCrypto {
    private static let magic = Data("TUFFBKUP".utf8)
    private static let saltLength = 16
    private static let rounds: UInt32 = 250_000

    static func isProtected(_ data: Data) -> Bool { data.starts(with: magic) }

    static func seal(_ zip: Data, password: String) throws -> Data {
        var salt = Data(count: saltLength)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, saltLength, $0.baseAddress!) }
        guard status == errSecSuccess else { throw BackupError.failed("Couldn’t protect the backup.") }
        let box = try AES.GCM.seal(zip, using: try key(password: password, salt: salt))
        guard let combined = box.combined else { throw BackupError.failed("Couldn’t protect the backup.") }
        return magic + Data([1]) + salt + combined
    }

    static func open(_ data: Data, password: String) throws -> Data {
        let header = magic.count + 1 + saltLength
        guard isProtected(data), data.count > header + 28 else { throw BackupError.notABackup }
        let salt = data.subdata(in: (magic.count + 1)..<header)
        do {
            let box = try AES.GCM.SealedBox(combined: data.subdata(in: header..<data.count))
            return try AES.GCM.open(box, using: try key(password: password, salt: salt))
        } catch {
            throw BackupError.wrongPassword
        }
    }

    private static func key(password: String, salt: Data) throws -> SymmetricKey {
        var derived = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { saltBytes in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, &derived, derived.count
            )
        }
        guard status == kCCSuccess else { throw BackupError.failed("Couldn’t read the password.") }
        return SymmetricKey(data: derived)
    }
}

// MARK: - Zip

/// ditto's ZIP support, with a check of the archive first (also reads Safari's exports).
enum Zip {
    static func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw BackupError.failed(text.trimmed.isEmpty ? "Couldn’t pack the files." : text.trimmed)
        }
    }

    static func compress(_ folder: URL, to file: URL) throws {
        try run(["-c", "-k", "--norsrc", folder.path, file.path])
    }

    static func extract(_ file: URL, to folder: URL) throws {
        try run(["-x", "-k", file.path, folder.path])
    }

    /// Inspects a ZIP archive's Central Directory before extraction so a crafted archive can't
    /// plant symlinks, absolute paths, or `..` traversals during `ditto -x -k`.
    static func validateArchive(_ data: Data) throws {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 22 else { throw BackupError.notABackup }

        func u16(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }
        func u64(_ offset: Int) -> UInt64 {
            UInt64(u32(offset)) | (UInt64(u32(offset + 4)) << 32)
        }

        // Locate End of Central Directory (PK\x05\x06), scanning back up to max 64 KiB comment.
        let minOffset = max(0, count - 65_557)
        var eocdOffset: Int?
        var pos = count - 22
        while pos >= minOffset {
            if u32(pos) == 0x06054b50 {
                let commentLen = Int(u16(pos + 20))
                if pos + 22 + commentLen == count {
                    eocdOffset = pos
                    break
                }
            }
            pos -= 1
        }
        guard let eocd = eocdOffset else { throw BackupError.notABackup }

        var entryCount = UInt64(u16(eocd + 10))
        var cdSize = UInt64(u32(eocd + 12))
        var cdOffset = UInt64(u32(eocd + 16))

        // Handle ZIP64 archives if any field overflows standard 16/32-bit EOCD limits.
        if entryCount == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            guard eocd >= 20 else { throw BackupError.notABackup }
            let locator = eocd - 20
            guard u32(locator) == 0x07064b50 else { throw BackupError.notABackup }
            let z64Offset64 = u64(locator + 8)
            guard z64Offset64 <= UInt64(count), Int(z64Offset64) + 56 <= count else { throw BackupError.notABackup }
            let z64 = Int(z64Offset64)
            guard u32(z64) == 0x06064b50 else { throw BackupError.notABackup }
            entryCount = u64(z64 + 32)
            cdSize = u64(z64 + 40)
            cdOffset = u64(z64 + 48)
        }

        guard cdOffset <= UInt64(count), cdSize <= UInt64(count) - cdOffset else { throw BackupError.notABackup }
        var cursor = Int(cdOffset)
        let cdEnd = cursor + Int(cdSize)

        for _ in 0..<entryCount {
            guard cursor + 46 <= cdEnd, u32(cursor) == 0x02014b50 else { throw BackupError.notABackup }
            let nameLen = Int(u16(cursor + 28))
            let extraLen = Int(u16(cursor + 30))
            let commentLen = Int(u16(cursor + 32))
            let externalAttr = u32(cursor + 38)
            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            let next = nameEnd + extraLen + commentLen
            guard next <= cdEnd else { throw BackupError.notABackup }

            // Check Unix mode bits in external attributes: refuse symlinks and special files.
            let unixMode = (externalAttr >> 16) & 0o170000
            if unixMode != 0 && unixMode != 0o100000 && unixMode != 0o040000 {
                throw BackupError.notABackup
            }

            let nameSlice = bytes[nameStart..<nameEnd]
            if nameSlice.contains(0) { throw BackupError.notABackup }
            guard let name = String(bytes: nameSlice, encoding: .utf8), !name.isEmpty else {
                throw BackupError.notABackup
            }
            if name.hasPrefix("/") || name.hasPrefix("\\") {
                throw BackupError.notABackup
            }
            let components = name.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            if components.contains("..") {
                throw BackupError.notABackup
            }

            cursor = next
        }
    }
}

// MARK: - Creating

enum BackupBuilder {
    /// Whether `items` include credentials (passwords, cards or cookies) with no encryption password.
    static func requiresUnencryptedConfirmation(items: Set<BackupItem>, password: String?) -> Bool {
        items.contains(where: \.isSensitive) && (password?.isEmpty ?? true)
    }

    /// Writes a backup of `items` to `destination`; with a `password`, the file is encrypted.
    /// Creating an unencrypted backup that contains sensitive items (passwords, cards or cookies)
    /// requires passing `allowUnencryptedSensitive: true` after explicit user confirmation.
    @MainActor
    static func create(
        items requested: Set<BackupItem>, to destination: URL, password: String?,
        allowUnencryptedSensitive: Bool = false
    ) async throws {
        var items = requested
        if items.contains(.tabs) { items.insert(.spaces) }
        if requiresUnencryptedConfirmation(items: items, password: password), !allowUnencryptedSensitive {
            throw BackupError.unencryptedSensitiveRequiresConfirmation
        }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("tuff-backup-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        // What is on disk must be what is in memory.
        let state = BrowserState.shared
        if items.contains(.spaces) { state.saveNow(synchronously: true) }
        if items.contains(.bookmarks) { BookmarkStore.shared.saveNow(synchronously: true) }
        if items.contains(.history) { HistoryStore.shared.saveNow(synchronously: true) }
        if items.contains(.downloads) {
            DownloadManager.shared.saveNow()
            TorrentSession.shared.flushSync()
        }
        if items.contains(.settings) { AppSettings.shared.saveNow() }
        if items.contains(.extensions) { ExtensionSessionValues.saveIfNeeded() }
        if items.contains(.passwords) {
            // Passwords saved in web apps that Tuff hasn't taken in yet.
            WebAppPasswords.takeIn()
            PasswordStore.shared.flush()
            AutofillStore.shared.flush()
        }
        // A file that didn't save is older on disk than in Tuff: the backup would hold less than
        // it says (its counts come from memory) and nobody would know.
        let behind = DataFile.unsaved(among: items)
        if !behind.isEmpty {
            let names = BackupItem.allCases.filter(behind.contains).map { $0.title.lowercased() }
            throw BackupError.failed("Tuff couldn’t save your \(ListFormatter.localizedString(byJoining: names)) to disk, "
                + "so a backup now would be missing your latest changes. Free up disk space or check Tuff’s data folder, then try again.")
        }

        var summaries: [String: String] = [:]
        let files = staging.appendingPathComponent("files", isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)

        var copied: [String] = []
        for item in BackupItem.allCases where items.contains(item) {
            for path in item.paths {
                guard BackupSession.include(path, items: items) else { continue }
                let source = Paths.appSupport.appendingPathComponent(path)
                guard fm.fileExists(atPath: source.path) else { continue }
                let target = files.appendingPathComponent(path)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: target)
                copied.append(path)
            }
        }

        // On Developer ID-signed builds the vault keys live in the Keychain instead of on disk;
        // export them into the backup so restoring on another Mac can open the sealed vaults.
        if items.contains(.passwords) {
            let keyPairs: [(sealed: String, key: String, data: Data?)] = [
                ("passwords.sealed", "passwords.key", PasswordStore.shared.exportKeyData()),
                (AutofillStore.fileName, AutofillStore.keyName, AutofillStore.shared.exportKeyData()),
            ]
            for pair in keyPairs where copied.contains(pair.sealed) && !copied.contains(pair.key) {
                guard let keyData = pair.data else {
                    throw BackupError.failed("Tuff couldn’t access a vault key. Unlock your Mac and try the backup again.")
                }
                let target = files.appendingPathComponent(pair.key)
                try keyData.write(to: target, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                copied.append(pair.key)
            }
        }

        try BackupSession.filter(in: files, items: items)

        if items.contains(.settings) {
            guard let data = AppSettings.shared.exportData() else {
                throw BackupError.failed("Tuff couldn’t save your settings for this backup.")
            }
            try data.write(to: staging.appendingPathComponent("settings.json"))
            copied.append("settings.json")
        }
        if items.contains(.sites) {
            let answers = UserDefaults.standard.stringArray(forKey: ExternalAppLinks.defaultsKey) ?? []
            try JSONEncoder().encode(answers).write(to: staging.appendingPathComponent("external-app-links.json"))
            copied.append("external-app-links.json")
        }

        let profiles = state.profiles.filter { !$0.isPrivate }
        if items.contains(.cookies) {
            var sets: [BackupCookieSet] = []
            for profile in profiles {
                let cookies = await profile.dataStore.httpCookieStore.allCookies()
                sets.append(BackupCookieSet(profile: profile.id, shared: profile.usesSharedStore, cookies: cookies.map(BackupCookie.init)))
            }
            try JSONEncoder().encode(sets).write(to: staging.appendingPathComponent("cookies.json"))
            copied.append("cookies.json")
            summaries[BackupItem.cookies.rawValue] = plural(sets.reduce(0) { $0 + $1.cookies.count }, "cookie")
        }

        if items.contains(.settings) { summaries[BackupItem.settings.rawValue] = "Settings and theme" }
        // Every browser window's spaces go into session.json, not just this one's.
        let windows = BrowserState.normalWindows.contains { $0 === state } ? BrowserState.normalWindows : [state]
        let spaces = windows.flatMap(\.spaces)
        if items.contains(.spaces) {
            summaries[BackupItem.spaces.rawValue] = "\(plural(spaces.count, "space")), \(plural(profiles.count, "profile"))"
        }
        if items.contains(.tabs) {
            summaries[BackupItem.tabs.rawValue] = plural(spaces.flatMap(\.tabs).filter { $0.url != nil }.count, "tab")
        }
        if items.contains(.bookmarks) {
            let count = BookmarkStore.shared.lists.values.reduce(0) { $0 + $1.flatMap { $0.isFolder ? $0.pages : ($0.isSeparator ? [] : [$0]) }.count }
            summaries[BackupItem.bookmarks.rawValue] = plural(count, "bookmark")
        }
        if items.contains(.history) { summaries[BackupItem.history.rawValue] = plural(HistoryStore.shared.count, "page") }
        if items.contains(.passwords) { summaries[BackupItem.passwords.rawValue] = plural(PasswordStore.shared.logins.count, "login") }
        if items.contains(.extensions) { summaries[BackupItem.extensions.rawValue] = plural(ExtensionManager.shared.records.count, "extension") }

        let manifest = BackupManifest(
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            created: Date(),
            items: BackupItem.allCases.filter(items.contains),
            summaries: summaries,
            profiles: profiles.map { .init(id: $0.id, name: $0.name) },
            files: copied
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: staging.appendingPathComponent("manifest.json"))

        try await Task.detached(priority: .userInitiated) {
            try BackupValidation.validate(items: Set(manifest.items), files: files, root: staging)
            let zip = fm.temporaryDirectory.appendingPathComponent("tuff-backup-\(UUID().uuidString).zip")
            defer { try? fm.removeItem(at: zip) }
            try Zip.compress(staging, to: zip)
            var data = try Data(contentsOf: zip)
            if let password, !password.isEmpty { data = try BackupCrypto.seal(data, password: password) }
            try data.write(to: destination, options: .atomic)
        }.value
    }

    private static func plural(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}

enum BackupSession {
    // Both choices are required for any tab history, including external WebKit state.
    static func include(_ path: String, items: Set<BackupItem>) -> Bool {
        path != "SessionHistory" || items.isSuperset(of: [.tabs, .history])
    }

    /// Apply the same exclusions when creating a backup and when restoring a subset.
    /// Never fall back to an unfiltered file if reading or parsing it fails.
    static func filter(in files: URL, items: Set<BackupItem>) throws {
        guard items.contains(.spaces), !include("SessionHistory", items: items) else { return }
        let file = files.appendingPathComponent("session.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let data = try filtered(Data(contentsOf: file), keepTabs: items.contains(.tabs))
        try data.write(to: file, options: .atomic)
    }

    static func filtered(_ data: Data, keepTabs: Bool) throws -> Data {
        typealias Object = [String: Any]
        func scrub(_ value: Any) -> Any {
            if let list = value as? [Any] { return list.map(scrub) }
            guard var object = value as? Object else { return value }
            for key in ["closedWindows", "closedTabs", "archivedTabs", "history", "historyStored", "sessionState", "homeLanding"] {
                object[key] = nil
            }
            if !keepTabs {
                if var spaces = object["spaces"] as? [Object] {
                    for i in spaces.indices {
                        // In the unified tab area, pinned tabs (those with a home address) and
                        // folders of them sit among the open tabs: they are setup, not open tabs,
                        // and stay. Open tabs inside a folder go; so does a folder left empty.
                        func isPin(_ tab: Any) -> Bool { (tab as? Object)?["homeURL"] is String }
                        let pins = ((spaces[i]["tabItems"] as? [Object]) ?? []).compactMap { item -> Object? in
                            if let tab = item["tab"] { return isPin(tab) ? item : nil }
                            guard var folder = item["folder"] as? Object else { return nil }
                            let kept = ((folder["tabs"] as? [Any]) ?? []).filter(isPin)
                            guard !kept.isEmpty else { return nil }
                            folder["tabs"] = kept
                            return ["folder": folder]
                        }
                        spaces[i]["tabs"] = pins.flatMap { item -> [Any] in
                            if let tab = item["tab"] { return [tab] }
                            return ((item["folder"] as? Object)?["tabs"] as? [Any]) ?? []
                        }
                        spaces[i]["tabItems"] = pins.isEmpty ? nil : pins
                        spaces[i]["selected"] = nil
                        spaces[i]["split"] = nil
                    }
                    object["spaces"] = spaces
                }
                // A pinned tab may currently be browsing away from its saved address.
                if let home = object["homeURL"] as? String, object["url"] as? String != home {
                    object["url"] = home
                    object["title"] = ""
                }
            }
            return object.mapValues(scrub)
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object,
              root["spaces"] is [Object] else { throw BackupError.notABackup }
        return try JSONSerialization.data(withJSONObject: scrub(root))
    }
}

// MARK: - Opening

/// A backup file unpacked into a temporary folder, ready to be restored from.
struct OpenedBackup {
    let manifest: BackupManifest
    let folder: URL

    func discard() { try? FileManager.default.removeItem(at: folder) }
}

enum BackupReader {
    /// Whether the file needs a password.
    static func isProtected(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return BackupCrypto.isProtected((try? handle.read(upToCount: 8)) ?? Data())
    }

    /// A backup is somebody's file: nothing in it may point outside its folder.
    private static func containsSymbolicLink(_ folder: URL) -> Bool {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { return false }
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            return true
        }
        return false
    }

    static func open(_ file: URL, password: String?) async throws -> OpenedBackup {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let folder = fm.temporaryDirectory.appendingPathComponent("tuff-restore-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                var zip = file
                var temporary: URL?
                defer { if let temporary { try? fm.removeItem(at: temporary) } }
                let data = try Data(contentsOf: file)
                let zipData: Data
                if BackupCrypto.isProtected(data) {
                    let plain = try BackupCrypto.open(data, password: password ?? "")
                    let copy = fm.temporaryDirectory.appendingPathComponent("tuff-restore-\(UUID().uuidString).zip")
                    try plain.write(to: copy)
                    zip = copy
                    temporary = copy
                    zipData = plain
                } else if !data.starts(with: Data("PK".utf8)) {
                    throw BackupError.notABackup
                } else {
                    zipData = data
                }
                try Zip.validateArchive(zipData)
                do { try Zip.extract(zip, to: folder) } catch { throw BackupError.notABackup }

                guard !containsSymbolicLink(folder) else { throw BackupError.notABackup }
                guard let manifestData = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")) else { throw BackupError.notABackup }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                guard let manifest = try? decoder.decode(BackupManifest.self, from: manifestData) else { throw BackupError.notABackup }
                guard manifest.format <= BackupManifest.currentFormat else { throw BackupError.newerFormat }
                return OpenedBackup(manifest: manifest, folder: folder)
            } catch {
                try? fm.removeItem(at: folder)
                throw error
            }
        }.value
    }
}

// MARK: - Restoring

/// A restore is staged, then applied while Tuff starts, before anything has read the files it
/// replaces. Replacing them under a running browser would only have it write its own copies
/// back over them at quit.
enum BackupRestore {
    private struct Plan: Codable {
        var items: [BackupItem]
        /// Paths in Application Support the restore replaces (removed if the backup has none).
        var replace: [String]
        /// Subset of `replace` that actually had a staged copy in `PendingRestore/files/`.
        var present: Set<String> = []
        /// Set before touching `Before Restore` or Application Support so an interrupted run
        /// won't wipe `Before Restore` on retry.
        var started: Bool = false
        /// Paths whose replacement already finished in an earlier interrupted launch.
        var completed: Set<String> = []

        enum CodingKeys: String, CodingKey { case items, replace, present, started, completed }

        init(items: [BackupItem], replace: [String], present: Set<String> = [], started: Bool = false, completed: Set<String> = []) {
            self.items = items
            self.replace = replace
            self.present = present
            self.started = started
            self.completed = completed
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            items = try c.decode([BackupItem].self, forKey: .items)
            replace = try c.decode([String].self, forKey: .replace)
            present = try c.decodeIfPresent(Set<String>.self, forKey: .present) ?? []
            started = try c.decodeIfPresent(Bool.self, forKey: .started) ?? false
            completed = try c.decodeIfPresent(Set<String>.self, forKey: .completed) ?? []
        }
    }

    private static var pending: URL { Paths.appSupport.appendingPathComponent("PendingRestore", isDirectory: true) }

    private static let perProfile: Set<BackupItem> = [.bookmarks, .history, .passwords, .cookies]

    /// Where each profile of the backup that this Tuff doesn't have goes in a restore without
    /// the spaces and profiles: per-profile data (bookmarks, history, passwords, cookies) keyed
    /// to it would otherwise have no place to show. A profile of the same name takes it, else
    /// the first profile.
    static func profileMap(for manifest: BackupManifest, restoring items: Set<BackupItem>, into current: [(id: UUID, name: String)]) -> [UUID: UUID] {
        guard !items.contains(.spaces), !items.isDisjoint(with: perProfile), let first = current.first else { return [:] }
        let known = Set(current.map(\.id))
        var map: [UUID: UUID] = [:]
        for profile in manifest.profiles where !known.contains(profile.id) {
            let named = current.first { $0.name.localizedCaseInsensitiveCompare(profile.name) == .orderedSame }
            map[profile.id] = (named ?? first).id
        }
        return map
    }

    /// The other way round, for a restore of the spaces and profiles without some per-profile
    /// data: the bookmarks, history and passwords kept from this Tuff are keyed to its profiles,
    /// and those the backup doesn't have are gone after the restore. Each one's data goes to the
    /// backup's profile of the same name, else its first.
    static func keptProfileMap(for manifest: BackupManifest, restoring items: Set<BackupItem>, from current: [(id: UUID, name: String)]) -> [UUID: UUID] {
        guard items.contains(.spaces), !movable.subtracting(items).isEmpty, let first = manifest.profiles.first else { return [:] }
        let restored = Set(manifest.profiles.map(\.id))
        var map: [UUID: UUID] = [:]
        for profile in current where !restored.contains(profile.id) {
            let named = manifest.profiles.first { $0.name.localizedCaseInsensitiveCompare(profile.name) == .orderedSame }
            map[profile.id] = (named ?? first).id
        }
        return map
    }

    /// Per-profile data that can move from one profile to another at launch.
    private static let movable: Set<BackupItem> = [.bookmarks, .history, .passwords]

    /// What `keptProfileMap` decided, waiting for the next launch.
    struct KeptProfiles: Codable {
        /// The kinds of data kept from this Tuff (not restored), which are the ones that move.
        var items: [BackupItem]
        var map: [String: String]
    }

    @MainActor private static var currentProfiles: [(id: UUID, name: String)] {
        BrowserState.shared.profiles.filter { !$0.isPrivate }.map { ($0.id, $0.name) }
    }

    /// Profiles in the backup that this Tuff doesn't have (by ID or name), and the profile their
    /// bookmarks, history, passwords and cookies will join.
    @MainActor
    static func missingProfiles(in backup: OpenedBackup, restoring items: Set<BackupItem>) -> (names: [String], into: String)? {
        let current = currentProfiles
        let map = profileMap(for: backup.manifest, restoring: items, into: current)
        let unmatched = backup.manifest.profiles.filter { p in
            map[p.id].map { id in current.first { $0.id == id }?.name.localizedCaseInsensitiveCompare(p.name) != .orderedSame } ?? false
        }
        guard !unmatched.isEmpty, let first = current.first else { return nil }
        return (unmatched.map(\.name), first.name)
    }

    /// Ask before creating a plan or scheduling a relaunch. A cancelled save leaves
    /// the backup open and the next launch untouched.
    @MainActor
    static func stage(_ backup: OpenedBackup, items requested: Set<BackupItem>) async throws -> Bool {
        guard await canRestart() else { return false }
        var items = requested.intersection(backup.manifest.items)
        if !items.contains(.spaces) { items.remove(.tabs) }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: pending.appendingPathComponent("plan.json").path) else {
            throw BackupError.failed("A restore is already waiting. Restart Tuff to finish it.")
        }
        if fm.fileExists(atPath: pending.path) { try fm.removeItem(at: pending) }
        let files = pending.appendingPathComponent("files", isDirectory: true)
        let (replace, present): ([String], Set<String>)
        do {
            (replace, present) = try stageFiles(of: backup, items: items, into: files)
        } catch {
            try? fm.removeItem(at: pending)
            throw error
        }

        func carry(_ name: String) throws {
            let source = backup.folder.appendingPathComponent(name)
            if fm.fileExists(atPath: source.path) { try fm.copyItem(at: source, to: pending.appendingPathComponent(name)) }
        }
        if items.contains(.settings) { try carry("settings.json") }
        if items.contains(.sites) { try carry("external-app-links.json") }
        let map = profileMap(for: backup.manifest, restoring: items, into: currentProfiles)
        if items.contains(.cookies) {
            let source = backup.folder.appendingPathComponent("cookies.json")
            if fm.fileExists(atPath: source.path) {
                let sets = try JSONDecoder().decode([BackupCookieSet].self, from: Data(contentsOf: source))
                try JSONEncoder().encode(remap(sets, map)).write(to: pending.appendingPathComponent("cookies.json"))
            }
        }
        if !map.isEmpty {
            let pairs = Dictionary(uniqueKeysWithValues: map.map { ($0.key.uuidString, $0.value.uuidString) })
            try JSONEncoder().encode(pairs).write(to: pending.appendingPathComponent(profilesFileName))
        }
        let kept = keptProfileMap(for: backup.manifest, restoring: items, from: currentProfiles)
        if !kept.isEmpty {
            let pairs = Dictionary(uniqueKeysWithValues: kept.map { ($0.key.uuidString, $0.value.uuidString) })
            let record = KeptProfiles(items: BackupItem.allCases.filter { movable.contains($0) && !items.contains($0) }, map: pairs)
            try JSONEncoder().encode(record).write(to: pending.appendingPathComponent(keptProfilesFileName))
        }

        try JSONEncoder().encode(Plan(items: BackupItem.allCases.filter(items.contains), replace: replace, present: present))
            .write(to: pending.appendingPathComponent("plan.json"), options: .atomic)
        return true
    }

    /// Copies the files `items` own from the backup into `files` and says which paths the restore
    /// replaces and which of them it has a copy of. A backup that lacks a file its manifest
    /// lists, or whose data files don't read, is refused: restoring it would put an empty list
    /// in place of the user's bookmarks (or history, or passwords). A path an older backup (with
    /// no list of files) doesn't carry is left as it is rather than emptied.
    static func stageFiles(of backup: OpenedBackup, items: Set<BackupItem>, into files: URL) throws -> (replace: [String], present: Set<String>) {
        let fm = FileManager.default
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        let listed = backup.manifest.files.map(Set.init)
        var replace: [String] = []
        var present: Set<String> = []
        for item in BackupItem.allCases where items.contains(item) {
            for path in item.paths {
                let source = backup.folder.appendingPathComponent("files/" + path)
                let exists = fm.fileExists(atPath: source.path)
                if listed?.contains(path) == true, !exists {
                    throw BackupError.failed("This backup is incomplete: part of “\(item.title)” is missing from it. Nothing was restored.")
                }
                let included = BackupSession.include(path, items: items)
                // SessionHistory without tabs and history is deliberately cleared, as before.
                guard exists || listed != nil || !included else { continue }
                replace.append(path)
                guard included, exists else { continue }
                let target = files.appendingPathComponent(path)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: target)
                present.insert(path)
            }
        }
        try BackupValidation.validate(items: items, files: files, root: backup.folder)
        try BackupSession.filter(in: files, items: items)
        return (replace, present)
    }

    /// Cookie sets with their profiles passed through `map`; sets that land on the same profile
    /// become one (restoring a set replaces all of that profile's cookies).
    static func remap(_ sets: [BackupCookieSet], _ map: [UUID: UUID]) -> [BackupCookieSet] {
        var result: [BackupCookieSet] = []
        for var set in sets {
            if let target = map[set.profile] {
                set.profile = target
                set.shared = false
            }
            if let i = result.firstIndex(where: { $0.profile == set.profile }) {
                result[i].cookies += set.cookies
            } else {
                result.append(set)
            }
        }
        return result
    }

    private static let profilesFileName = "profiles.json"
    private static let keptProfilesFileName = "kept-profiles.json"

    /// After a restore without spaces and profiles: hands the data of the backup's profiles that
    /// this Tuff doesn't have to the ones `profileMap` chose when the restore was staged. After a
    /// restore of the spaces and profiles without some of their data: hands the data kept from
    /// this Tuff to the restored profiles `keptProfileMap` chose.
    @MainActor
    static func applyPendingProfiles(in pending: URL = pending) throws {
        let fm = FileManager.default
        let file = pending.appendingPathComponent(profilesFileName)
        if fm.fileExists(atPath: file.path) {
            let pairs = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
            moveProfiles(pairs, items: movable)
            try fm.removeItem(at: file)
        }
        let keptFile = pending.appendingPathComponent(keptProfilesFileName)
        if fm.fileExists(atPath: keptFile.path) {
            let kept = try JSONDecoder().decode(KeptProfiles.self, from: Data(contentsOf: keptFile))
            moveProfiles(kept.map, items: Set(kept.items))
            try fm.removeItem(at: keptFile)
        }
        finishIfDone(in: pending)
    }

    @MainActor
    private static func moveProfiles(_ pairs: [String: String], items: Set<BackupItem>) {
        for (old, new) in pairs {
            guard let old = UUID(uuidString: old), let new = UUID(uuidString: new), old != new else { continue }
            if items.contains(.bookmarks) { BookmarkStore.shared.moveAll(from: old, to: new) }
            if items.contains(.history) { HistoryStore.shared.moveAll(from: old, to: new) }
            if items.contains(.passwords) {
                PasswordStore.shared.moveAll(from: old, to: new)
                AutofillStore.shared.moveAll(from: old, to: new)
            }
        }
        if items.contains(.bookmarks) { BookmarkStore.shared.saveNow(synchronously: true) }
        if items.contains(.history) { HistoryStore.shared.saveNow(synchronously: true) }
        if items.contains(.passwords) {
            PasswordStore.shared.flush()
            AutofillStore.shared.flush()
        }
    }

    @MainActor
    static func canRestart() async -> Bool {
        // Recheck all windows after each prompt. Another document may have changed.
        while let browser = BrowserState.all.first(where: { $0.allTabs.contains { $0.pdf?.hasUnsavedChanges == true } }) {
            guard await browser.keepPDFChanges(in: browser.allTabs, before: "restore the backup") else { return false }
        }
        return true
    }

    /// Cancel a failed restore without destroying the evidence or the user's files.
    /// A marker makes rollback itself resumable if the disk becomes unavailable.
    @discardableResult
    static func setAside(in root: URL = Paths.appSupport) throws -> URL {
        let fm = FileManager.default
        let pending = root.appendingPathComponent("PendingRestore")
        let before = root.appendingPathComponent("Before Restore")
        let planFile = pending.appendingPathComponent("plan.json")
        let marker = pending.appendingPathComponent("cancelling")
        if !fm.fileExists(atPath: marker.path) { try Data().write(to: marker, options: .atomic) }
        let plan = try? JSONDecoder().decode(Plan.self, from: Data(contentsOf: planFile))
        if let plan, plan.started {
            let known = Set(BackupItem.allCases.flatMap(\.paths))
            // A vault key kept from the Keychain goes back beside its vault even if the backup had no key file.
            let keys = vaultKeys.filter { plan.replace.contains($0.sealed) && !plan.replace.contains($0.key) }.map(\.key)
            for path in (plan.replace + keys).reversed() where known.contains(path) {
                let original = before.appendingPathComponent(path)
                let current = root.appendingPathComponent(path)
                let staged = pending.appendingPathComponent("files/" + path)
                // Undo each rename in reverse order. Once the staged copy is back,
                // a retry cannot mistake the restored original for the replacement.
                if plan.present.contains(path), !fm.fileExists(atPath: staged.path),
                   fm.fileExists(atPath: current.path),
                   plan.completed.contains(path) || fm.fileExists(atPath: original.path) {
                    try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: current, to: staged)
                }
                if fm.fileExists(atPath: original.path), !fm.fileExists(atPath: current.path) {
                    try fm.moveItem(at: original, to: current)
                }
            }
        }
        // An unreadable plan cannot safely direct file moves. Leave both sets of
        // files intact and force fresh merges rather than uploading any gaps.
        if plan?.started != false {
            SyncManager.resetForRestore(Set(plan?.items ?? BackupItem.allCases), folder: root.appendingPathComponent("Sync"))
        }
        let saved = root.appendingPathComponent("Cancelled Restore " + UUID().uuidString)
        try fm.moveItem(at: pending, to: saved)
        return saved
    }

    /// Stop at the first failure. No store may open or save a partially replaced profile.
    /// Returns the items a finished restore brought back (none when nothing was waiting).
    @discardableResult
    static func applyPendingFiles(
        in root: URL = Paths.appSupport, keychain: (URL) -> VaultKeyBackend? = VaultKeyStorage.defaultBackend(for:)
    ) throws -> Set<BackupItem> {
        let fm = FileManager.default
        let pending = root.appendingPathComponent("PendingRestore")
        let beforeRestore = root.appendingPathComponent("Before Restore")
        let planFile = pending.appendingPathComponent("plan.json")
        guard fm.fileExists(atPath: pending.path) else { return [] }
        let contents = try fm.contentsOfDirectory(atPath: pending.path)
        if contents.contains("cancelling") {
            try setAside(in: root)
            return []
        }
        guard contents.contains("plan.json") else {
            // Staging never committed. Do not apply loose settings or cookies.
            try fm.removeItem(at: pending)
            return []
        }
        var plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: planFile))
        func persistPlan() throws {
            try JSONEncoder().encode(plan).write(to: planFile, options: .atomic)
        }
        if !plan.started {
            // Before the first move there is no possible interrupted rename. A missing
            // source is a failure even if the original file still exists.
            for path in plan.present where !fm.fileExists(atPath: pending.appendingPathComponent("files/" + path).path) {
                throw BackupError.failed("The staged copy of \(path) is missing.")
            }
            if fm.fileExists(atPath: beforeRestore.path) { try fm.removeItem(at: beforeRestore) }
            try fm.createDirectory(at: beforeRestore, withIntermediateDirectories: true)
            try keepVaultKeys(of: root, in: beforeRestore, replacing: plan.replace,
                              keychain: keychain(root))
            plan.started = true
            try persistPlan()
        }

        for path in plan.replace where !plan.completed.contains(path) {
            let current = root.appendingPathComponent(path)
            let staged = pending.appendingPathComponent("files/" + path)
            let kept = beforeRestore.appendingPathComponent(path)
            let stagedExists = fm.fileExists(atPath: staged.path)
            if plan.present.contains(path), !stagedExists {
                // A crash between rename and checkpoint leaves the replacement in place.
                guard fm.fileExists(atPath: current.path) else {
                    throw BackupError.failed("The staged copy of \(path) is missing.")
                }
            } else {
                if fm.fileExists(atPath: current.path) {
                    if fm.fileExists(atPath: kept.path) {
                        try fm.removeItem(at: current)
                    } else {
                        try fm.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.moveItem(at: current, to: kept)
                    }
                }
                if stagedExists {
                    try fm.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: staged, to: current)
                }
            }
            plan.completed.insert(path)
            try persistPlan()
        }
        let previous = root.appendingPathComponent("session.backup.json")
        if plan.replace.contains("session.json"), fm.fileExists(atPath: previous.path) {
            try fm.removeItem(at: previous)
        }
        // Restoring an older backup must not make Sync upload tombstones for items created since.
        SyncManager.resetForRestore(Set(plan.items), folder: root.appendingPathComponent("Sync"))
        let linksFile = pending.appendingPathComponent("external-app-links.json")
        if fm.fileExists(atPath: linksFile.path) {
            let answers = try JSONDecoder().decode([String].self, from: Data(contentsOf: linksFile))
            UserDefaults.standard.set(answers, forKey: ExternalAppLinks.defaultsKey)
            try fm.removeItem(at: linksFile)
        }
        let files = pending.appendingPathComponent("files")
        if fm.fileExists(atPath: files.path) { try fm.removeItem(at: files) }
        // Retain the completed plan until settings and cookies have also been consumed.
        finishIfDone(in: pending)
        return Set(plan.items)
    }

    /// The sealed vaults and the key files that open them.
    static let vaultKeys: [(sealed: String, key: String, kind: VaultKeyKind)] = [
        ("passwords.sealed", "passwords.key", .passwords),
        (AutofillStore.fileName, AutofillStore.keyName, .autofill),
    ]

    /// Signed builds keep a vault's key in the Keychain, not beside the vault, and opening a
    /// restored vault puts its own key there in place of the old one. So before a restore replaces
    /// a vault, its current key is written into `Before Restore` next to it: a rolled-back restore
    /// (or the user, from `Before Restore`) can still open the vault the restore replaced.
    static func keepVaultKeys(of root: URL, in before: URL, replacing replace: [String], keychain: VaultKeyBackend?) throws {
        guard let keychain else { return }
        let fm = FileManager.default
        for pair in vaultKeys where replace.contains(pair.sealed) {
            guard fm.fileExists(atPath: root.appendingPathComponent(pair.sealed).path),
                  !fm.fileExists(atPath: root.appendingPathComponent(pair.key).path) else { continue }
            switch keychain.read(kind: pair.kind) {
            case .found(let data):
                let target = before.appendingPathComponent(pair.key)
                try data.write(to: target, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            case .missing:
                continue
            case .unavailable:
                // Restoring now would lose the only key to the vault it replaces.
                throw BackupError.failed("The Keychain couldn’t be read, so the passwords this restore replaces couldn’t be kept. Unlock your Mac and open Tuff again.")
            }
        }
    }

    /// Before the session is restored: puts the backed-up settings in.
    static func applyPendingSettings(in pending: URL = pending) throws {
        let file = pending.appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let data = try Data(contentsOf: file)
        guard AppSettings.shared.importData(data) else {
            throw BackupError.failed("The backed-up settings couldn’t be read.")
        }
        AppSettings.shared.saveNow()
        try FileManager.default.removeItem(at: file)
        finishIfDone(in: pending)
    }

    private static var cookieFile: URL { pending.appendingPathComponent("cookies.json") }

    static func pendingCookies() throws -> [BackupCookieSet]? {
        guard FileManager.default.fileExists(atPath: cookieFile.path) else { return nil }
        return try JSONDecoder().decode([BackupCookieSet].self, from: Data(contentsOf: cookieFile))
    }

    @MainActor
    static func applyPendingCookies(_ sets: [BackupCookieSet]) async throws {
        await replaceCookies(sets, in: BrowserState.shared.profiles)
        // Checkpoint the new session cookies before discarding the restore marker.
        await withCheckedContinuation { done in SessionCookies.save { done.resume() } }
        try FileManager.default.removeItem(at: cookieFile)
        finishIfDone()
    }

    @MainActor
    static func replaceCookies(_ sets: [BackupCookieSet], in profiles: [Profile]) async {
        for set in sets {
            let store: WKWebsiteDataStore
            if let profile = profiles.first(where: { $0.id == set.profile }) {
                store = profile.dataStore
            } else if set.shared {
                store = DataStores.website
            } else {
                continue
            }
            let cookieStore = store.httpCookieStore
            for old in await cookieStore.allCookies() { await cookieStore.deleteCookie(old) }
            let restored = set.cookies.compactMap(\.httpCookie)
            for cookie in restored { await cookieStore.setCookie(cookie) }
            NSLog("Tuff: restored \(restored.count) cookies into \(set.profile)")
        }
    }

    private static func finishIfDone(in pending: URL = pending) {
        let fm = FileManager.default
        guard let left = try? fm.contentsOfDirectory(atPath: pending.path) else { return }
        if left.filter({ $0 != ".DS_Store" && $0 != "plan.json" }).isEmpty { try? fm.removeItem(at: pending) }
    }

    /// Quits Tuff, then opens it again, which applies what is staged.
    static func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open -n \"$2\"",
            "tuff-relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ]
        try? process.run()
        AppDelegate.shared?.quitWithoutAsking()
    }
}
