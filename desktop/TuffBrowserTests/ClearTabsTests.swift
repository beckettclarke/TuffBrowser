import XCTest
@testable import Tuff

final class ClearTabsTests: XCTestCase {
    func testClearKeepsSelectionAndRecordsPositionsAsTabsDisappear() {
        let state = BrowserState.makeIncognito()
        let space = state.currentSpace
        let tabs = (0..<5).map { i in
            Tab(url: URL(string: "https://example.com/\(i)"), title: String(i), sessionState: Data([1]))
        }
        let blank = Tab(url: nil, sessionState: Data([2]))
        for tab in tabs + [blank] { tab.browser = state }
        tabs[3].customTitle = "Reference"
        space.pinnedItems = [.tab(tabs[0])]
        space.tabs = [tabs[1], tabs[2], blank, tabs[3], tabs[4]]
        space.selectedTabID = tabs[2].id

        state.clearTabs(in: space)

        XCTAssertTrue(state.selectedTab === tabs[2])
        XCTAssertEqual(space.tabs.map(\.id), [tabs[2].id])
        XCTAssertEqual(space.pinned.map(\.id), [tabs[0].id])
        XCTAssertEqual(tabs[2].sessionState, Data([1]))
        XCTAssertNil(tabs[1].sessionState)
        XCTAssertNil(blank.sessionState)
        XCTAssertEqual(state.recentlyClosedForMenu(limit: 10).map(\.title), ["4", "Reference", "1"])
        let closed = state.recentlyClosedSessions(maxResults: 10).compactMap { $0["tab"] as? [String: Any] }
        XCTAssertEqual(closed.compactMap { $0["index"] as? Int }, [1, 1, 0])
    }

    func testClearRepairsSuccessorsFromOutsideTheSpace() {
        let state = BrowserState.makeIncognito()
        let space = state.currentSpace
        let tabs = (0..<4).map { _ in Tab(url: nil) }
        for tab in tabs { tab.browser = state }
        state.currentProfile.favorites = [tabs[0]]
        space.tabs = Array(tabs.dropFirst())
        space.selectedTabID = tabs[3].id
        for (tab, next) in zip(tabs, tabs.dropFirst()) { tab.successorTab = next }

        state.clearTabs(in: space)

        XCTAssertTrue(tabs[0].successorTab === tabs[3])
        XCTAssertTrue(state.selectedTab === tabs[3])
    }

    func testClearPreservesFolderAndDissolvesSplit() {
        let state = BrowserState.makeIncognito()
        let space = state.currentSpace
        let folder = Folder(name: "Work", isOpen: true)
        let tabs = (0..<3).map { _ in Tab(url: nil) }
        for tab in tabs { tab.browser = state }
        folder.tabs = [tabs[0], tabs[1]]
        space.tabItems = [.folder(folder), .tab(tabs[2])]
        space.selectedTabID = tabs[1].id
        space.split = SplitPair(leading: tabs[1].id, trailing: tabs[2].id)

        state.clearTabs(in: space)

        XCTAssertNil(space.split)
        XCTAssertEqual(space.tabItems.map(\.id), [folder.id])
        XCTAssertEqual(folder.tabs.map(\.id), [tabs[1].id])
    }
}
