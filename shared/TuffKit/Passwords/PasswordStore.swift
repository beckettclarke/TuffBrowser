import CryptoKit
import Foundation
import Observation

/// A saved sign-in for one site.
struct SavedLogin: Codable, Identifiable, Equatable {
    var id = UUID()
    /// `scheme://host[:port]`, as `URL.webOrigin` makes it.
    var origin: String
    var username: String
    var password: String
    var created = Date()
    var lastUsed: Date?
    /// Optional TOTP secret (raw Base32 or `otpauth://totp/...` URI) for 2FA one-time codes.
    var totpSecret: String? = nil

    var host: String { URL(string: origin)?.host(percentEncoded: false) ?? origin }
    /// The host without "www.", for lists.
    var displayName: String { URL(string: origin)?.displayHost ?? origin }
}

/// A saved sign-in read from another browser or a CSV export.
struct ImportedLogin {
    /// The site, as the browser kept it (`https://example.com/login`, or a bare host from a CSV).
    var address: String
    var username: String
    var password: String
    /// A one-time code secret (Safari's and 1Password's exports carry them).
    var totp: String? = nil
}

/// Another Tuff's vault, which a store only looks into: it reads it, never writes it, and hands its changes over
/// (desktop: an installed web app's, `WebAppVault`).
protocol BorrowedVault: AnyObject {
    func read() -> PasswordStore.Vault
    /// It was written since the last `read`.
    var hasChanged: Bool { get }
    func saved(origin: String, username: String, password: String, totp: String?)
    func used(origin: String, username: String)
    func neverSave(_ origin: String)
}

/// Saved passwords, shared across all profiles (and Incognito windows).
///
/// They are kept encrypted (AES-GCM) in `passwords.sealed`. Where the app says so (`PasswordHost`:
/// Developer ID-signed builds, the iPhone app) the encryption key lives in the Keychain, off disk
/// and out of reach of other apps; elsewhere (local Debug builds of the Mac app, tests) it is in
/// `passwords.key` (0600) beside the vault, so rebuilds never trigger login-password prompts.
@Observable
final class PasswordStore {
    static let shared: PasswordStore = PasswordHost.borrowedVault.map { PasswordStore(borrowing: $0) } ?? PasswordStore()

    private(set) var logins: [SavedLogin] = []
    /// Sites never to offer saving for.
    private(set) var never: [String] = []

    @ObservationIgnored private let file: URL
    @ObservationIgnored private let keyFile: URL
    @ObservationIgnored private let keychain: VaultKeyBackend?
    @ObservationIgnored private var key: SymmetricKey?
    @ObservationIgnored private let queue = DispatchQueue(label: "tuff.passwords-save")
    @ObservationIgnored private let borrowed: BorrowedVault?

    struct Vault: Codable {
        var logins: [SavedLogin] = []
        var never: [String] = []

        init(logins: [SavedLogin], never: [String]) {
            self.logins = logins
            self.never = never
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let rawLogins = try container.decodeLossyList(SavedLogin.self, forKey: .logins) ?? []
            logins = Self.deduplicate(rawLogins)
            // Older vaults kept `never` either as plain origins or as `{ origin, profile? }` objects.
            struct LegacyNeverSave: Decodable { var origin: String }
            let rawNever: [String]
            if let origins = try? container.decode([String].self, forKey: .never) {
                rawNever = origins
            } else if let entries = try? container.decode([LegacyNeverSave].self, forKey: .never) {
                rawNever = entries.map(\.origin)
            } else {
                rawNever = []
            }
            never = Array(Set(rawNever)).sorted()
        }

        /// Collapses exact duplicate credentials left over from per-profile vaults while keeping
        /// distinct passwords and 2FA codes.
        private static func deduplicate(_ list: [SavedLogin]) -> [SavedLogin] {
            struct Key: Hashable {
                let origin, username, password: String
                let totp: String?
            }
            var seen: [Key: Int] = [:]
            var result: [SavedLogin] = []
            for login in list {
                let key = Key(origin: login.origin, username: login.username, password: login.password, totp: login.totpSecret)
                if let index = seen[key] {
                    if login.created < result[index].created { result[index].created = login.created }
                    if let used = login.lastUsed, used > (result[index].lastUsed ?? .distantPast) {
                        result[index].lastUsed = used
                    }
                } else {
                    seen[key] = result.count
                    result.append(login)
                }
            }
            return result
        }
    }

    /// The sealed file is there but couldn't be read just now (a read error, not damage): it is
    /// left exactly as it is, nothing is written over it, and sync leaves passwords alone. Each
    /// change tries to open it again, and keeps what was done meanwhile once it opens.
    private(set) var unavailable = false
    /// The file couldn't be opened, or some logins in it couldn't be read; it was set aside
    /// (`passwords-unreadable-<date>.sealed`, with its key) and Tuff went on without them.
    @ObservationIgnored private(set) var loadDamaged = false

    enum Opened {
        case missing
        case opened(Vault, SymmetricKey, dropped: Int)
        /// A read error that may pass: keep everything as it is.
        case unavailable
        /// No key, the wrong key, or damaged: it will never open as it is.
        case unreadable
    }

    convenience init(folder: URL = Paths.appSupport) {
        self.init(folder: folder, keychain: PasswordHost.keychain(for: folder))
    }

    init(folder: URL, keychain: VaultKeyBackend?) {
        file = folder.appendingPathComponent("passwords.sealed")
        keyFile = folder.appendingPathComponent("passwords.key")
        self.keychain = keychain
        borrowed = nil
        switch Self.open(file: file, keyFile: keyFile, keychain: keychain) {
        case .missing:
            break
        case let .opened(vault, key, dropped):
            self.key = key
            logins = vault.logins
            never = vault.never
            if dropped > 0 {
                // The next save writes the logins that could be read; keep the whole vault.
                setAside(keepingOriginal: true)
                loadDamaged = true
                DataFile.reportDamage(.passwords, dropped: dropped)
            }
        case .unavailable:
            unavailable = true
            DataFile.reportDamage(.passwords, dropped: 0, resync: false)
        case .unreadable:
            // Move the vault and its key out of the way together, so the pair is never lost
            // and a new key never replaces the one that opens it.
            setAside(keepingOriginal: false)
            loadDamaged = true
            DataFile.reportDamage(.passwords, dropped: 0)
        }
    }

    static func open(file: URL, keyFile: URL, keychain: VaultKeyBackend? = nil) -> Opened {
        switch openSealed(file: file, keyFile: keyFile, keychain: keychain, kind: .passwords, as: Vault.self) {
        case .missing: .missing
        case let .opened(vault, key, dropped): .opened(vault, key, dropped: dropped)
        case .unavailable: .unavailable
        case .unreadable: .unreadable
        }
    }

    enum OpenedFile<Contents> {
        case missing
        case opened(Contents, SymmetricKey, dropped: Int)
        case unavailable
        case unreadable
    }

    /// Opens a sealed vault using either its Keychain key (Developer ID builds) or the key file
    /// beside it, migrating a disk key into the Keychain once it opens the vault. Tells a read
    /// error that may pass (`unavailable`: leave it alone) from one that won't (`unreadable`: no
    /// key, the wrong key, or damaged). Also used for `AutofillStore`'s file.
    static func openSealed<Contents: Decodable>(
        file: URL, keyFile: URL, keychain: VaultKeyBackend? = nil, kind: VaultKeyKind? = nil, as type: Contents.Type
    ) -> OpenedFile<Contents> {
        let files = FileManager.default
        let name = file.lastPathComponent
        guard files.fileExists(atPath: file.path) else { return .missing }
        let sealed: Data
        do { sealed = try Data(contentsOf: file) } catch {
            NSLog("Tuff: couldn’t read \(name): \(error.localizedDescription)")
            return .unavailable
        }
        guard let box = try? AES.GCM.SealedBox(combined: sealed) else {
            NSLog("Tuff: \(name) is not a valid sealed box")
            return .unreadable
        }

        func decode(_ data: Data, key: SymmetricKey) -> OpenedFile<Contents> {
            let counter = DropCounter()
            let decoder = JSONDecoder()
            decoder.userInfo[DropCounter.key] = counter
            guard let contents = try? decoder.decode(Contents.self, from: data) else {
                NSLog("Tuff: \(name) opened but couldn’t be read")
                return .unreadable
            }
            return .opened(contents, key, dropped: counter.count)
        }

        let hasDiskKey = files.fileExists(atPath: keyFile.path)
        var diskKeyFailed = false
        if hasDiskKey {
            let keyData: Data
            do { keyData = try Data(contentsOf: keyFile) } catch {
                NSLog("Tuff: couldn’t read \(keyFile.lastPathComponent): \(error.localizedDescription)")
                return .unavailable
            }
            if keyData.count == 32 {
                let key = SymmetricKey(data: keyData)
                if let plain = try? AES.GCM.open(box, using: key) {
                    let result = decode(plain, key: key)
                    if case .opened = result, let keychain, let kind {
                        // Migrate the disk key into the Keychain and remove the plaintext key file.
                        if keychain.save(keyData, kind: kind) {
                            try? files.removeItem(at: keyFile)
                        }
                    }
                    return result
                }
            }
            diskKeyFailed = true
        }

        if let keychain, let kind {
            switch keychain.read(kind: kind) {
            case .unavailable:
                return .unavailable
            case .found(let keyData) where keyData.count == 32:
                let key = SymmetricKey(data: keyData)
                if let plain = try? AES.GCM.open(box, using: key) {
                    let result = decode(plain, key: key)
                    if case .opened = result, diskKeyFailed {
                        try? files.removeItem(at: keyFile)
                    }
                    return result
                }
            case .found, .missing:
                break
            }
        }

        if !hasDiskKey && keychain == nil {
            NSLog("Tuff: \(name) has no \(keyFile.lastPathComponent) beside it")
        } else {
            NSLog("Tuff: \(name) doesn’t open with its key")
        }
        return .unreadable
    }

    /// A view of another Tuff's vault.
    init(borrowing vault: BorrowedVault) {
        file = URL(fileURLWithPath: "/dev/null")
        keyFile = file
        keychain = nil
        borrowed = vault
        let contents = vault.read()
        logins = contents.logins
        never = contents.never
    }

    /// Reads a borrowed vault again if it was written since. Before each lookup (a sign-in field getting
    /// focus): one look at the file's date.
    private func refreshBorrowed() {
        guard let borrowed, borrowed.hasChanged else { return }
        let contents = borrowed.read()
        logins = contents.logins
        never = contents.never
    }

    /// Whether changes can be written now (Tuff's vault isn't in a read error).
    var canWrite: Bool { borrowed == nil && reopenIfPossible() }

    private func setAside(keepingOriginal: Bool) {
        let stamp = DataFile.stamp()
        DataFile.setAside(file, keepingOriginal: keepingOriginal, stamp: stamp)
        if FileManager.default.fileExists(atPath: keyFile.path) {
            DataFile.setAside(keyFile, keepingOriginal: keepingOriginal, stamp: stamp)
        } else if let keychain, case .found(let data) = keychain.read(kind: .passwords) {
            let asideKey = keyFile.deletingLastPathComponent().appendingPathComponent("passwords-unreadable-\(stamp).key")
            try? data.write(to: asideKey, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: asideKey.path)
        }
        if !keepingOriginal { keychain?.delete(kind: .passwords) }
    }

    /// While `unavailable`: opens the file if it can be read now, keeping the changes made since.
    private func reopenIfPossible() -> Bool {
        guard unavailable else { return true }
        switch Self.open(file: file, keyFile: keyFile, keychain: keychain) {
        case .unavailable:
            return false
        case let .opened(vault, key, _):
            self.key = key
            let changed = Set(logins.map(\.id))
            logins = vault.logins.filter { !changed.contains($0.id) } + logins
            never = Array(Set(vault.never + never)).sorted()
        case .missing:
            break
        case .unreadable:
            setAside(keepingOriginal: false)
            loadDamaged = true
        }
        unavailable = false
        return true
    }

    // MARK: Lookup

    /// Logins for a page's origin: those saved for exactly that origin first, then ones from
    /// other parts of the same site (accounts.example.com for www.example.com) over the same
    /// scheme, most recently used first. "Same site" follows the Public Suffix List, so
    /// alice.github.io never gets bob.github.io's passwords.
    func logins(for origin: String) -> [SavedLogin] {
        refreshBorrowed()
        guard let url = URL(string: origin), let scheme = url.scheme,
              let host = url.host(percentEncoded: false) else { return [] }
        let exact = logins.filter { $0.origin == origin }
        let sameSite = logins.filter {
            guard $0.origin != origin, let other = URL(string: $0.origin), other.scheme == scheme,
                  let otherHost = other.host(percentEncoded: false) else { return false }
            return PublicSuffix.sameSite(host, otherHost)
        }
        let recent: (SavedLogin, SavedLogin) -> Bool = { ($0.lastUsed ?? $0.created) > ($1.lastUsed ?? $1.created) }
        return exact.sorted(by: recent) + sameSite.sorted(by: recent)
    }

    func login(withID id: UUID) -> SavedLogin? { logins.first { $0.id == id } }

    func isNever(_ origin: String) -> Bool {
        refreshBorrowed()
        return never.contains(origin)
    }

    // MARK: Changes

    /// Saves a sign-in, replacing the password of the same username on the same site.
    @discardableResult
    func save(origin: String, username: String, password: String, totpSecret: String? = nil) -> SavedLogin {
        let cleanTOTP = totpSecret?.trimmed.isEmpty == false ? totpSecret?.trimmed : nil
        // Migrating from per-profile vaults can leave two different credentials for one account.
        // Prefer the exact password, then the most recent entry shown by the update prompt.
        let matches = logins.indices.filter {
            logins[$0].origin == origin && logins[$0].username == username
        }
        let index = matches.max { a, b in
            let x = logins[a], y = logins[b]
            if (x.password == password) != (y.password == password) { return y.password == password }
            return (x.lastUsed ?? x.created) < (y.lastUsed ?? y.created)
        }
        if let index {
            logins[index].password = password
            if let cleanTOTP { logins[index].totpSecret = cleanTOTP }
            logins[index].lastUsed = Date()
            persist()
            borrowed?.saved(origin: origin, username: username, password: password, totp: cleanTOTP)
            return logins[index]
        }
        let login = SavedLogin(origin: origin, username: username, password: password, totpSecret: cleanTOTP)
        logins.append(login)
        never.removeAll { $0 == origin }
        persist()
        borrowed?.saved(origin: origin, username: username, password: password, totp: cleanTOTP)
        return login
    }

    func update(_ id: UUID, username: String, password: String, totpSecret: String? = nil) {
        guard let index = logins.firstIndex(where: { $0.id == id }) else { return }
        logins[index].username = username
        logins[index].password = password
        if let totpSecret {
            let trimmed = totpSecret.trimmed
            logins[index].totpSecret = trimmed.isEmpty ? nil : trimmed
        }
        persist()
    }

    func markUsed(_ id: UUID) {
        guard let index = logins.firstIndex(where: { $0.id == id }) else { return }
        logins[index].lastUsed = Date()
        persist()
        let login = logins[index]
        borrowed?.used(origin: login.origin, username: login.username)
    }

    func remove(_ id: UUID) {
        logins.removeAll { $0.id == id }
        persist()
    }

    /// Removes saved logins matching the browsingData filter (optional `since` date, `origins` or `excludeOrigins`).
    func remove(since: Date? = nil, origins: Set<String>? = nil, excludeOrigins: Set<String>? = nil) {
        let before = logins.count
        let normalizedOrigins = origins.map { Set($0.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) }) }
        let normalizedExcluded = excludeOrigins.map { Set($0.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) }) }
        logins.removeAll { login in
            if let since, login.created < since { return false }
            let origin = login.origin.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let normalizedOrigins, !normalizedOrigins.contains(origin) { return false }
            if let normalizedExcluded, normalizedExcluded.contains(origin) { return false }
            return true
        }
        if logins.count != before { persist() }
    }

    func neverSave(_ origin: String) {
        guard !isNever(origin) else { return }
        never.append(origin)
        never.sort()
        persist()
        borrowed?.neverSave(origin)
    }

    func removeNever(_ origin: String) {
        never.removeAll { $0 == origin }
        persist()
    }

    /// What sync brought: logins to add or replace (by ID), and ones deleted elsewhere.
    func applySync(_ upserts: [SavedLogin], removing removals: Set<UUID>) {
        guard !upserts.isEmpty || !removals.isEmpty else { return }
        logins.removeAll { removals.contains($0.id) }
        for login in upserts {
            if let index = logins.firstIndex(where: { $0.id == login.id }) { logins[index] = login } else { logins.append(login) }
        }
        persist()
    }

    /// Posted whenever passwords change (sync uploads the changes).
    static let didChange = Notification.Name("TuffPasswordsChanged")

    // MARK: CSV

    /// Reads the CSV Chrome, Safari, Firefox and 1Password export (a header row naming the
    /// columns: url / website, username / login, password). Returns how many were added or
    /// changed.
    @discardableResult
    func importCSV(_ text: String) -> Int {
        importLogins(Self.parseCSV(text))
    }

    /// The sign-ins in a passwords CSV, with their one-time code secrets when it has them
    /// (Safari's "OTPAuth" column, 1Password's "otpauth").
    static func parseCSV(_ text: String) -> [ImportedLogin] {
        let rows = CSV.parse(text)
        guard let header = rows.first?.map({ $0.lowercased().trimmed }) else { return [] }
        func column(_ names: [String]) -> Int? { header.firstIndex { names.contains($0) } }
        guard let urlColumn = column(["url", "website", "login_uri", "web site", "origin"]),
              let userColumn = column(["username", "login", "login_username", "user name", "email"]),
              let passwordColumn = column(["password", "login_password"]) else { return [] }
        let totpColumn = column(["otpauth", "totp", "login_totp", "otp", "one-time password"])
        return rows.dropFirst().compactMap { row in
            guard row.count > max(urlColumn, userColumn, passwordColumn) else { return nil }
            let totp = totpColumn.flatMap { row.indices.contains($0) ? row[$0].trimmed : nil }
            return ImportedLogin(address: row[urlColumn].trimmed, username: row[userColumn].trimmed, password: row[passwordColumn],
                                 totp: totp?.isEmpty == false ? totp : nil)
        }
    }

    /// Adds sign-ins brought over from another browser or a CSV: a new one is added, the same
    /// username on the same site takes the imported password. Returns how many were added or
    /// changed.
    @discardableResult
    func importLogins(_ imported: [ImportedLogin]) -> Int {
        var count = 0
        for item in imported {
            let address = item.address.trimmed
            let url = URL(string: address.contains("://") ? address : "https://" + address)
            guard let origin = url?.webOrigin, !item.password.isEmpty else { continue }
            let username = item.username.trimmed
            let matches = logins.indices.filter { logins[$0].origin == origin && logins[$0].username == username }
            if let index = matches.max(by: { a, b in
                let x = logins[a], y = logins[b]
                if (x.password == item.password) != (y.password == item.password) { return y.password == item.password }
                return (x.lastUsed ?? x.created) < (y.lastUsed ?? y.created)
            }) {
                let addsCode = item.totp != nil && logins[index].totpSecret == nil
                guard logins[index].password != item.password || addsCode else { continue }
                logins[index].password = item.password
                if addsCode { logins[index].totpSecret = item.totp }
            } else {
                logins.append(SavedLogin(origin: origin, username: username, password: item.password, totpSecret: item.totp))
            }
            count += 1
        }
        if count > 0 { persist() }
        return count
    }

    /// All saved passwords in the CSV format the import reads (and Chrome writes).
    func exportCSV() -> String {
        var lines = ["name,url,username,password"]
        for login in logins {
            lines.append([login.displayName, login.origin + "/", login.username, login.password].map(CSV.escape).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Disk

    /// The raw 32-byte encryption key for backups, if the vault has one.
    func exportKeyData() -> Data? {
        if let key { return key.withUnsafeBytes { Data($0) } }
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        if let keychain, case .found(let data) = keychain.read(kind: .passwords), data.count == 32 { return data }
        if let data = try? Data(contentsOf: keyFile), data.count == 32 { return data }
        return nil
    }

    var usesKeychain: Bool { keychain != nil }

    private func persist() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
        // Never written: the changes were handed over.
        guard borrowed == nil else { return }
        guard reopenIfPossible() else {
            NSLog("Tuff: passwords.sealed still can’t be read; not saving over it")
            return
        }
        if key == nil { key = loadKey() }
        let vault = Vault(logins: logins, never: never)
        guard let key, let data = try? JSONEncoder().encode(vault),
              let sealed = try? AES.GCM.seal(data, using: key).combined else { return }
        let file = file
        let usesKeychain = usesKeychain
        queue.async { [weak self] in
            DataFile.write(sealed, to: file, item: .passwords, permissions: 0o600, retry: { [weak self] in self?.persist() })
            PasswordHost.saved(vault, in: file.deletingLastPathComponent(), usingKeychain: usesKeychain)
        }
    }

    /// Waits for writes already queued, so the file on disk has the latest logins (quitting,
    /// making a backup).
    func flush() { queue.sync {} }

    private func loadKey() -> SymmetricKey? {
        var keychainLocked = false
        if let keychain {
            switch keychain.read(kind: .passwords) {
            case .found(let data) where data.count == 32:
                return SymmetricKey(data: data)
            case .unavailable:
                keychainLocked = true
            case .found, .missing:
                break
            }
        }
        if let data = try? Data(contentsOf: keyFile), data.count == 32 {
            if let keychain, !keychainLocked, keychain.save(data, kind: .passwords) {
                try? FileManager.default.removeItem(at: keyFile)
            }
            return SymmetricKey(data: data)
        }
        // A sealed file without its key can't be read again; never replace that key.
        if FileManager.default.fileExists(atPath: file.path) {
            if keychainLocked {
                DataFile.reportSaveFailure(.passwords, file: file.lastPathComponent, error: VaultKeyError.keychainUnavailable,
                                           retry: { [weak self] in self?.persist() })
            }
            return nil
        }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        // With the Keychain locked, the first key waits beside the vault; opening the vault once
        // the Keychain can be read moves it in (`openSealed`).
        if let keychain, !keychainLocked, keychain.save(data, kind: .passwords) {
            return key
        }
        do {
            try data.write(to: keyFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        } catch {
            NSLog("Tuff: couldn't save the passwords key: \(error.localizedDescription)")
            DataFile.reportSaveFailure(.passwords, file: file.lastPathComponent, error: error, retry: { [weak self] in self?.persist() })
            return nil
        }
        return key
    }
}

/// Just enough CSV for password exports: quoted fields, doubled quotes, newlines inside quotes.
enum CSV {
    static func parse(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var chars = Array(text.replacingOccurrences(of: "\r\n", with: "\n"))
        if chars.first == "\u{FEFF}" { chars.removeFirst() }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if quoted {
                if c == "\"" {
                    if i + 1 < chars.count, chars[i + 1] == "\"" { field.append("\""); i += 1 } else { quoted = false }
                } else {
                    field.append(c)
                }
            } else {
                switch c {
                case "\"": quoted = true
                case ",": row.append(field); field = ""
                case "\n", "\r":
                    row.append(field); field = ""
                    if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                    row = []
                default: field.append(c)
                }
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    static func escape(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
