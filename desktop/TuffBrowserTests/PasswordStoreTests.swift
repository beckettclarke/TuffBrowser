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
        store.save(origin: "https://example.com", username: "me", password: "hunter2-secret", profile: profile)
        store.neverSave("https://never.example", profile: profile)
        settle()
        let sealed = try Data(contentsOf: folder.appendingPathComponent("passwords.sealed"))
        XCTAssertNil(sealed.range(of: Data("hunter2-secret".utf8)), "the password must not be on disk in the clear")
        let reopened = PasswordStore(folder: folder)
        XCTAssertEqual(reopened.logins.map(\.password), ["hunter2-secret"])
        XCTAssertTrue(reopened.isNever("https://never.example", profile: profile))
        XCTAssertFalse(reopened.isNever("https://never.example", profile: UUID()), "another profile still asks")
    }

    func testSavingSameUsernameReplacesPassword() {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://example.com", username: "me", password: "one", profile: profile)
        store.save(origin: "https://example.com", username: "me", password: "two", profile: profile)
        XCTAssertEqual(store.logins.map(\.password), ["two"])
    }

    func testMatchingSiteSchemeAndProfile() {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://www.example.com", username: "exact", password: "a", profile: profile)
        store.save(origin: "https://accounts.example.com", username: "sibling", password: "b", profile: profile)
        store.save(origin: "http://www.example.com", username: "insecure", password: "c", profile: profile)
        store.save(origin: "https://www.example.com", username: "other-profile", password: "d", profile: UUID())
        store.save(origin: "https://example.org", username: "other-site", password: "e", profile: profile)
        XCTAssertEqual(store.logins(for: "https://www.example.com", profile: profile).map(\.username), ["exact", "sibling"])
    }

    func testCSVImportAndExport() {
        let store = PasswordStore(folder: folder)
        let csv = "name,url,username,password,note\nEx,https://example.com/login,me,\"pa,ss\"\"word\",x\nBad,,nobody,pw,\n"
        XCTAssertEqual(store.importCSV(csv, profile: profile), 1)
        XCTAssertEqual(store.logins.first?.origin, "https://example.com")
        XCTAssertEqual(store.logins.first?.password, "pa,ss\"word")
        let exported = store.exportCSV(profile: profile)
        let again = PasswordStore(folder: folder.appendingPathComponent("again"))
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("again"), withIntermediateDirectories: true)
        XCTAssertEqual(again.importCSV(exported, profile: profile), 1)
        XCTAssertEqual(again.logins.first?.password, "pa,ss\"word")
    }

    func testMoveAllKeepsBothConflictingPasswords() {
        let store = PasswordStore(folder: folder)
        let other = UUID()
        store.save(origin: "https://example.com", username: "me", password: "old", profile: profile)
        store.save(origin: "https://example.org", username: "me", password: "moved", profile: profile)
        store.save(origin: "https://example.com", username: "me", password: "kept", profile: other)
        store.moveAll(from: profile, to: other)
        XCTAssertEqual(Set(store.logins.map(\.password)), ["old", "kept", "moved"])
        XCTAssertTrue(store.logins.allSatisfy { $0.profile == other })
    }

    func testMovePreservesNewerPasswordAndDistinctCodesAcrossRelaunch() {
        let other = UUID(), site = "https://example.org"
        let store = PasswordStore(folder: folder)
        let old = store.save(origin: site, username: "me", password: "old", profile: other)
        let recent = store.save(origin: site, username: "me", password: "new", profile: profile)
        for id in [profile, other] {
            store.save(origin: site, username: "same", password: "same", profile: id)
            store.save(origin: site, username: "otp", password: "same", profile: id, totpSecret: id.uuidString)
        }
        store.moveAll(from: profile, to: other)
        store.flush()
        let reopened = PasswordStore(folder: folder)
        XCTAssertEqual(reopened.logins.filter { $0.username == "same" }.count, 1)
        XCTAssertEqual(Set(reopened.logins.compactMap(\.totpSecret)), [profile.uuidString, other.uuidString])
        XCTAssertEqual(reopened.login(withID: recent.id)?.profile, other)
        XCTAssertEqual(reopened.save(origin: site, username: "me", password: "changed", profile: other).id, recent.id)
        XCTAssertEqual(reopened.login(withID: old.id)?.password, "old")
    }

    func testSharedHostingTenantsAreSeparateSites() {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://alice.github.io", username: "alice", password: "a", profile: profile)
        store.save(origin: "https://bob.blogspot.com", username: "bob", password: "b", profile: profile)
        store.save(origin: "https://shop.example.co.uk", username: "shop", password: "c", profile: profile)
        XCTAssertTrue(store.logins(for: "https://bob.github.io", profile: profile).isEmpty)
        XCTAssertTrue(store.logins(for: "https://eve.blogspot.com", profile: profile).isEmpty)
        XCTAssertEqual(store.logins(for: "https://docs.alice.github.io", profile: profile).map(\.username), ["alice"])
        XCTAssertEqual(store.logins(for: "https://www.example.co.uk", profile: profile).map(\.username), ["shop"])
        XCTAssertTrue(store.logins(for: "https://other.co.uk", profile: profile).isEmpty)
    }

    func testFlushWritesQueuedSaves() throws {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://example.com", username: "me", password: "p", profile: profile)
        store.flush()
        XCTAssertEqual(PasswordStore(folder: folder).logins.count, 1)
    }

    func testOldNeverListStillAppliesToEveryProfile() throws {
        // A vault from before the never list was kept per profile: plain origins.
        let key = SymmetricKey(size: .bits256)
        try key.withUnsafeBytes { Data($0) }.write(to: folder.appendingPathComponent("passwords.key"))
        let json = Data(#"{"logins":[],"never":["https://old.example"]}"#.utf8)
        try AES.GCM.seal(json, using: key).combined!.write(to: folder.appendingPathComponent("passwords.sealed"))
        let store = PasswordStore(folder: folder)
        XCTAssertTrue(store.isNever("https://old.example", profile: profile))
        XCTAssertTrue(store.isNever("https://old.example", profile: UUID()))
        store.neverSave("https://new.example", profile: profile)
        let other = UUID()
        XCTAssertEqual(store.never(for: other).map(\.origin), ["https://old.example"])
        // A deleted profile's choices move with its passwords.
        store.moveAll(from: profile, to: other)
        XCTAssertTrue(store.isNever("https://new.example", profile: other))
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
        passwords.save(origin: "https://bank.example", username: "ada", password: "s3cret", profile: profile)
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
        legacyPasswords.save(origin: "https://legacy.example", username: "bob", password: "old", profile: profile)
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
            logins: [SavedLogin(origin: "https://restored.example", username: "carol", password: "new", profile: profile)],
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
        passwords.save(origin: "https://bank.example", username: "ada", password: "s3cret", profile: profile)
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
