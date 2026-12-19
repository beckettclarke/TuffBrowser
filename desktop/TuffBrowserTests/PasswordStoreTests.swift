import CryptoKit
import WebKit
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

    // MARK: PasswordAutofill script

    private final class ScriptSpy: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var messages: [[String: Any]] = []
        var onLoad: (() -> Void)?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { messages.append(body) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoad?()
        }
    }

    private func runPasswordScript(
        url: String,
        body: String,
        setup: String? = nil,
        action: String
    ) -> [[String: Any]] {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(
            source: PasswordAutofill.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: WebEngine.scriptWorld
        ))
        let spy = ScriptSpy()
        config.userContentController.add(spy, contentWorld: WebEngine.scriptWorld, name: PasswordAutofill.handlerName)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }

        let loaded = expectation(description: "loaded")
        spy.onLoad = { loaded.fulfill() }
        view.navigationDelegate = spy
        view.loadHTMLString("<!doctype html><meta charset=utf-8><body style='margin:8px'>\(body)</body>", baseURL: URL(string: url)!)
        wait(for: [loaded], timeout: 10)

        if let setup {
            let setUp = expectation(description: "setup")
            view.evaluateJavaScript(setup) { _, _ in setUp.fulfill() }
            wait(for: [setUp], timeout: 10)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            spy.messages.removeAll()
        }

        let acted = expectation(description: "acted")
        view.evaluateJavaScript(action) { _, _ in acted.fulfill() }
        wait(for: [acted], timeout: 10)
        // Allow queued script messages to be delivered on the main run loop.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        return spy.messages
    }

    func testTwoStepSignInEmailFieldSuggestsUsername() {
        let messages = runPasswordScript(
            url: "https://secure.backblaze.com/user_signin.htm",
            body: """
            <form>
              <input id="email" type="email" name="email" placeholder="Email Address">
              <button type="submit">Next</button>
            </form>
            """,
            action: "document.getElementById('email').focus();"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }.compactMap { $0["field"] as? String }
        XCTAssertEqual(fields, ["username"])
    }

    func testHiddenPasswordFieldInFormSuggestsUsername() {
        let messages = runPasswordScript(
            url: "https://app.example.com/",
            body: """
            <form>
              <input id="email" type="email" name="email">
              <input id="pw" type="password" style="display:none">
              <button type="submit">Continue</button>
            </form>
            """,
            action: "document.getElementById('email').focus();"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }.compactMap { $0["field"] as? String }
        XCTAssertEqual(fields, ["username"])
    }

    func testClickingAlreadyFocusedSignInFieldTriggersSuggestions() {
        let messages = runPasswordScript(
            url: "https://secure.backblaze.com/user_signin.htm",
            body: """
            <form>
              <input id="email" type="email" name="email" autofocus>
              <button type="submit">Sign In</button>
            </form>
            """,
            setup: "document.getElementById('email').focus();",
            action: "document.getElementById('email').dispatchEvent(new MouseEvent('mousedown', { bubbles: true, composed: true }));"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }.compactMap { $0["field"] as? String }
        XCTAssertEqual(fields, ["username"], "mousedown on already-focused input should trigger focus suggestion")
    }

    func testShadowDOMSignInFieldTriggersSuggestions() {
        let messages = runPasswordScript(
            url: "https://secure.example.com/login",
            body: "<div id='host'></div>",
            setup: """
            const root = document.getElementById('host').attachShadow({ mode: 'open' });
            root.innerHTML = '<form><input id="u" type="email"><input id="p" type="password"></form>';
            """,
            action: "document.getElementById('host').shadowRoot.getElementById('u').focus();"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }.compactMap { $0["field"] as? String }
        XCTAssertEqual(fields, ["username"])
    }

    func testNewsletterEmailDoesNotTriggerPasswordSuggestions() {
        let messages = runPasswordScript(
            url: "https://blog.example.com/post",
            body: """
            <form>
              <input id="email" type="email" name="email" placeholder="Email">
              <button type="submit">Subscribe</button>
            </form>
            """,
            action: "document.getElementById('email').focus();"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }
        XCTAssertTrue(fields.isEmpty, "newsletter form must not trigger password suggestions")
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
