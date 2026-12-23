import Foundation

/// The Mac app's side of `PasswordStore` (shared/HostContract.swift).
enum PasswordHost {
    /// An installed web app uses Tuff's passwords.
    static var borrowedVault: BorrowedVault? { WebAppMode.current.map(WebAppVault.init) }

    static func keychain(for folder: URL) -> VaultKeyBackend? { VaultKeyStorage.defaultBackend(for: folder) }

    /// Web apps can't use the key in the Keychain, so each gets what is its own.
    static func saved(_ vault: PasswordStore.Vault, in folder: URL, usingKeychain: Bool) {
        if usingKeychain { WebAppPasswords.syncHostSnapshots(logins: vault.logins, never: vault.never, hostDataDir: folder) }
    }

    /// And its addresses and cards.
    static var borrowedAutofill: BorrowedAutofill? { WebAppMode.current.map(BorrowedAutofill.init(webApp:)) }

    static func saved(addresses: [SavedAddress], cards: [SavedCard], in folder: URL, usingKeychain: Bool) {
        if usingKeychain { WebAppPasswords.syncAutofillSnapshots(addresses: addresses, cards: cards, hostDataDir: folder) }
    }
}

extension BorrowedAutofill {
    /// Tuff's own file while its key is on disk beside it (ad-hoc builds), else the snapshot Tuff writes for the app
    /// (`WebAppPasswords.syncAutofillSnapshots`).
    init(webApp app: WebAppConfig) {
        let folder = URL(fileURLWithPath: app.hostDataDir, isDirectory: true)
        let file = folder.appendingPathComponent(AutofillStore.fileName), keyFile = folder.appendingPathComponent(AutofillStore.keyName)
        self.init(folder: folder, source: {
            FileManager.default.fileExists(atPath: keyFile.path) ? (file, keyFile)
                : (WebAppPasswords.hostAutofillFile(for: app), WebAppPasswords.hostAutofillKeyFile(for: app))
        }, profile: { WebAppPasswords.hostProfile(of: app) })
    }
}

extension AutofillStore {
    convenience init(webApp app: WebAppConfig) { self.init(borrowing: BorrowedAutofill(webApp: app)) }
}

extension PasswordStore {
    /// A web app's view of Tuff's vault (`WebAppPasswords`): read-only, only the app's site.
    convenience init(webApp app: WebAppConfig) { self.init(borrowing: WebAppVault(app)) }
}

/// Tuff's vault as a web app sees it: cut down to the app's site, with changes going to Tuff through an inbox
/// (`WebAppPasswords` explains how).
final class WebAppVault: BorrowedVault {
    private let app: WebAppConfig
    private let file: URL
    private let keyFile: URL
    /// The date of Tuff's vault when it was last read.
    private var stamp: Date?

    init(_ app: WebAppConfig) {
        self.app = app
        let host = URL(fileURLWithPath: app.hostDataDir, isDirectory: true)
        file = host.appendingPathComponent("passwords.sealed")
        keyFile = host.appendingPathComponent("passwords.key")
    }

    /// Reads Tuff's vault (never moving or writing it, whatever state it is in), keeps the app's
    /// site, and lays the app's own changes Tuff hasn't taken in yet over it.
    func read() -> PasswordStore.Vault {
        let snapshotFile = WebAppPasswords.hostSnapshotFile(for: app)
        let snapshotKey = WebAppPasswords.hostSnapshotKeyFile(for: app)
        var logins: [SavedLogin] = []
        var never: [String] = []
        let watchedFile: URL
        if FileManager.default.fileExists(atPath: keyFile.path),
           case let .opened(vault, _, _) = PasswordStore.open(file: file, keyFile: keyFile) {
            (logins, never) = (vault.logins, vault.never)
            watchedFile = file
        } else if case let .opened(vault, _, _) = PasswordStore.open(file: snapshotFile, keyFile: snapshotKey) {
            (logins, never) = (vault.logins, vault.never)
            watchedFile = snapshotFile
        } else {
            watchedFile = FileManager.default.fileExists(atPath: snapshotFile.path) ? snapshotFile : file
        }
        stamp = Self.modified(watchedFile)
        // Only the app's site.
        logins.removeAll { !WebAppPasswords.belongs($0.origin, to: app) }
        never.removeAll { !WebAppPasswords.belongs($0, to: app) }
        for entry in WebAppPasswords.pendingEntries(of: app) {
            let index = logins.firstIndex { $0.origin == entry.origin && $0.username == entry.username }
            switch entry.kind {
            case .save:
                if let index {
                    logins[index].password = entry.password
                    if let totp = entry.totpSecret { logins[index].totpSecret = totp }
                } else {
                    logins.append(SavedLogin(origin: entry.origin, username: entry.username, password: entry.password,
                                             created: entry.date, totpSecret: entry.totpSecret))
                }
            case .used:
                if let index { logins[index].lastUsed = entry.date }
            case .never:
                if !never.contains(entry.origin) {
                    never.append(entry.origin)
                    never.sort()
                }
            }
        }
        return PasswordStore.Vault(logins: logins, never: never)
    }

    var hasChanged: Bool {
        Self.modified(FileManager.default.fileExists(atPath: keyFile.path) ? file : WebAppPasswords.hostSnapshotFile(for: app)) != stamp
    }

    private static func modified(_ file: URL) -> Date? {
        // A URL keeps the values it was asked for before; a new one looks again.
        (try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    // Only saving, using and "never" can happen in an app; the rest (Settings, import, sync) are Tuff's alone.

    func saved(origin: String, username: String, password: String, totp: String?) {
        send(WebAppPasswords.Entry(kind: .save, origin: origin, username: username, password: password, totpSecret: totp))
    }

    func used(origin: String, username: String) { send(WebAppPasswords.Entry(kind: .used, origin: origin, username: username)) }

    func neverSave(_ origin: String) { send(WebAppPasswords.Entry(kind: .never, origin: origin)) }

    private func send(_ entry: WebAppPasswords.Entry) { WebAppPasswords.send(entry, from: app) }
}
