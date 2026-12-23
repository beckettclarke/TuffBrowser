import CryptoKit
import XCTest
@testable import Tuff

/// The dataFile tests that need the Mac app itself. The rest also run on tuff-core (core/Tests).
final class DataFileAppTests: XCTestCase {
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
