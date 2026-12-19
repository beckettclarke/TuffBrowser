import CommonCrypto
import CryptoKit
import SQLite3
import XCTest
@testable import Tuff

/// Importing what other browsers keep encrypted: Chromium's Keychain-keyed values, Firefox's NSS
/// key database, Safari's binary cookies and its "Export Browsing Data" files. Each test writes
/// the files the way the browser does, then reads them back through the importer.
final class BrowserImportTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Helpers

    private func makeDB(_ name: String, _ sql: [String]) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appending(path: name).path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for statement in sql {
            var error: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, statement, nil, nil, &error) != SQLITE_OK {
                let message = error.map { String(cString: $0) } ?? "?"
                sqlite3_free(error)
                throw NSError(domain: "sqlite", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(message) in \(statement)"])
            }
        }
    }

    private func hex(_ data: Data) -> String { "X'" + data.map { String(format: "%02X", $0) }.joined() + "'" }
    private func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }

    // MARK: Chromium

    func testChromiumKeyMatchesKnownDerivation() throws {
        // PBKDF2-HMAC-SHA1(password, "saltysalt", 1003 rounds, 16 bytes), as worked out by
        // Python's hashlib.pbkdf2_hmac.
        let key = ChromiumKey(password: Data("peanuts".utf8))
        XCTAssertEqual(key.key.map { String(format: "%02x", $0) }.joined(), "d9a09d499b4e1b7461f28e67972c6dbd")
        let blob = try XCTUnwrap(key.encrypt(Data("hello".utf8)))
        XCTAssertTrue(blob.starts(with: Data("v10".utf8)))
        XCTAssertEqual(key.decrypt(blob), Data("hello".utf8))
        XCTAssertNil(ChromiumKey(password: Data("other".utf8)).decrypt(blob), "the wrong key doesn't give garbage")
        XCTAssertEqual(key.decrypt(Data("plain".utf8)), Data("plain".utf8), "values from before encryption stay as they are")
    }

    func testChromiumLogins() throws {
        let key = ChromiumKey(password: Data("secret-from-keychain".utf8))
        let enc = { (text: String) in self.hex(key.encrypt(Data(text.utf8))!) }
        let table = "CREATE TABLE logins (origin_url TEXT, action_url TEXT, username_value TEXT, password_value BLOB, signon_realm TEXT, blacklisted_by_user INTEGER)"
        try makeDB("Login Data", [
            table,
            "INSERT INTO logins VALUES ('https://example.com/login', '', 'me@example.com', \(enc("hunter2")), 'https://example.com/', 0)",
            "INSERT INTO logins VALUES ('https://never.example/', '', '', X'', 'https://never.example/', 1)",
            "INSERT INTO logins VALUES ('android://abc@com.app/', '', 'me', \(enc("app")), 'android://abc@com.app/', 0)",
        ])
        try makeDB("Login Data For Account", [
            table,
            "INSERT INTO logins VALUES ('https://example.com/login', '', 'me@example.com', \(enc("hunter2")), 'https://example.com/', 0)",
            "INSERT INTO logins VALUES ('https://shop.example/', '', 'buyer', \(enc("p@ss 'quoted'")), 'https://shop.example/', 0)",
        ])
        let logins = try BrowserImporter.chromiumLogins(folder, key: key)
        XCTAssertEqual(logins.map(\.username), ["me@example.com", "buyer"], "never-save entries, apps and duplicates are left out")
        XCTAssertEqual(logins.map(\.password), ["hunter2", "p@ss 'quoted'"])

        XCTAssertThrowsError(try BrowserImporter.chromiumLogins(folder, key: ChromiumKey(password: Data("wrong".utf8))),
                             "a wrong key is reported, not imported as nothing")
    }

    func testChromiumCookiesStripTheHostHash() throws {
        let key = ChromiumKey(password: Data("k".utf8))
        let host = ".example.com"
        let tagged = Data(SHA256.hash(data: Data(host.utf8))) + Data("session-token".utf8)
        let future = Int((Date().addingTimeInterval(86_400).timeIntervalSince1970 + 11_644_473_600) * 1_000_000)
        let past = Int((Date().addingTimeInterval(-86_400).timeIntervalSince1970 + 11_644_473_600) * 1_000_000)
        try makeDB("Cookies", [
            "CREATE TABLE meta (key TEXT, value TEXT)",
            "INSERT INTO meta VALUES ('version', '24')",
            "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, samesite INTEGER)",
            "INSERT INTO cookies VALUES ('\(host)', 'sid', '', \(hex(key.encrypt(tagged)!)), '/', \(future), 1, 1, 1)",
            "INSERT INTO cookies VALUES ('www.example.com', 'plain', 'visible', X'', '/', 0, 0, 0, -1)",
            "INSERT INTO cookies VALUES ('old.example', 'gone', 'x', X'', '/', \(past), 0, 0, 0)",
        ])
        let cookies = try BrowserImporter.chromiumCookies(folder, key: key)
        XCTAssertEqual(cookies.map(\.name), ["sid", "plain"])
        XCTAssertEqual(cookies.first?.value, "session-token")
        XCTAssertEqual(cookies.first?.sameSite, .sameSiteLax)
        XCTAssertTrue(cookies.first?.isHTTPOnly == true && cookies.first?.isSecure == true)
        XCTAssertNil(cookies.last?.expires, "no expiry date is a session cookie")
    }

    func testChromiumAddressesAndCards() throws {
        let key = ChromiumKey(password: Data("k".utf8))
        try makeDB("Web Data", [
            "CREATE TABLE credit_cards (guid TEXT, name_on_card TEXT, expiration_month INTEGER, expiration_year INTEGER, card_number_encrypted BLOB, nickname TEXT)",
            "INSERT INTO credit_cards VALUES ('c1', 'Ada Lovelace', 7, 2031, \(hex(key.encrypt(Data("4111 1111 1111 1111".utf8))!)), 'Travel')",
            "INSERT INTO credit_cards VALUES ('c2', 'Bad', 7, 2031, \(hex(key.encrypt(Data("1234".utf8))!)), '')",
            "CREATE TABLE addresses (guid TEXT, use_date INTEGER)",
            "INSERT INTO addresses VALUES ('a1', 10)",
            "CREATE TABLE address_type_tokens (guid TEXT, type INTEGER, value TEXT, verification_status INTEGER, observations BLOB)",
            "INSERT INTO address_type_tokens VALUES ('a1', 7, 'Ada Lovelace', 0, NULL)",
            "INSERT INTO address_type_tokens VALUES ('a1', 77, '12 Analytical St\nUnit 3', 0, NULL)",
            "INSERT INTO address_type_tokens VALUES ('a1', 33, 'London', 0, NULL)",
            "INSERT INTO address_type_tokens VALUES ('a1', 35, 'N1 1AA', 0, NULL)",
            "INSERT INTO address_type_tokens VALUES ('a1', 36, 'GB', 0, NULL)",
            "INSERT INTO address_type_tokens VALUES ('a1', 9, 'ada@example.com', 0, NULL)",
            "INSERT INTO address_type_tokens VALUES ('a1', 14, '+44 20 7946 0000', 0, NULL)",
            "INSERT INTO address_type_tokens VALUES ('a2', 33, '', 0, NULL)",
        ])
        let autofill = try BrowserImporter.chromiumAutofill(folder, key: key)
        XCTAssertEqual(autofill.cards.count, 1, "a number that isn't a card is left out")
        XCTAssertEqual(autofill.cards.first?.number, "4111111111111111")
        XCTAssertEqual(autofill.cards.first?.nickname, "Travel")
        XCTAssertEqual(autofill.addresses.count, 1, "an address with nothing in it is left out")
        let address = try XCTUnwrap(autofill.addresses.first)
        XCTAssertEqual(address.name, "Ada Lovelace")
        XCTAssertEqual(address.line1, "12 Analytical St")
        XCTAssertEqual(address.line2, "Unit 3")
        XCTAssertEqual(address.city, "London")
        XCTAssertEqual(address.postalCode, "N1 1AA")
        XCTAssertEqual(address.country, Locale.current.localizedString(forRegionCode: "GB"))
        XCTAssertEqual(address.email, "ada@example.com")
    }

    // MARK: Firefox

    private let keyID = Data([0xF8] + [UInt8](repeating: 0, count: 14) + [1])

    /// An entry as NSS writes it with PBES2 (PBKDF2-HMAC-SHA256, AES-256-CBC).
    private func pbes2(_ plain: Data, globalSalt: Data, password: String) -> Data {
        let salt = Data((0..<32).map { UInt8($0) })
        let hashed = Data(Insecure.SHA1.hash(data: globalSalt + Data(password.utf8)))
        let key = ImportCrypto.pbkdf2(hashed, salt: salt, iterations: 1000, length: 32, prf: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256))!
        let iv14 = Data(repeating: 0x09, count: 14)
        let cipher = ImportCrypto.encryptCBC(plain, key: key, iv: Data([0x04, 0x0E]) + iv14)!
        return DER.sequence([
            .sequence([
                .oid(NSSKeyStore.pbes2),
                .sequence([
                    .sequence([.oid(NSSKeyStore.pbkdf2), .sequence([.octets(salt), .integer(Data([0x03, 0xE8])), .integer(Data([32])), .sequence([.oid(NSSKeyStore.hmacSHA256)])])]),
                    .sequence([.oid(NSSKeyStore.aes256CBC), .octets(iv14)]),
                ]),
            ]),
            .octets(cipher),
        ]).encoded
    }

    /// The pre-2020 entry format: PBE with SHA-1 and 3DES.
    private func sha1TripleDES(_ plain: Data, globalSalt: Data, password: String) -> Data {
        let entrySalt = Data(repeating: 0x42, count: 20)
        let hashed = Data(Insecure.SHA1.hash(data: globalSalt + Data(password.utf8)))
        let (key, iv) = NSSKeyStore.tripleDESKey(hashedPassword: hashed, entrySalt: entrySalt)
        let cipher = ImportCrypto.encryptCBC(plain, key: key, iv: iv, algorithm: CCAlgorithm(kCCAlgorithm3DES))!
        return DER.sequence([
            .sequence([.oid(NSSKeyStore.sha1TripleDES), .sequence([.octets(entrySalt), .integer(Data([1]))])]),
            .octets(cipher),
        ]).encoded
    }

    private func writeKey4(masterKey: Data, password: String, legacy: Bool = false) throws {
        let globalSalt = Data(repeating: 0x5A, count: 20)
        let entry = legacy ? sha1TripleDES : pbes2
        try makeDB("key4.db", [
            "CREATE TABLE metaData (id PRIMARY KEY UNIQUE ON CONFLICT REPLACE, item1, item2)",
            "INSERT INTO metaData VALUES ('password', \(hex(globalSalt)), \(hex(entry(Data("password-check".utf8), globalSalt, password))))",
            "CREATE TABLE nssPrivate (id PRIMARY KEY UNIQUE ON CONFLICT ABORT, a11, a102)",
            "INSERT INTO nssPrivate VALUES (1, \(hex(entry(masterKey, globalSalt, password))), \(hex(keyID)))",
        ])
    }

    /// A logins.json field: key ID, cipher and IV, ciphertext.
    private func loginField(_ text: String, key: Data, aes: Bool) -> String {
        let iv = Data(repeating: 0x11, count: aes ? 16 : 8)
        let cipher = aes
            ? ImportCrypto.encryptCBC(Data(text.utf8), key: key.prefix(32), iv: iv)!
            : ImportCrypto.encryptCBC(Data(text.utf8), key: key.prefix(24), iv: iv, algorithm: CCAlgorithm(kCCAlgorithm3DES))!
        return DER.sequence([
            .octets(keyID),
            .sequence([.oid(aes ? NSSKeyStore.aes256CBC : NSSKeyStore.tripleDESCBC), .octets(iv)]),
            .octets(cipher),
        ]).encoded.base64EncodedString()
    }

    private func writeLogins(key: Data, aes: Bool) throws {
        let logins: [[String: Any]] = [
            ["hostname": "https://example.com", "encryptedUsername": loginField("me", key: key, aes: aes),
             "encryptedPassword": loginField("firefox-secret", key: key, aes: aes), "encType": 1],
            ["hostname": "chrome://FirefoxAccounts", "encryptedUsername": loginField("x", key: key, aes: aes),
             "encryptedPassword": loginField("y", key: key, aes: aes), "encType": 1],
        ]
        let data = try JSONSerialization.data(withJSONObject: ["logins": logins, "version": 3])
        try data.write(to: folder.appending(path: "logins.json"))
    }

    func testFirefoxLoginsWithAES() throws {
        let master = Data((0..<32).map { UInt8(200 - $0) })
        try writeKey4(masterKey: master, password: "")
        try writeLogins(key: master, aes: true)
        let logins = try BrowserImporter.firefoxLogins(folder, primaryPassword: nil)
        XCTAssertEqual(logins.map(\.address), ["https://example.com"], "Firefox's own entries are left out")
        XCTAssertEqual(logins.first?.username, "me")
        XCTAssertEqual(logins.first?.password, "firefox-secret")
    }

    func testFirefoxLoginsWithTripleDESAndOldKeyDatabase() throws {
        let master = Data((0..<24).map { UInt8($0 * 3) })
        try writeKey4(masterKey: master, password: "", legacy: true)
        try writeLogins(key: master, aes: false)
        XCTAssertEqual(try BrowserImporter.firefoxLogins(folder, primaryPassword: nil).map(\.password), ["firefox-secret"])
    }

    func testFirefoxPrimaryPassword() throws {
        let master = Data(repeating: 0x33, count: 32)
        try writeKey4(masterKey: master, password: "correct horse")
        try writeLogins(key: master, aes: true)
        XCTAssertThrowsError(try BrowserImporter.firefoxLogins(folder, primaryPassword: nil)) { error in
            guard case .locked = error as? ImportProblem else { return XCTFail("expected .locked, got \(error)") }
        }
        XCTAssertThrowsError(try BrowserImporter.firefoxLogins(folder, primaryPassword: "wrong"))
        XCTAssertEqual(try BrowserImporter.firefoxLogins(folder, primaryPassword: "correct horse").map(\.password), ["firefox-secret"])
    }

    func testFirefoxAddresses() throws {
        let json: [String: Any] = ["version": 1, "addresses": [
            ["given-name": "Grace", "family-name": "Hopper", "street-address": "1 Navy Way\nSuite 2", "address-level2": "Arlington",
             "address-level1": "VA", "postal-code": "22201", "country": "US", "tel": "+15555550100", "email": "grace@example.com"],
            ["deleted": true],
        ], "creditCards": []]
        try JSONSerialization.data(withJSONObject: json).write(to: folder.appending(path: "autofill-profiles.json"))
        let addresses = try BrowserImporter.firefoxAutofill(folder).addresses
        XCTAssertEqual(addresses.count, 1)
        XCTAssertEqual(addresses.first?.name, "Grace Hopper")
        XCTAssertEqual(addresses.first?.line2, "Suite 2")
        XCTAssertEqual(addresses.first?.state, "VA")
    }

    // MARK: Safari

    /// Builds a Cookies.binarycookies file with one page.
    private func binaryCookies(_ cookies: [(domain: String, name: String, path: String, value: String, flags: UInt32, expires: Date)]) -> Data {
        func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func be32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
        func le64(_ d: Double) -> Data { withUnsafeBytes(of: d.bitPattern.littleEndian) { Data($0) } }
        var records: [Data] = []
        for c in cookies {
            var strings = Data()
            let base = 56
            let domainAt = base, nameAt = domainAt + c.domain.utf8.count + 1
            let pathAt = nameAt + c.name.utf8.count + 1, valueAt = pathAt + c.path.utf8.count + 1
            for s in [c.domain, c.name, c.path, c.value] { strings += Data(s.utf8) + Data([0]) }
            var r = Data()
            r += le32(UInt32(base + strings.count)) + le32(0) + le32(c.flags) + le32(0)
            r += le32(UInt32(domainAt)) + le32(UInt32(nameAt)) + le32(UInt32(pathAt)) + le32(UInt32(valueAt))
            r += le32(0) + le32(0)
            r += le64(c.expires.timeIntervalSinceReferenceDate) + le64(Date().timeIntervalSinceReferenceDate)
            records.append(r + strings)
        }
        var page = Data([0, 0, 1, 0]) + le32(UInt32(records.count))
        var offset = 8 + 4 * records.count + 4
        for r in records { page += le32(UInt32(offset)); offset += r.count }
        page += le32(0)
        for r in records { page += r }
        return Data("cook".utf8) + be32(1) + be32(UInt32(page.count)) + page + Data(repeating: 0, count: 8)
    }

    func testSafariBinaryCookies() {
        let data = binaryCookies([
            (".example.com", "sid", "/", "abc123", 5, Date().addingTimeInterval(3600)),
            ("old.example", "gone", "/", "x", 0, Date().addingTimeInterval(-3600)),
            ("www.example.org", "pref", "/app", "dark", 0, Date().addingTimeInterval(7200)),
        ])
        let cookies = BrowserImporter.parseBinaryCookies(data)
        XCTAssertEqual(cookies.map(\.name), ["sid", "pref"], "expired cookies are left out")
        XCTAssertEqual(cookies.first?.value, "abc123")
        XCTAssertTrue(cookies.first?.isSecure == true && cookies.first?.isHTTPOnly == true)
        XCTAssertEqual(cookies.last?.path, "/app")
        XCTAssertTrue(BrowserImporter.parseBinaryCookies(Data("nope".utf8)).isEmpty)
        XCTAssertTrue(BrowserImporter.parseBinaryCookies(data.prefix(40)).isEmpty, "a cut-off file reads as nothing, not a crash")
    }

    /// The files in Safari's "Export Browsing Data" ZIP.
    private func writeSafariExport(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let history: [String: Any] = [
            "metadata": ["browser_name": "Safari", "data_type": "history", "schema_version": 1],
            "history": [
                ["url": "https://example.com/", "title": "Old title", "time_usec": 1_700_000_000_000_000, "visit_count": 2],
                ["url": "https://example.com/", "title": "Example", "time_usec": 1_710_000_000_000_000, "visit_count": 5],
                ["url": "file:///etc/passwd", "time_usec": 1_710_000_000_000_000, "visit_count": 1],
            ],
        ]
        try JSONSerialization.data(withJSONObject: history).write(to: dir.appending(path: "History.json"))
        let cards: [String: Any] = [
            "metadata": ["data_type": "payment_cards"],
            "payment_cards": [["card_number": "5555555555554444", "card_name": "Work", "cardholder_name": "Ada Lovelace",
                               "card_expiration_month": 3, "card_expiration_year": 2030]],
        ]
        try JSONSerialization.data(withJSONObject: cards).write(to: dir.appending(path: "PaymentCards.json"))
        try "Title,URL,Username,Password,Notes,OTPAuth\nExample,https://example.com/,ada,\"pa,ss\",,otpauth://totp/x?secret=JBSWY3DPEHPK3PXP\n"
            .write(to: dir.appending(path: "Passwords.csv"), atomically: true, encoding: .utf8)
        try """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <TITLE>Bookmarks</TITLE><H1>Bookmarks</H1>
        <DL><p>
        <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">Favourites</H3>
        <DL><p><DT><A HREF="https://bar.example/">Bar</A></DL><p>
        <DT><H3>Reading List</H3>
        <DL><p><DT><A HREF="https://read.example/">Later</A></DL><p>
        </DL><p>
        """.write(to: dir.appending(path: "Bookmarks.html"), atomically: true, encoding: .utf8)
    }

    func testSafariExportFolderAndZip() throws {
        let dir = folder.appending(path: "Safari Export")
        try writeSafariExport(to: dir)
        let zip = folder.appending(path: "Safari Export.zip")
        try Zip.compress(dir, to: zip)

        for source in [dir, zip] {
            let bundle = try BrowserImporter.readExport(source)
            XCTAssertEqual(bundle.history?.count, 1, "one entry per page, web pages only (\(source.lastPathComponent))")
            XCTAssertEqual(bundle.history?.first?.title, "Example")
            XCTAssertEqual(bundle.history?.first?.visits, 5)
            XCTAssertEqual(bundle.logins?.first?.password, "pa,ss")
            XCTAssertEqual(bundle.logins?.first?.totp, "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP")
            XCTAssertEqual(bundle.autofill?.cards.first?.number, "5555555555554444")
            XCTAssertEqual(bundle.autofill?.cards.first?.name, "Ada Lovelace")
            XCTAssertEqual(bundle.bookmarks?.bar.map(\.title), ["Bar"])
            XCTAssertEqual(bundle.bookmarks?.roots.map(\.title), ["Reading List"])
        }
    }

    // MARK: Chromium open tabs

    private func le(_ values: Int32...) -> [UInt8] {
        values.flatMap { v in (0..<4).map { UInt8(UInt32(bitPattern: v) >> (8 * $0) & 0xFF) } }
    }

    private func navigation(tab: Int32, index: Int32, url: String, title: String) -> (UInt8, [UInt8]) {
        var p = ChromiumSession.PickleWriter()
        p.int32(tab); p.int32(index); p.string(url); p.string16(title); p.string("page-state"); p.int32(0)
        return (6, p.bytes)
    }

    private func group(tab: Int32, high: UInt64, low: UInt64) -> (UInt8, [UInt8]) {
        var body = le(tab, 0)
        body += (0..<8).map { UInt8(high >> (8 * UInt64($0)) & 0xFF) } + (0..<8).map { UInt8(low >> (8 * UInt64($0)) & 0xFF) }
        body += [1, 0, 0, 0, 0, 0, 0, 0]
        return (25, body)
    }

    private func groupMetadata(high: UInt64, low: UInt64, title: String, color: UInt32, collapsed: Bool) -> (UInt8, [UInt8]) {
        var p = ChromiumSession.PickleWriter()
        p.uint64(high); p.uint64(low); p.string16(title); p.uint32(color); p.bool(collapsed); p.bool(false)
        return (27, p.bytes)
    }

    /// Two normal windows and a pop-up: a pinned tab, a two-tab group, a tab that went back in its
    /// history, a closed tab and a closed window.
    private func sessionFile() -> Data {
        ChromiumSession.file([
            (9, le(1, 0)), (9, le(2, 1)), (9, le(3, 0)), (9, le(4, 0)),
            (0, le(1, 10)), (2, le(10, 0)), navigation(tab: 10, index: 0, url: "https://mail.example/", title: "Mail"), (12, le(10, 1)),
            (0, le(1, 11)), (2, le(11, 2)), navigation(tab: 11, index: 0, url: "https://news.example/a", title: "A"),
            navigation(tab: 11, index: 1, url: "https://news.example/b", title: "B ✨"), (7, le(11, 0)),
            (0, le(1, 12)), (2, le(12, 1)), navigation(tab: 12, index: 0, url: "https://docs.example/1", title: "Doc 1"),
            group(tab: 12, high: 7, low: 9),
            (0, le(3, 13)), (2, le(13, 0)), navigation(tab: 13, index: 0, url: "https://docs.example/2", title: "Doc 2"),
            group(tab: 13, high: 7, low: 9),
            groupMetadata(high: 7, low: 9, title: "Research", color: 6, collapsed: true),
            (0, le(1, 14)), (2, le(14, 3)), navigation(tab: 14, index: 0, url: "https://closed.example/", title: "Gone"), (16, le(14, 0, 0, 0)),
            (0, le(2, 15)), navigation(tab: 15, index: 0, url: "https://popup.example/", title: "Pop-up"),
            (0, le(4, 16)), navigation(tab: 16, index: 0, url: "https://window-closed.example/", title: "W"), (17, le(4, 0, 0, 0)),
            (0, le(3, 17)), (2, le(17, 1)), navigation(tab: 17, index: 0, url: "chrome://settings/", title: "Settings"),
            (255, []),
        ])
    }

    func testChromiumSessionTabsAndGroups() throws {
        let open = try XCTUnwrap(ChromiumSession.parse(sessionFile()))
        XCTAssertEqual(open.pinned.map(\.title), ["Mail"])
        XCTAssertEqual(open.tabs.map(\.url.absoluteString), ["https://news.example/a"], "the page the tab is on, not the last one it visited")
        XCTAssertEqual(open.groups.count, 1, "one group, though its tabs are in two windows")
        let research = try XCTUnwrap(open.groups.first)
        XCTAssertEqual(research.title, "Research")
        XCTAssertEqual(research.color, "purple")
        XCTAssertTrue(research.collapsed)
        XCTAssertEqual(research.tabs.map(\.title), ["Doc 1", "Doc 2"])
        XCTAssertNil(ChromiumSession.parse(Data("SNSS".utf8) + Data([5, 0, 0, 0])), "an encrypted file isn't read as empty")
        XCTAssertNotNil(ChromiumSession.parse(sessionFile().prefix(200)), "a file cut off mid-command keeps what came before")
    }

    func testChromiumSessionPruning() throws {
        let data = ChromiumSession.file([
            (0, le(1, 1)),
            navigation(tab: 1, index: 0, url: "https://a.example/", title: "a"),
            navigation(tab: 1, index: 1, url: "https://b.example/", title: "b"),
            navigation(tab: 1, index: 2, url: "https://c.example/", title: "c"),
            (7, le(1, 2)),
            (24, le(1, 0, 2)),
        ])
        XCTAssertEqual(try XCTUnwrap(ChromiumSession.parse(data)).tabs.map(\.title), ["c"], "pruned entries shift the selection down")
    }

    func testChromiumOpenTabsFromProfileFolder() throws {
        let sessions = folder.appending(path: "Sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try sessionFile().write(to: sessions.appending(path: "Session_13380000000000000"))
        try ChromiumSession.file([]).write(to: sessions.appending(path: "Session_13390000000000000"))
        XCTAssertEqual(try BrowserImporter.chromiumOpenTabs(folder).count, 4, "an empty newer file (Chrome just started) is passed over")
    }

    @MainActor
    func testOpenTabsGoIntoTheSpace() throws {
        let open = try XCTUnwrap(ChromiumSession.parse(sessionFile()))
        let space = Space(name: "Test", icon: "star.fill", colorHex: "#111827", profileID: UUID())
        space.tabs = [Tab(url: URL(string: "https://already.example/")!)]
        let make = { (t: ImportedTab, pinned: Bool) in Tab(url: t.url, title: t.title, homeURL: pinned ? t.url : nil) }
        let added = BrowserImporter.addOpenTabs(open, to: space, newTabsAtTop: false, make: make)
        XCTAssertEqual(added.tabs, 4)
        XCTAssertEqual(added.groups, 1)
        XCTAssertEqual(space.pinned.map(\.title), ["Mail"])
        XCTAssertEqual(space.folders.map(\.name), ["Research"])
        XCTAssertEqual(space.folders.first?.color, "purple")
        XCTAssertEqual(space.folders.first?.isOpen, false)
        XCTAssertEqual(space.folders.first?.tabs.map(\.title), ["Doc 1", "Doc 2"])
        XCTAssertEqual(space.tabs.map(\.title), ["", "A"], "the rest go in the tab list")
        XCTAssertNil(space.tabs.last?.homeURL, "a loose tab has no home page")

        let again = BrowserImporter.addOpenTabs(open, to: space, newTabsAtTop: false, make: make)
        XCTAssertEqual(again.tabs, 0, "importing twice adds nothing")
        XCTAssertEqual(space.folders.count, 1)
    }

    @MainActor
    func testAnImportStaysWithTheProfileItStartedIn() {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let personal = Profile(name: "Personal", icon: "person", usesSharedStore: true)
        let work = Profile(name: "Work", icon: "briefcase", usesSharedStore: true)
        window.profiles = [personal, work]
        let home = Space(name: "Home", icon: "house", colorHex: "#111827", profileID: personal.id)
        window.spaces = [home, Space(name: "Work", icon: "briefcase", colorHex: "#123456", profileID: work.id)]
        window.currentSpaceIndex = 0
        XCTAssertTrue(window.currentProfile === personal)
        let target = BrowserImporter.Target(window)

        // The user switches to the other profile's space while the import reads.
        window.currentSpaceIndex = 1
        XCTAssertTrue(window.currentProfile === work)

        var bundle = ImportBundle()
        bundle.layout = ImportedLayout(favorites: [ImportedTab(title: "Mail", url: URL(string: "https://mail.example/")!)])
        bundle.openTabs = ImportedOpenTabs(tabs: [ImportedTab(title: "Docs", url: URL(string: "https://docs.example/")!)])
        _ = BrowserImporter.apply(bundle, to: window, target: target)

        XCTAssertEqual(personal.favorites.map(\.title), ["Mail"])
        XCTAssertTrue(work.favorites.isEmpty)
        XCTAssertEqual(home.tabs.map(\.title), ["Docs"])
        XCTAssertTrue(window.spaces[1].tabs.isEmpty)
    }

    @MainActor
    func testDeletingDestinationStopsEntireImportBeforeWriting() async throws {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let home = Profile(name: "Personal", icon: "person")
        let work = Profile(name: "Work", icon: "briefcase")
        window.profiles = [home, work]
        window.currentSpace.profileID = home.id
        let target = BrowserImporter.Target(window, profile: work)
        // A replacement with the same name must not inherit the pending import.
        window.profiles = [home, Profile(name: "Work", icon: "briefcase")]
        let csv = folder.appendingPathComponent("logins.csv")
        try "url,username,password\nhttps://work.example/,tester,fixture"
            .write(to: csv, atomically: true, encoding: .utf8)
        let outcome = await BrowserImporter.runExport(csv, into: window, target: target)
        XCTAssertEqual(outcome, .failed(BrowserImporter.destinationGone, needsAccess: false))
        let tabs = ImportedOpenTabs(tabs: [.init(title: "Work", url: URL(string: "https://work.example/")!)])
        XCTAssertNil(BrowserImporter.apply(ImportBundle(openTabs: tabs), to: window, target: target))
        XCTAssertTrue(window.allTabs.isEmpty)
        let added = await BrowserImporter.applyCookies([], to: target, in: window)
        XCTAssertNil(added)
    }

    @MainActor
    func testOpenTabsForAProfileWithNoSpaceGetASpaceOfItsOwn() {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let personal = Profile(name: "Personal", icon: "person", usesSharedStore: true)
        let work = Profile(name: "Work", icon: "briefcase", usesSharedStore: true)
        window.profiles = [personal, work]
        let home = Space(name: "Home", icon: "house", colorHex: "#111827", profileID: personal.id)
        window.spaces = [home]
        window.currentSpaceIndex = 0
        let target = BrowserImporter.Target(window, profile: work)
        XCTAssertNil(target.space, "the Work profile has no space here")

        var bundle = ImportBundle()
        bundle.openTabs = ImportedOpenTabs(tabs: [ImportedTab(title: "Docs", url: URL(string: "https://docs.example/")!)])
        _ = BrowserImporter.apply(bundle, to: window, target: target)

        XCTAssertTrue(home.tabs.isEmpty, "nothing lands in another profile's space")
        let made = window.spaces.filter { $0.profileID == work.id }
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made.first?.tabs.map(\.title), ["Docs"])
    }

    // MARK: Adding

    func testImportedLoginsMergeIntoTheVault() {
        let store = PasswordStore(folder: folder)
        let profile = UUID()
        store.save(origin: "https://example.com", username: "ada", password: "old", profile: profile)
        let added = store.importLogins([
            ImportedLogin(address: "https://example.com/login", username: "ada", password: "new", totp: "JBSWY3DPEHPK3PXP"),
            ImportedLogin(address: "shop.example", username: "ada", password: "p"),
            ImportedLogin(address: "not a url ::", username: "x", password: ""),
        ], profile: profile)
        XCTAssertEqual(added, 2)
        XCTAssertEqual(store.logins.count, 2)
        XCTAssertEqual(store.logins.first { $0.origin == "https://example.com" }?.password, "new")
        XCTAssertEqual(store.logins.first { $0.origin == "https://example.com" }?.totpSecret, "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(store.importLogins([ImportedLogin(address: "https://shop.example", username: "ada", password: "p")], profile: profile), 0,
                       "importing the same sign-in again changes nothing")
    }

    func testImportedAutofillIsNotDoubled() {
        let store = AutofillStore(folder: folder)
        let profile = UUID()
        let address = SavedAddress(profile: UUID(), name: "Ada Lovelace", line1: "12 Analytical St", postalCode: "N1 1AA")
        XCTAssertEqual(store.importAddresses([address, address], profile: profile), 1)
        XCTAssertEqual(store.importAddresses([SavedAddress(profile: UUID(), name: "ada lovelace", line1: "12 Analytical St.", postalCode: "n1 1aa")], profile: profile), 0)
        let card = SavedCard(profile: UUID(), number: "4111111111111111", name: "Ada", expMonth: 1, expYear: 2030)
        XCTAssertEqual(store.importCards([card], profile: profile), 1)
        XCTAssertEqual(store.importCards([card], profile: profile), 0)
        let renewed = SavedCard(profile: UUID(), number: "4111 1111 1111 1111", name: "Ada", expMonth: 1, expYear: 2034)
        XCTAssertEqual(store.importCards([renewed], profile: profile), 1, "a later expiry date replaces the old one")
        XCTAssertEqual(store.cards(for: profile).map(\.expYear), [2034])
    }
}
