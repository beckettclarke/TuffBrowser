import XCTest
@testable import Tuff

final class AutomaticBackupTests: XCTestCase {
    func testScheduleCatchesUpWithoutRepeating() {
        let now = Date()
        XCTAssertFalse(BackupFrequency.off.due(last: nil, now: now))
        XCTAssertTrue(BackupFrequency.daily.due(last: nil, now: now))
        XCTAssertFalse(BackupFrequency.daily.due(last: now.addingTimeInterval(-86399), now: now))
        XCTAssertTrue(BackupFrequency.daily.due(last: now.addingTimeInterval(-86400), now: now))
        XCTAssertFalse(BackupFrequency.weekly.due(last: now.addingTimeInterval(-86400), now: now))
        XCTAssertTrue(BackupFrequency.weekly.due(last: now.addingTimeInterval(-604800), now: now))
    }

    @MainActor
    func testOnlyRotatesScheduledCopies() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let manual = folder.appendingPathComponent("Tuff Auto personal.tuffbackup")
        try Data().write(to: manual)
        for n in 1...10 {
            let name = AutomaticBackups.filename(at: Date(timeIntervalSince1970: Double(n)))
            try Data().write(to: folder.appendingPathComponent(name))
        }
        try AutomaticBackups.prune(in: folder)
        let copies = try AutomaticBackups.copies(in: folder)
        XCTAssertEqual(copies.map { Int($0.date.timeIntervalSince1970) }, [10, 9, 8, 7, 6, 5, 4])
        XCTAssertTrue(fm.fileExists(atPath: manual.path))
        XCTAssertEqual(AutomaticBackups.items, [.settings, .spaces, .tabs, .bookmarks])
    }
}
