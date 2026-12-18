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

    func testClosedTabPositionsFitTheDestinationAfterRestore() throws {
        var closed = ClosedTab(url: try XCTUnwrap(URL(string: "https://example.com")), title: "Example", spaceID: UUID())
        XCTAssertEqual(closed.insertionIndex(tabCount: 3, defaultPosition: .bottom), 3)
        XCTAssertEqual(closed.insertionIndex(tabCount: 3, defaultPosition: .top), 0)
        for (index, expected) in [(Int.min, 0), (-1, 0), (2, 2), (Int.max, 3)] {
            closed.index = index
            let saved = try JSONDecoder().decode(ClosedTab.self, from: JSONEncoder().encode(closed))
            XCTAssertEqual(saved.insertionIndex(tabCount: 3, defaultPosition: .bottom), expected)
            XCTAssertEqual(saved.insertionIndex(tabCount: 0, defaultPosition: .top), 0)
        }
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
