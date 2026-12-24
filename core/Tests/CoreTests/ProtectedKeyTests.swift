#if os(Windows)
import XCTest
@testable import Tuff

/// The vaults' keys on Windows, which only the Windows user who made them can open.
final class ProtectedKeyTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("keys-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func testAKeyReadsBackAndIsNotOnDiskInTheClear() throws {
        let keys = ProtectedKeyBackend(folder: folder), key = Data((0..<32).map { UInt8($0) })
        XCTAssertEqual(keys.read(kind: .passwords), .missing)
        XCTAssertTrue(keys.save(key, kind: .passwords))
        XCTAssertEqual(ProtectedKeyBackend(folder: folder).read(kind: .passwords), .found(key))
        XCTAssertEqual(keys.read(kind: .autofill), .missing)
        let file = folder.appendingPathComponent("passwords.protected")
        XCTAssertNil(try Data(contentsOf: file).range(of: key))
    }

    /// Taking a damaged key for a missing one would make a new key over it, and lose the passwords for good.
    func testADamagedKeyIsNotTakenForAMissingOne() throws {
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://example.com", username: "me", password: "secret")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(PasswordStore(folder: folder).logins.map(\.password), ["secret"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("passwords.key").path))
        let file = folder.appendingPathComponent("passwords.protected"), right = try Data(contentsOf: file)
        try Data("damaged".utf8).write(to: file)
        let reopened = PasswordStore(folder: folder)
        XCTAssertTrue(reopened.unavailable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("passwords.sealed").path))
        try right.write(to: file)
        XCTAssertEqual(PasswordStore(folder: folder).logins.map(\.password), ["secret"])
    }
}
#endif
