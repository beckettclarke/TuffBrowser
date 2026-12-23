import Foundation

/// Where saved passwords keep their key: the Keychain, except in tests.
enum PasswordHost {
    static var borrowedVault: BorrowedVault? { nil }

    static func keychain(for folder: URL) -> VaultKeyBackend? {
        guard NSClassFromString("XCTestCase") == nil, Paths.testDataDirectory == nil,
              folder.standardizedFileURL == Paths.appSupport.standardizedFileURL else { return nil }
        return KeychainVaultKeyBackend.shared
    }

    static func saved(_ vault: PasswordStore.Vault, in folder: URL, usingKeychain: Bool) {
        guard usingKeychain else { return }
        AutoFillCopy.update(vault, from: folder.appendingPathComponent("passwords.sealed"))
    }

    static var borrowedAutofill: BorrowedAutofill? { nil }
    static func saved(addresses: [SavedAddress], cards: [SavedCard], in folder: URL, usingKeychain: Bool) {}
}
