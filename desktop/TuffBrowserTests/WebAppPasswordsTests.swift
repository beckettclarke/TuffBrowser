import XCTest
@testable import Tuff

private extension PasswordStore.Opened {
    var vault: PasswordStore.Vault? {
        if case let .opened(vault, _, _) = self { return vault }
        return nil
    }
}

/// Saved passwords in web apps (`Passwords/WebAppPasswords.swift`): the app's read-only view of
/// Tuff's vault and the inbox Tuff takes its changes in from.
@MainActor
final class WebAppPasswordsTests: XCTestCase {
    private var host: URL!
    private let profile = UUID()

    override func setUp() {
        host = FileManager.default.temporaryDirectory.appendingPathComponent("webapp-passwords-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: host)
    }

    private func config(id: String = "app-1", scope: String = "https://mail.example.com/") -> WebAppConfig {
        var config = WebAppConfig(
            id: id, name: "Mail", startURL: scope, scope: scope, themeColor: nil, manifestURL: nil,
            hostBundleID: "test.host", hostPath: "/Applications/Tuff.app", hostDataDir: host.path, hostBuild: "1"
        )
        config.profileID = profile.uuidString
        return config
    }

    private func inbox(_ id: String = "app-1") -> URL {
        WebAppPasswords.inboxRoot(hostDataDir: host).appendingPathComponent(id, isDirectory: true)
    }

    private func settle() {
        let done = expectation(description: "written")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testAppSeesOnlyItsSiteAndNeverWritesTuffsVault() throws {
        let tuff = PasswordStore(folder: host)
        tuff.save(origin: "https://accounts.example.com", username: "me", password: "one", profile: profile)
        tuff.save(origin: "https://other.org", username: "me", password: "two", profile: profile)
        settle()
        let vault = host.appendingPathComponent("passwords.sealed")
        let before = try Data(contentsOf: vault)

        let app = PasswordStore(webApp: config())
        XCTAssertEqual(app.logins.map(\.origin), ["https://accounts.example.com"])
        XCTAssertEqual(app.logins(for: "https://mail.example.com", profile: profile).first?.password, "one")

        // Saving in the app: offered there at once, Tuff's file untouched, an entry in the inbox.
        app.save(origin: "https://mail.example.com", username: "new", password: "three", profile: profile)
        settle()
        XCTAssertEqual(try Data(contentsOf: vault), before)
        XCTAssertNil(try? Data(contentsOf: host.appendingPathComponent("passwords-inbox.sealed")))
        let entries = WebAppPasswords.entries(in: inbox())
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.entry?.password, "three")
        let attributes = try FileManager.default.attributesOfItem(atPath: inbox().appendingPathComponent(WebAppPasswords.keyFileName).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // The app opened again before Tuff took it in still has it.
        XCTAssertTrue(PasswordStore(webApp: config()).logins.contains { $0.username == "new" && $0.password == "three" })
    }

    func testAppSeesOnlyTheProfileItWasInstalledFrom() throws {
        let other = UUID()
        let tuff = PasswordStore(folder: host, keychain: nil)
        tuff.save(origin: "https://accounts.example.com", username: "me", password: "mine", profile: profile)
        tuff.save(origin: "https://accounts.example.com", username: "them", password: "theirs", profile: other)
        tuff.neverSave("https://mail.example.com", profile: other)
        tuff.flush()
        let app = PasswordStore(webApp: config())
        XCTAssertEqual(app.logins.map(\.password), ["mine"])
        XCTAssertFalse(app.isNever("https://mail.example.com", profile: profile))

        // With Tuff's key in the Keychain, the app reads a snapshot: it holds no other profile's logins either.
        WebAppPasswords.syncHostSnapshots(logins: tuff.logins, never: tuff.never, hostDataDir: host, apps: [config()])
        let snapshot = try XCTUnwrap(PasswordStore.open(file: WebAppPasswords.hostSnapshotFile(for: config()),
                                                         keyFile: WebAppPasswords.hostSnapshotKeyFile(for: config())).vault)
        XCTAssertEqual(snapshot.logins.map(\.password), ["mine"])
        XCTAssertTrue(snapshot.never.isEmpty)
        try FileManager.default.removeItem(at: host.appendingPathComponent("passwords.key"))
        XCTAssertEqual(PasswordStore(webApp: config()).logins.map(\.password), ["mine"])
    }

    func testAppFillsAddressesFromItsSnapshotOnceTuffsKeyIsInTheKeychain() throws {
        let keychain = MockVaultKeyBackend()
        let tuff = AutofillStore(folder: host, keychain: keychain)
        tuff.save(SavedAddress(profile: profile, name: "Ada", line1: "1 Main St"))
        tuff.save(SavedAddress(profile: UUID(), name: "Bob", line1: "2 Oak Ave"))
        tuff.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.appendingPathComponent(AutofillStore.keyName).path))
        XCTAssertTrue(AutofillStore(webApp: config()).addresses.isEmpty, "no snapshot yet")

        WebAppPasswords.syncAutofillSnapshots(addresses: tuff.addresses, cards: tuff.cards, hostDataDir: host, apps: [config()])
        let app = AutofillStore(webApp: config())
        XCTAssertEqual(app.addresses(for: profile).map(\.line1), ["1 Main St"])
        XCTAssertEqual(app.addresses.count, 1, "only the profile it was installed from")
    }

    func testDamagedVaultIsLeftAloneByTheApp() throws {
        let vault = host.appendingPathComponent("passwords.sealed")
        try Data("not a vault".utf8).write(to: vault)
        let app = PasswordStore(webApp: config())
        XCTAssertTrue(app.logins.isEmpty)
        XCTAssertEqual(try Data(contentsOf: vault), Data("not a vault".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: host.path), ["passwords.sealed"])
    }

    func testTuffNeverReassignsEntriesFromDeletedProfiles() throws {
        let gone = UUID()
        try WebAppPasswords.write(.init(kind: .save, origin: "https://mail.example.com", username: "a", password: "p1", profile: profile), to: inbox())
        try WebAppPasswords.write(.init(kind: .save, origin: "https://mail.example.com", username: "b", password: "p2", profile: gone), to: inbox())
        try WebAppPasswords.write(.init(kind: .never, origin: "https://ads.example.com", profile: profile), to: inbox())
        let other = UUID()
        let tuff = PasswordStore(folder: host)
        WebAppPasswords.takeIn(store: tuff, hostDataDir: host, profiles: [other, profile], isRunning: { _ in false })

        XCTAssertEqual(tuff.logins.first { $0.username == "a" }?.profile, profile)
        XCTAssertNil(tuff.logins.first { $0.username == "b" })
        XCTAssertTrue(tuff.isNever("https://ads.example.com", profile: profile))
        XCTAssertEqual(WebAppPasswords.entries(in: inbox()).compactMap { $0.entry?.profile }, [gone])

        // Taking in again changes nothing.
        let count = tuff.logins.count
        WebAppPasswords.takeIn(store: tuff, hostDataDir: host, profiles: [other, profile], isRunning: { _ in false })
        XCTAssertEqual(tuff.logins.count, count)
    }

    func testInboxOfAnInstalledAppKeepsItsKey() throws {
        try FileManager.default.createDirectory(at: host.appendingPathComponent("Web Apps/app-1"), withIntermediateDirectories: true)
        try WebAppPasswords.write(.init(kind: .save, origin: "https://mail.example.com", username: "a", password: "p", profile: profile), to: inbox())
        let tuff = PasswordStore(folder: host)
        WebAppPasswords.takeIn(store: tuff, hostDataDir: host, profiles: [profile], isRunning: { _ in false })
        XCTAssertEqual(tuff.logins.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox().path), [WebAppPasswords.keyFileName])
    }

    func testUnreadableEntryIsSetAsideNotLost() throws {
        try WebAppPasswords.write(.init(kind: .save, origin: "https://mail.example.com", username: "a", password: "p", profile: profile), to: inbox())
        let file = try XCTUnwrap(WebAppPasswords.entries(in: inbox()).first?.file)
        try Data("damaged".utf8).write(to: file)
        let tuff = PasswordStore(folder: host)
        WebAppPasswords.takeIn(store: tuff, hostDataDir: host, profiles: [profile], isRunning: { _ in false })
        XCTAssertTrue(tuff.logins.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + ".unreadable"))
    }

    /// Apps made before this kept a vault of their own; its logins come over to Tuff's.
    func testOldAppVaultIsBroughtOver() throws {
        let appFolder = host.appendingPathComponent("Web Apps/app-2", isDirectory: true)
        try FileManager.default.createDirectory(at: appFolder, withIntermediateDirectories: true)
        let old = PasswordStore(folder: appFolder)
        old.save(origin: "https://mail.example.com", username: "old", password: "kept", profile: UUID())
        settle()
        let tuff = PasswordStore(folder: host)
        WebAppPasswords.takeIn(store: tuff, hostDataDir: host, profiles: [profile], isRunning: { _ in false })
        XCTAssertEqual(tuff.logins.first { $0.username == "old" }?.password, "kept")
        XCTAssertEqual(tuff.logins.first { $0.username == "old" }?.profile, profile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: appFolder.appendingPathComponent("passwords.sealed").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: appFolder.appendingPathComponent("passwords.key").path))
    }

    /// The same login in both, with different passwords: the one used last stays.
    func testOldAppVaultDoesNotReplaceANewerPassword() throws {
        let appFolder = host.appendingPathComponent("Web Apps/app-3", isDirectory: true)
        try FileManager.default.createDirectory(at: appFolder, withIntermediateDirectories: true)
        let tuff = PasswordStore(folder: host)
        tuff.save(origin: "https://mail.example.com", username: "stale", password: "tuffs-old", profile: profile)
        let old = PasswordStore(folder: appFolder)
        old.save(origin: "https://mail.example.com", username: "me", password: "apps-old", profile: UUID())
        old.save(origin: "https://mail.example.com", username: "stale", password: "apps-new", profile: UUID())
        old.flush()
        tuff.save(origin: "https://mail.example.com", username: "me", password: "tuffs-new", profile: profile)
        WebAppPasswords.takeIn(store: tuff, hostDataDir: host, profiles: [profile], isRunning: { _ in false })
        XCTAssertEqual(tuff.logins.first { $0.username == "me" }?.password, "tuffs-new")
        XCTAssertEqual(tuff.logins.first { $0.username == "stale" }?.password, "apps-new")
        // Written before the app's vault went.
        XCTAssertEqual(PasswordStore(folder: host).logins.count, 2)
    }

    func testSiteMatching() {
        let app = config()
        XCTAssertTrue(WebAppPasswords.belongs("https://mail.example.com", to: app))
        XCTAssertTrue(WebAppPasswords.belongs("https://accounts.example.com", to: app))
        XCTAssertFalse(WebAppPasswords.belongs("https://example.org", to: app))
        let pages = config(scope: "https://alice.github.io/")
        XCTAssertFalse(WebAppPasswords.belongs("https://bob.github.io", to: pages))
    }
}
