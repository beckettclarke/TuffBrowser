import Foundation

// The AutoFill extension's side of shared/HostContract.swift. It only ever reads what Tuff left for it: a copy of the
// sealed passwords in the folder the two share (`SharedVault`).

enum Paths {
    static let appSupport = SharedVault.folder ?? FileManager.default.temporaryDirectory
}

enum DataFileNotices {
    static func damaged(_ item: BackupItem, dropped: Int, resync: Bool) {}
    static func saveFailed(_ item: BackupItem, error: Error, retry: (@MainActor () -> Void)?) {}
    static func saveSucceeded(_ item: BackupItem) {}
}

enum PasswordHost {
    static var borrowedVault: BorrowedVault? { TuffVault() }
    static func keychain(for folder: URL) -> VaultKeyBackend? { nil }
    static func saved(_ vault: PasswordStore.Vault, in folder: URL, usingKeychain: Bool) {}
}

/// Tuff's passwords, looked into.
private final class TuffVault: BorrowedVault {
    func read() -> PasswordStore.Vault {
        guard let file = SharedVault.file,
              case .opened(let vault, _, _) = PasswordStore.open(file: file, keyFile: file.deletingPathExtension().appendingPathExtension("key"),
                                                                 keychain: KeychainVaultKeyBackend(service: SharedVault.appID + ".vault"))
        else { return .init(logins: [], never: []) }
        return vault
    }

    /// The extension lives for one sign-in.
    var hasChanged: Bool { false }
    func saved(origin: String, username: String, password: String, totp: String?) {}
    func used(origin: String, username: String) {}
    func neverSave(_ origin: String) {}
}
