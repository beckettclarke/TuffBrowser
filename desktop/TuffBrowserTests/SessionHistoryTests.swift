import XCTest
@testable import Tuff

final class SessionHistoryTests: XCTestCase {
    func testFilesRoundTripAndSweepOrphans() throws {
        let id = UUID(), orphan = UUID()
        let data = Data("history".utf8)
        defer { SessionHistory.sweep(keeping: []) }
        try SessionHistory.write(data, for: id)
        try SessionHistory.write(Data("old".utf8), for: orphan)
        XCTAssertEqual(SessionHistory.read(id), data)

        SessionHistory.sweep(keeping: [id])
        XCTAssertEqual(SessionHistory.read(id), data)
        XCTAssertNil(SessionHistory.read(orphan))
    }

    func testRestoredTabDoesNotReadHistoryForACleanSave() throws {
        let id = UUID(), data = Data("stored history".utf8)
        defer { SessionHistory.sweep(keeping: []) }
        try SessionHistory.write(data, for: id)
        let tab = Tab(id: id, url: URL(string: "https://example.com"), sessionStateStored: true)

        let clean = tab.sessionStateForSave()
        XCTAssertTrue(clean.stored)
        XCTAssertNil(clean.data)
        XCTAssertEqual(tab.sessionState, data)
        XCTAssertNil(tab.sessionStateForSave().data)
    }

    func testLegacyInlineHistoryMovesToAFileAndLeavesRAM() throws {
        let id = UUID(), data = Data("legacy history".utf8)
        defer { SessionHistory.sweep(keeping: []) }
        let tab = Tab(id: id, url: URL(string: "https://example.com"), sessionState: data)

        let save = tab.sessionStateForSave()
        XCTAssertEqual(save.data, data)
        XCTAssertTrue(save.stored)
        try SessionHistory.write(data, for: id)
        tab.didPersistSessionState(save)

        let clean = tab.sessionStateForSave()
        XCTAssertTrue(clean.stored)
        XCTAssertNil(clean.data)
        XCTAssertEqual(tab.sessionState, data)
    }

    func testClosedTabLoadsItsExternalHistory() throws {
        let id = UUID(), data = Data("closed history".utf8)
        defer { SessionHistory.sweep(keeping: []) }
        try SessionHistory.write(data, for: id)
        let closed = ClosedTab(
            url: URL(string: "https://example.com")!, title: "Example", spaceID: UUID(),
            index: 0, sessionState: nil, historyStored: true, id: id, closedAt: Date()
        )
        XCTAssertEqual(closed.loadSessionState(), data)
    }
}
