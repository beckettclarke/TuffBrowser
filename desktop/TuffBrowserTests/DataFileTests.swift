import CryptoKit
import XCTest
@testable import Tuff

/// Damaged data files: never read as empty and saved over, and one bad entry costs only itself.
final class DataFileTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("datafile-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func settle() {
        let done = expectation(description: "written")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    func testMissingFileIsEmptyNotDamaged() {
        let loaded = DataFile.loadList(String.self, from: folder.appendingPathComponent("none.json"))
        XCTAssertNil(loaded.value)
        XCTAssertFalse(loaded.damaged)
    }

    func testListLosesOnlyItsBadEntries() throws {
        let file = folder.appendingPathComponent("list.json")
        try Data(#"[1, "two", 3, {"x": 1}, 5]"#.utf8).write(to: file)
        let loaded = DataFile.loadList(Int.self, from: file)
        XCTAssertEqual(loaded.value, [1, 3, 5])
        XCTAssertTrue(loaded.damaged)
        XCTAssertEqual(loaded.dropped, 2)
        // The original stays (it will be saved over) and a copy is kept aside.
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(names().filter { $0.hasPrefix("list-unreadable-") }.count, 1)
    }

    func testUnreadableFileIsMovedAsideAndCopiesArePruned() throws {
        let file = folder.appendingPathComponent("thing.json")
        for second in 0..<5 {
            try Data("not json".utf8).write(to: file)
            let stamp = DataFile.stamp(Date(timeIntervalSince1970: 1_000_000 + Double(second)))
            XCTAssertNotNil(DataFile.setAside(file, stamp: stamp))
        }
        try Data("{".utf8).write(to: file)
        let loaded = DataFile.load([String: Int].self, from: file)
        XCTAssertNil(loaded.value)
        XCTAssertTrue(loaded.damaged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "moved out of the way of the next save")
        XCTAssertEqual(names().filter { $0.hasPrefix("thing-unreadable-") }.count, DataFile.keptCopies)
    }

    func testBookmarkStoreKeepsWhatItCanRead() throws {
        let file = folder.appendingPathComponent("bookmarks.json")
        let profile = UUID()
        let json = """
        {"\(profile.uuidString)": [
          {"id": "\(UUID().uuidString)", "title": "Good", "url": "https://good.example/"},
          {"id": "not a uuid", "title": 7},
          {"id": "\(UUID().uuidString)", "title": "Folder", "children": [
            {"id": "\(UUID().uuidString)", "title": "Inside", "url": "https://inside.example/"},
            {"title": ["bad"]}
          ]}
        ]}
        """
        try Data(json.utf8).write(to: file)
        let store = BookmarkStore(file: file)
        let items = store.items(for: profile)
        XCTAssertEqual(items.map(\.title), ["Good", "Folder"])
        XCTAssertEqual(items.last?.children.map(\.title), ["Inside"])
        XCTAssertTrue(store.loadDamaged)
        XCTAssertEqual(names().filter { $0.hasPrefix("bookmarks-unreadable-") }.count, 1)
    }

    func testHistoryLosesOnlyItsBadEntry() throws {
        let file = folder.appendingPathComponent("history.json")
        let store = HistoryStore(file: file, loadInBackground: false, limit: 100)
        let profile = UUID()
        let original = AppSettings.shared.privacy
        var privacy = original
        privacy.saveHistory = true
        AppSettings.shared.privacy = privacy
        defer { AppSettings.shared.privacy = original }
        store.record(url: URL(string: "https://one.example/")!, title: "One", profileID: profile)
        store.record(url: URL(string: "https://two.example/")!, title: "Two", profileID: profile)
        store.saveNow(synchronously: true)
        var list = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [Any])
        list.insert(["url": 42], at: 1)
        try JSONSerialization.data(withJSONObject: list).write(to: file)

        let reread = HistoryStore(file: file, loadInBackground: false, limit: 100)
        XCTAssertEqual(reread.count(profileID: profile), 2)
        XCTAssertEqual(names().filter { $0.hasPrefix("history-unreadable-") }.count, 1)
    }

    func testPasswordsWithoutTheirKeyAreSetAsideNotReplaced() throws {
        let profile = UUID()
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://example.com", username: "me", password: "secret", profile: profile)
        settle()
        let sealed = try Data(contentsOf: folder.appendingPathComponent("passwords.sealed"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("passwords.key"))

        let reopened = PasswordStore(folder: folder)
        XCTAssertTrue(reopened.logins.isEmpty)
        XCTAssertTrue(reopened.loadDamaged)
        XCTAssertFalse(reopened.unavailable)
        let aside = try XCTUnwrap(names().first { $0.hasPrefix("passwords-unreadable-") && $0.hasSuffix(".sealed") })
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(aside)), sealed)

        // New saves go to a new vault with a new key; the old one is untouched.
        reopened.save(origin: "https://new.example", username: "me", password: "new", profile: profile)
        settle()
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(aside)), sealed)
        XCTAssertEqual(PasswordStore(folder: folder).logins.map(\.password), ["new"])
    }

    func testPasswordsWithTheWrongKeyKeepTheirKey() throws {
        let profile = UUID()
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://example.com", username: "me", password: "secret", profile: profile)
        settle()
        let keyFile = folder.appendingPathComponent("passwords.key")
        let rightKey = try Data(contentsOf: keyFile)
        try SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.write(to: keyFile)

        let reopened = PasswordStore(folder: folder)
        XCTAssertTrue(reopened.logins.isEmpty)
        XCTAssertTrue(reopened.loadDamaged)
        let sealedAside = try XCTUnwrap(names().first { $0.hasPrefix("passwords-unreadable-") && $0.hasSuffix(".sealed") })
        let keyAside = folder.appendingPathComponent(sealedAside.replacingOccurrences(of: ".sealed", with: ".key"))
        XCTAssertNotEqual(try Data(contentsOf: keyAside), rightKey, "the key it was found with goes with it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("passwords.sealed").path))
    }

    func testDamagedLoginCostsOnlyItself() throws {
        let profile = UUID()
        let store = PasswordStore(folder: folder)
        store.save(origin: "https://a.example", username: "a", password: "1", profile: profile)
        store.save(origin: "https://b.example", username: "b", password: "2", profile: profile)
        settle()
        // Reseal the vault with one login broken.
        let key = SymmetricKey(data: try Data(contentsOf: folder.appendingPathComponent("passwords.key")))
        let sealedFile = folder.appendingPathComponent("passwords.sealed")
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: sealedFile)), using: key)
        var vault = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        var logins = try XCTUnwrap(vault["logins"] as? [[String: Any]])
        logins[0]["password"] = 12
        vault["logins"] = logins
        try AES.GCM.seal(JSONSerialization.data(withJSONObject: vault), using: key).combined!.write(to: sealedFile)

        let reopened = PasswordStore(folder: folder)
        XCTAssertEqual(reopened.logins.count, 1)
        XCTAssertTrue(reopened.loadDamaged)
        XCTAssertTrue(names().contains { $0.hasPrefix("passwords-unreadable-") && $0.hasSuffix(".sealed") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: sealedFile.path), "still opens with its key")
    }

    func testClearedHistoryLeavesTheRecoveryCopiesAndReachesSync() throws {
        let personal = UUID(), work = UUID()
        let file = folder.appendingPathComponent("history.json")
        let mail = URL(string: "https://mail.example/")!, docs = URL(string: "https://docs.example/")!
        let copy = folder.appendingPathComponent("history-unreadable-2026-01-01T000000.json")
        try JSONEncoder().encode([
            HistoryEntry(url: mail, title: "Mail", lastVisit: Date(), visits: 1, visitDates: [Date()], profileID: personal),
            HistoryEntry(url: docs, title: "Docs", lastVisit: Date(), visits: 1, visitDates: [Date()], profileID: work),
        ]).write(to: copy)
        let broken = folder.appendingPathComponent("history-unreadable-2025-01-01T000000.json")
        try Data(#"[{"url":"https://mail.example/","ti"#.utf8).write(to: broken)

        let store = HistoryStore(file: file, loadInBackground: false)
        store.record(url: mail, title: "Mail", profileID: personal)
        var told: [URL] = []
        let watcher = NotificationCenter.default.addObserver(forName: HistoryStore.pagesRemoved, object: nil, queue: nil) { note in
            if note.userInfo?["profileID"] as? UUID == personal { told += note.userInfo?["urls"] as? [URL] ?? [] }
        }
        defer { NotificationCenter.default.removeObserver(watcher) }
        store.clear(profileID: personal, synchronously: true)

        XCTAssertEqual(told, [mail], "other devices are told to delete it too")
        XCTAssertFalse(FileManager.default.fileExists(atPath: broken.path), "a copy that can't be checked goes")
        let kept = try JSONDecoder().decode([HistoryEntry].self, from: Data(contentsOf: copy))
        XCTAssertEqual(kept.map(\.url), [docs], "the other profile's pages stay recoverable")

        store.clear(synchronously: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    func testSaveGuidanceAndFailureTrackerBatchingAndRecovery() throws {
        let outOfSpace = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        XCTAssertTrue(DataFile.saveGuidance(for: outOfSpace).localizedCaseInsensitiveContains("disk space"))

        let noPermission = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        XCTAssertTrue(DataFile.saveGuidance(for: noPermission).localizedCaseInsensitiveContains("permission"))

        let posixReadOnly = NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS))
        XCTAssertTrue(DataFile.saveGuidance(for: posixReadOnly).localizedCaseInsensitiveContains("permission"))

        var tracker = SaveFailureTracker()
        var retried = false
        XCTAssertTrue(tracker.recordFailure(.bookmarks, error: outOfSpace, retry: { retried = true }))
        // Repeated failure for the same item does not re-notify until it recovers or is retried.
        XCTAssertFalse(tracker.recordFailure(.bookmarks, error: outOfSpace, retry: { retried = true }))
        // A different item failing batches into the pending notification.
        XCTAssertTrue(tracker.recordFailure(.passwords, error: noPermission, retry: nil))

        let batch = tracker.drainPending()
        XCTAssertEqual(batch.map(\.item), [.bookmarks, .passwords])
        XCTAssertTrue(tracker.drainPending().isEmpty)

        // Preparing a retry allows a subsequent failure to notify again.
        tracker.prepareRetry(for: [.bookmarks])
        XCTAssertTrue(tracker.recordFailure(.bookmarks, error: outOfSpace, retry: { retried = true }))
        XCTAssertEqual(tracker.drainPending().map(\.item), [.bookmarks])

        // Recovery is only announced once every previously failing item succeeds.
        XCTAssertFalse(tracker.recordSuccess(.bookmarks))
        XCTAssertTrue(tracker.recordSuccess(.passwords))
        XCTAssertTrue(tracker.active.isEmpty)

        // DataFile.write succeeds on a valid file with permissions and fails cleanly on an unwritable path.
        let target = folder.appendingPathComponent("saved.json")
        XCTAssertTrue(DataFile.write(Data("{}".utf8), to: target, item: .sites, permissions: 0o600))
        let attrs = try FileManager.default.attributesOfItem(atPath: target.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let missingDir = folder.appendingPathComponent("does-not-exist/file.json")
        XCTAssertFalse(DataFile.write(Data("{}".utf8), to: missingDir, item: .sites))
        XCTAssertFalse(retried)
    }
}
