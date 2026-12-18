import XCTest
@testable import Tuff

final class StartupRecoveryTests: XCTestCase {
    func testInterruptedLaunchesAndCleanExit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func launch() -> StartupRecovery {
            var recovery = StartupRecovery(directory: root)
            recovery.begin()
            return recovery
        }
        XCTAssertFalse(launch().shouldRecover)
        XCTAssertFalse(launch().shouldRecover)
        let third = launch()
        XCTAssertTrue(third.shouldRecover)
        XCTAssertFalse(third.bypassSession)
        let fourth = launch()
        XCTAssertTrue(fourth.bypassSession)
        fourth.finish()
        let normal = launch()
        XCTAssertFalse(normal.shouldRecover)
        normal.recoverOnRestart()
        XCTAssertTrue(launch().shouldRecover)
    }
}
