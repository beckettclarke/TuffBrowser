import CryptoKit
import XCTest
@testable import Tuff

/// Saved passwords: encryption on disk, which logins a site gets, CSV and profile moves.
final class PasswordStoreTests: XCTestCase {
    private var folder: URL!
    private let profile = UUID()

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("passwords-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func settle() {
        // Saves are written on a background queue.
        let done = expectation(description: "written")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testSavedEncryptedAndReadBack() throws {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://example.com", username: "me", password: "hunter2-secret")
        store.neverSave("https://never.example")
        settle()
        let sealed = try Data(contentsOf: folder.appendingPathComponent("passwords.sealed"))
        XCTAssertNil(sealed.range(of: Data("hunter2-secret".utf8)), "the password must not be on disk in the clear")
        let reopened = PasswordStore(folder: folder)
        XCTAssertEqual(reopened.logins.map(\.password), ["hunter2-secret"])
        XCTAssertTrue(reopened.isNever("https://never.example"))
    }

    func testSavingSameUsernameReplacesPassword() {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://example.com", username: "me", password: "one")
        store.save(origin: "https://example.com", username: "me", password: "two")
        XCTAssertEqual(store.logins.map(\.password), ["two"])
    }

    func testMatchingSiteAndScheme() {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://www.example.com", username: "exact", password: "a")
        store.save(origin: "https://accounts.example.com", username: "sibling", password: "b")
        store.save(origin: "http://www.example.com", username: "insecure", password: "c")
        store.save(origin: "https://example.org", username: "other-site", password: "e")
        XCTAssertEqual(store.logins(for: "https://www.example.com").map(\.username), ["exact", "sibling"])
    }

    func testCSVImportAndExport() {
        let store = PasswordStore(folder: folder)
        let csv = "name,url,username,password,note\nEx,https://example.com/login,me,\"pa,ss\"\"word\",x\nBad,,nobody,pw,\n"
        XCTAssertEqual(store.importCSV(csv), 1)
        XCTAssertEqual(store.logins.first?.origin, "https://example.com")
        XCTAssertEqual(store.logins.first?.password, "pa,ss\"word")
        let exported = store.exportCSV()
        let again = PasswordStore(folder: folder.appendingPathComponent("again"))
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("again"), withIntermediateDirectories: true)
        XCTAssertEqual(again.importCSV(exported), 1)
        XCTAssertEqual(again.logins.first?.password, "pa,ss\"word")
    }

    func testLegacyPerProfileVaultMigratesGloballyAndDeduplicatesExactMatches() throws {
        let p1 = UUID(), p2 = UUID()
        let key = SymmetricKey(size: .bits256)
        try key.withUnsafeBytes { Data($0) }.write(to: folder.appendingPathComponent("passwords.key"))
        let json = Data("""
        {
          "logins": [
            {"id":"\(UUID().uuidString)","origin":"https://example.com","username":"me","password":"same","profile":"\(p1.uuidString)","created":100},
            {"id":"\(UUID().uuidString)","origin":"https://example.com","username":"me","password":"same","profile":"\(p2.uuidString)","created":200,"lastUsed":300},
            {"id":"\(UUID().uuidString)","origin":"https://example.com","username":"me","password":"other","profile":"\(p2.uuidString)","created":150},
            {"id":"\(UUID().uuidString)","origin":"https://otp.example","username":"u","password":"pw","profile":"\(p1.uuidString)","created":100,"totpSecret":"AAA"},
            {"id":"\(UUID().uuidString)","origin":"https://otp.example","username":"u","password":"pw","profile":"\(p2.uuidString)","created":100,"totpSecret":"BBB"}
          ],
          "never": [
            {"origin":"https://a.example","profile":"\(p1.uuidString)"},
            {"origin":"https://a.example","profile":"\(p2.uuidString)"},
            {"origin":"https://b.example"}
          ]
        }
        """.utf8)
        try AES.GCM.seal(json, using: key).combined!.write(to: folder.appendingPathComponent("passwords.sealed"))

        let store = PasswordStore(folder: folder)
        XCTAssertEqual(store.logins(for: "https://example.com").count, 2, "exact duplicate collapsed, distinct password kept")
        XCTAssertEqual(Set(store.logins(for: "https://example.com").map(\.password)), ["same", "other"])
        XCTAssertEqual(Set(store.logins(for: "https://otp.example").compactMap(\.totpSecret)), ["AAA", "BBB"])
        XCTAssertEqual(store.never, ["https://a.example", "https://b.example"])
        XCTAssertTrue(store.isNever("https://a.example"))
    }

    func testSharedHostingTenantsAreSeparateSites() {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://alice.github.io", username: "alice", password: "a")
        store.save(origin: "https://bob.blogspot.com", username: "bob", password: "b")
        store.save(origin: "https://shop.example.co.uk", username: "shop", password: "c")
        XCTAssertTrue(store.logins(for: "https://bob.github.io").isEmpty)
        XCTAssertTrue(store.logins(for: "https://eve.blogspot.com").isEmpty)
        XCTAssertEqual(store.logins(for: "https://docs.alice.github.io").map(\.username), ["alice"])
        XCTAssertEqual(store.logins(for: "https://www.example.co.uk").map(\.username), ["shop"])
        XCTAssertTrue(store.logins(for: "https://other.co.uk").isEmpty)
    }

    func testFlushWritesQueuedSaves() throws {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://example.com", username: "me", password: "p")
        store.flush()
        XCTAssertEqual(PasswordStore(folder: folder).logins.count, 1)
    }

    func testOldStringNeverListDecodesCleanly() throws {
        let key = SymmetricKey(size: .bits256)
        try key.withUnsafeBytes { Data($0) }.write(to: folder.appendingPathComponent("passwords.key"))
        let json = Data(#"{"logins":[],"never":["https://old.example"]}"#.utf8)
        try AES.GCM.seal(json, using: key).combined!.write(to: folder.appendingPathComponent("passwords.sealed"))
        let store = PasswordStore(folder: folder)
        XCTAssertTrue(store.isNever("https://old.example"))
        store.neverSave("https://new.example")
        XCTAssertEqual(store.never, ["https://new.example", "https://old.example"])
    }

    func testPublicSuffixList() {
        XCTAssertEqual(PublicSuffix.suffix(of: "a.b.co.uk"), "co.uk")
        XCTAssertEqual(PublicSuffix.registrableDomain(of: "www.example.co.uk"), "example.co.uk")
        XCTAssertEqual(PublicSuffix.registrableDomain(of: "x.alice.github.io"), "alice.github.io")
        XCTAssertNil(PublicSuffix.registrableDomain(of: "github.io"))
        XCTAssertNil(PublicSuffix.registrableDomain(of: "com"))
        XCTAssertEqual(PublicSuffix.registrableDomain(of: "Example.COM."), "example.com")
        XCTAssertEqual(PublicSuffix.registrableDomain(of: "foo.unlisted-tld"), "foo.unlisted-tld")
        XCTAssertEqual(PublicSuffix.registrableDomain(of: "localhost"), "localhost")
        XCTAssertEqual(PublicSuffix.registrableDomain(of: "192.168.1.2"), "192.168.1.2")
        // Wildcard (*.ck) and exception (!www.ck) rules.
        XCTAssertEqual(PublicSuffix.suffix(of: "a.b.ck"), "b.ck")
        XCTAssertEqual(PublicSuffix.registrableDomain(of: "www.ck"), "www.ck")
        XCTAssertFalse(PublicSuffix.sameSite("alice.github.io", "bob.github.io"))
        XCTAssertTrue(PublicSuffix.sameSite("a.example.com", "b.example.com"))
        XCTAssertEqual(ExtensionCookies.registrableDomain(of: "a.b.example.com.au"), "example.com.au")
    }

    func testKeychainBackedVaultKeepsKeysOffDiskAndMigratesLegacyFiles() throws {
        let keychain = MockVaultKeyBackend()

        // Fresh password and autofill vaults store their keys in Keychain, never on disk.
        let passwords = PasswordStore(folder: folder, keychain: keychain)
        passwords.save(origin: "https://bank.example", username: "ada", password: "s3cret")
        passwords.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("passwords.key").path))
        XCTAssertEqual(passwords.exportKeyData()?.count, 32)

        let autofill = AutofillStore(folder: folder, keychain: keychain)
        autofill.save(SavedAddress(profile: profile, name: "Ada", line1: "1 Main St"))
        autofill.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(AutofillStore.keyName).path))
        XCTAssertEqual(autofill.exportKeyData()?.count, 32)

        // Reopening reads both vaults using Keychain alone.
        let reopenedPasswords = PasswordStore(folder: folder, keychain: keychain)
        XCTAssertEqual(reopenedPasswords.logins.map(\.password), ["s3cret"])
        let reopenedAutofill = AutofillStore(folder: folder, keychain: keychain)
        XCTAssertEqual(reopenedAutofill.addresses.map(\.line1), ["1 Main St"])

        // When Keychain is temporarily unavailable (locked), the vault is left intact, never set aside.
        keychain.unavailableStatus = errSecInteractionNotAllowed
        let lockedPasswords = PasswordStore(folder: folder, keychain: keychain)
        XCTAssertTrue(lockedPasswords.unavailable)
        XCTAssertFalse(lockedPasswords.loadDamaged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("passwords.sealed").path))
        let lockedAutofill = AutofillStore(folder: folder, keychain: keychain)
        XCTAssertTrue(lockedAutofill.unavailable)
        keychain.unavailableStatus = nil

        // Existing file-key vaults (or a restored backup) migrate their keys into Keychain and delete the key file.
        let legacyDir = folder.appendingPathComponent("legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let legacyPasswords = PasswordStore(folder: legacyDir, keychain: nil)
        legacyPasswords.save(origin: "https://legacy.example", username: "bob", password: "old")
        legacyPasswords.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyDir.appendingPathComponent("passwords.key").path))

        let legacyAutofill = AutofillStore(folder: legacyDir, keychain: nil)
        legacyAutofill.save(SavedAddress(profile: profile, name: "Bob", line1: "2 Oak Ave"))
        legacyAutofill.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyDir.appendingPathComponent(AutofillStore.keyName).path))

        let migratedKC = MockVaultKeyBackend()
        let migratedPasswords = PasswordStore(folder: legacyDir, keychain: migratedKC)
        XCTAssertEqual(migratedPasswords.logins.map(\.password), ["old"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDir.appendingPathComponent("passwords.key").path))
        let migratedAutofill = AutofillStore(folder: legacyDir, keychain: migratedKC)
        XCTAssertEqual(migratedAutofill.addresses.map(\.line1), ["2 Oak Ave"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDir.appendingPathComponent(AutofillStore.keyName).path))

        // Restoring a backup with a different disk key overrides the old Keychain key and cleans up the disk key.
        let restoredKey = SymmetricKey(size: .bits256)
        let restoredKeyData = restoredKey.withUnsafeBytes { Data($0) }
        try restoredKeyData.write(to: legacyDir.appendingPathComponent("passwords.key"))
        let restoredVault = PasswordStore.Vault(
            logins: [SavedLogin(origin: "https://restored.example", username: "carol", password: "new")],
            never: []
        )
        let sealedRestored = try AES.GCM.seal(JSONEncoder().encode(restoredVault), using: restoredKey).combined!
        try sealedRestored.write(to: legacyDir.appendingPathComponent("passwords.sealed"))

        let afterRestore = PasswordStore(folder: legacyDir, keychain: migratedKC)
        XCTAssertEqual(afterRestore.logins.map(\.password), ["new"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDir.appendingPathComponent("passwords.key").path))
        XCTAssertEqual(migratedKC.read(kind: .passwords), .found(restoredKeyData))
    }
}

extension PasswordStoreTests {
    /// The first login and address saved while the Keychain can't be read still reach the disk,
    /// and their key moves into the Keychain once it can.
    func testFirstSaveWithTheKeychainLockedIsKept() {
        let keychain = MockVaultKeyBackend()
        keychain.unavailableStatus = errSecInteractionNotAllowed
        let passwords = PasswordStore(folder: folder, keychain: keychain)
        passwords.save(origin: "https://bank.example", username: "ada", password: "s3cret")
        passwords.flush()
        let autofill = AutofillStore(folder: folder, keychain: keychain)
        autofill.save(SavedAddress(profile: profile, name: "Ada", line1: "1 Main St"))
        autofill.flush()

        XCTAssertEqual(PasswordStore(folder: folder, keychain: keychain).logins.map(\.password), ["s3cret"], "still locked")
        XCTAssertEqual(AutofillStore(folder: folder, keychain: keychain).addresses.map(\.line1), ["1 Main St"])

        keychain.unavailableStatus = nil
        XCTAssertEqual(PasswordStore(folder: folder, keychain: keychain).logins.map(\.password), ["s3cret"])
        XCTAssertEqual(AutofillStore(folder: folder, keychain: keychain).addresses.map(\.line1), ["1 Main St"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("passwords.key").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(AutofillStore.keyName).path))
        XCTAssertNotNil(keychain.store[.passwords])
        XCTAssertNotNil(keychain.store[.autofill])
    }
}

/// An in-memory Keychain for vault keys.
final class MockVaultKeyBackend: VaultKeyBackend {
    var store: [VaultKeyKind: Data] = [:]
    var unavailableStatus: OSStatus?

    func read(kind: VaultKeyKind) -> VaultKeyReadResult {
        if let status = unavailableStatus { return .unavailable(status) }
        return store[kind].map { .found($0) } ?? .missing
    }

    func save(_ data: Data, kind: VaultKeyKind) -> Bool {
        if unavailableStatus != nil { return false }
        store[kind] = data
        return true
    }

    func delete(kind: VaultKeyKind) {
        store.removeValue(forKey: kind)
    }
}
