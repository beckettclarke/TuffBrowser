import XCTest
@testable import Tuff

@MainActor
final class WindowSessionTests: XCTestCase {
    func testDragAcrossWindows() {
        let source = BrowserState.makeWindow(from: .shared)
        let destination = BrowserState.makeWindow(from: source)
        let incognito = BrowserState.makeIncognito()
        defer { [source, destination, incognito].forEach { $0.tearDownAll() } }
        let tab = Tab(url: URL(string: "https://example.org"))
        tab.browser = source
        source.currentSpace.tabs = [tab]
        source.currentSpace.selectedTabID = tab.id
        source.beginSidebarDrag(tab: tab)
        XCTAssertNil(incognito.draggingTab)
        XCTAssertTrue(destination.incomingTab === tab)
        endSidebarDrag(source)
        XCTAssertNil(destination.draggingTab)
        XCTAssertTrue(source.selectedTab === tab)

        source.beginSidebarDrag(tab: tab)
        XCTAssertTrue(destination.receiveTabDrop(to: .pinned, in: destination.currentSpace, selectOnDrop: false))
        endSidebarDrag(destination)
        XCTAssertNil(source.draggingTab)
        XCTAssertNil(source.currentSpace.selectedTabID)
        XCTAssertTrue(source.allTabs.isEmpty)
        XCTAssertFalse(source.hasClosedTabs)
        XCTAssertTrue(destination.currentSpace.allPinned.first === tab)
        XCTAssertTrue(tab.browser === destination)
    }
}
