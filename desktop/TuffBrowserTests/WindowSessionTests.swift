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

    func testReopenWindowOnceWithItsOwnSpaces() throws {
        let owner = BrowserState.makeWindow(from: .shared)
        let profile = Profile(name: "Work", icon: "person.fill")
        owner.profiles = [profile]
        owner.currentSpace.profileID = profile.id
        let closing = BrowserState.makeWindow(from: owner)
        let incognito = BrowserState.makeIncognito()
        defer { [owner, closing, incognito].forEach { $0.tearDownAll() } }
        let tab = Tab(url: URL(string: "about:blank"))
        let pin = Tab(url: URL(string: "https://example.com"))
        closing.currentSpace.tabs = [tab]
        closing.currentSpace.pinnedItems = [.tab(pin)]
        closing.currentSpace.selectedTabID = tab.id
        incognito.currentSpace.tabs = [Tab(url: URL(string: "https://private.example"))]
        owner.rememberWindow(incognito)
        XCTAssertTrue(owner.recentlyClosedWindows.isEmpty)
        owner.rememberWindow(closing)
        let id = try XCTUnwrap(owner.recentlyClosedWindows.first?.id)
        closing.tearDownAll()
        let (restored, _) = try XCTUnwrap(owner.reopenWindow(id))
        defer { restored.tearDownAll() }
        XCTAssertEqual(restored.selectedTab?.id, tab.id)
        XCTAssertEqual(restored.currentSpace.allPinned.first?.id, pin.id)
        XCTAssertEqual(restored.currentProfile.id, profile.id)
        XCTAssertNil(owner.reopenWindow(id))
        owner.rememberWindow(restored)
        owner.forgetClosedTabs(profileID: profile.id)
        XCTAssertTrue(owner.recentlyClosedWindows.isEmpty)
    }

    /// Deleting a profile keeps a closed window that also had another profile's tabs; its
    /// spaces move to the remaining profile, as open windows' do.
    func testDeletingProfileKeepsOtherProfilesClosedWindows() async throws {
        let owner = BrowserState.makeWindow(from: .shared)
        let home = Profile(name: "Home", icon: "house")
        let work = Profile(name: "Work", icon: "briefcase")
        owner.profiles = [home, work]
        owner.currentSpace.profileID = home.id
        let closing = BrowserState.makeWindow(from: owner)
        let mixed = BrowserState.makeWindow(from: owner)
        defer { [owner, closing, mixed].forEach { $0.tearDownAll() } }
        // Only the deleted profile's favourites: nothing is left to reopen.
        closing.currentSpace.profileID = work.id
        let favourite = Tab(url: URL(string: "https://work.example"))
        try XCTUnwrap(closing.profiles.first { $0.id == work.id }).favorites = [favourite]
        closing.currentSpace.selectedTabID = favourite.id
        owner.rememberWindow(closing)
        // One space each.
        mixed.currentSpace.profileID = home.id
        let homeTab = Tab(url: URL(string: "https://home.example"))
        mixed.currentSpace.tabs = [homeTab]
        mixed.currentSpace.selectedTabID = homeTab.id
        let workSpace = mixed.addSpace(select: false)
        workSpace.profileID = work.id
        let workTab = Tab(url: URL(string: "https://work.example/doc"))
        workSpace.tabs = [workTab]
        owner.rememberWindow(mixed)
        XCTAssertEqual(owner.recentlyClosedWindows.count, 2)

        let removed = await owner.delete(work)
        XCTAssertTrue(removed)
        XCTAssertEqual(owner.recentlyClosedWindows.count, 1)
        let id = try XCTUnwrap(owner.recentlyClosedWindows.first?.id)
        let (restored, _) = try XCTUnwrap(owner.reopenWindow(id))
        defer { restored.tearDownAll() }
        XCTAssertEqual(restored.selectedTab?.id, homeTab.id)
        let moved = try XCTUnwrap(restored.spaces.first { $0.id == workSpace.id })
        XCTAssertEqual(moved.tabs.map(\.id), [workTab.id])
        XCTAssertEqual(moved.profileID, home.id)
    }
}
