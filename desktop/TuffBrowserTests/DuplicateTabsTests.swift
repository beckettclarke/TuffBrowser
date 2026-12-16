import XCTest
@testable import Tuff

/// Tabs → Close Duplicate Tabs (`BrowserState.duplicateTabsToClose` / `closeDuplicateTabs`).
final class DuplicateTabsTests: XCTestCase {

    func testDuplicateKey() {
        func key(_ s: String) -> String { BrowserState.duplicateKey(URL(string: s)!) }
        XCTAssertEqual(key("https://Example.com"), key("https://example.com/"))
        XCTAssertEqual(key("https://example.com/a#section-2"), key("https://example.com/a"))
        XCTAssertNotEqual(key("https://example.com/a?x=1"), key("https://example.com/a?x=2"))
        XCTAssertNotEqual(key("https://mail.example.com/#/inbox"), key("https://mail.example.com/#/sent"))
        XCTAssertNotEqual(key("https://example.com/#!/one"), key("https://example.com/#!/two"))
        XCTAssertNotEqual(key("https://example.com/Path"), key("https://example.com/path"))
        XCTAssertNotEqual(key("http://example.com/"), key("https://example.com/"))
    }

    func testClosesDuplicatesKeepingSelectedPinnedAndPlaying() {
        let state = BrowserState.makeIncognito()
        let space = state.spaces[0]
        func tab(_ url: String, ago: TimeInterval) -> Tab {
            let tab = Tab(url: URL(string: url)!)
            tab.browser = state
            tab.lastActive = Date().addingTimeInterval(-ago)
            return tab
        }
        let pinned = Tab(url: URL(string: "https://pinned.example/")!, homeURL: URL(string: "https://pinned.example/")!)
        pinned.browser = state
        pinned.lastActive = Date().addingTimeInterval(-1000)
        let selected = tab("https://a.example/page", ago: 100)
        let aOld = tab("https://a.example/page#top", ago: 500)
        let bRecent = tab("https://b.example/", ago: 10)
        let bOld = tab("https://b.example", ago: 300)
        let bPlaying = tab("https://b.example/", ago: 400)
        bPlaying.isPlayingAudio = true
        let pinnedCopy = tab("https://pinned.example/", ago: 1)
        let routeOne = tab("https://app.example/#/one", ago: 20)
        let routeTwo = tab("https://app.example/#/two", ago: 30)
        space.pinnedItems = [.tab(pinned)]
        space.tabs = [selected, aOld, bRecent, bOld, bPlaying, pinnedCopy, routeOne, routeTwo]
        space.selectedTabID = selected.id
        state.currentSpaceIndex = 0

        let closing = state.duplicateTabsToClose()
        XCTAssertEqual(Set(closing.map(\.id)), Set([aOld.id, bOld.id]),
                       "the selected tab and the one used last stay, as do pinned tabs, tabs playing sound and different routes")

        state.closeDuplicateTabs()
        let closed = expectation(description: "closed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { closed.fulfill() }
        wait(for: [closed], timeout: 3)
        XCTAssertFalse(space.tabs.contains { $0 === aOld || $0 === bOld })
        XCTAssertTrue(space.tabs.contains { $0 === selected } && space.tabs.contains { $0 === bPlaying })
        XCTAssertTrue(state.duplicateTabsToClose().isEmpty)
    }
}
