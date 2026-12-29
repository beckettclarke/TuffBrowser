import XCTest
@testable import Tuff

@MainActor
final class SessionHistoryTests: XCTestCase {
    private func restored(_ ids: UUID...) -> Browser {
        let browser = Browser(hasOwnTabs: false)
        let records = ids.map {
            SessionFile.TabRecord(id: $0, url: URL(string: "https://example.org/\($0)"), title: "Saved", lastActive: Date())
        }
        browser.restore(from: SessionFile(tabs: records, selected: ids.last))
        return browser
    }

    func testRestoreWaitsForHistoryAndDuplicateTakesItsOwnCopy() throws {
        let id = UUID(), data = Data([1, 2, 3])
        let browser = restored(id)
        let tab = try XCTUnwrap(browser.selectedTab)
        // No file at restore time. Duplicating the tab needs it for the first time.
        try SessionHistory.write(data, for: id)
        defer { try? FileManager.default.removeItem(at: SessionHistory.file(for: id)) }
        let copy = browser.duplicate(tab, showing: false)
        try SessionHistory.write(Data([4]), for: id)
        XCTAssertEqual(copy.interactionState, data)
        XCTAssertFalse(tab.isLoaded)
        XCTAssertFalse(copy.isLoaded)
    }

    func testMissingHistoryLeavesTheAddressToLoad() throws {
        let id = UUID()
        let browser = restored(id)
        let tab = try XCTUnwrap(browser.selectedTab)
        XCTAssertNil(tab.interactionState)
        XCTAssertEqual(tab.url, URL(string: "https://example.org/\(id)"))
        XCTAssertFalse(tab.isLoaded)
    }

    func testSweepKeepsUnopenedHistoryAndUndoButDropsReplacedPages() throws {
        let closed = UUID(), moved = UUID(), kept = UUID()
        let browser = restored(closed, moved, kept)
        let data = Data([5, 6])
        defer {
            for id in [closed, moved, kept] { try? FileManager.default.removeItem(at: SessionHistory.file(for: id)) }
        }
        let movedTab = browser.allTabs[1]
        try SessionHistory.write(data, for: moved)
        try SessionHistory.write(data, for: kept)
        movedTab.move(to: URL(string: "https://example.net")!, title: "New")
        browser.close(browser.allTabs[0])
        // Even closing doesn't need the file yet. Undo must outlive the next sweep.
        try SessionHistory.write(data, for: closed)
        browser.saveSession(withHistories: true)
        XCTAssertNil(SessionHistory.read(closed))
        XCTAssertNil(SessionHistory.read(moved))
        XCTAssertNil(movedTab.interactionState)
        XCTAssertEqual(SessionHistory.read(kept), data)
        browser.reopenClosedTab()
        XCTAssertEqual(browser.selectedTab?.interactionState, data)
    }
}
