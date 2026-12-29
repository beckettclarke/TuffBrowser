import XCTest
@testable import Tuff

@MainActor
final class WindowSessionTests: XCTestCase {
    func testFocusingPeekKeepsThePageBehindItSelected() {
        let browser = BrowserState.makeIncognito()
        defer { browser.tearDownAll() }
        let page = Tab(url: nil), peek = Tab(url: nil)
        browser.currentSpace.tabs = [page]
        browser.currentSpace.selectedTabID = page.id
        browser.peekTab = peek
        XCTAssertTrue(browser.isOnScreen(peek))
        browser.select(peek)
        XCTAssertTrue(browser.selectedTab === page)
        browser.peekTab = nil
        XCTAssertFalse(browser.isOnScreen(peek))
    }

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

        let page = source.newTab(url: nil)
        let dropped = destination.newTab(url: nil, select: false)
        destination.beginSidebarDrag(tab: dropped)
        XCTAssertTrue(source.receiveTabDrop(to: .tabs, in: source.currentSpace, paneIndex: 0))
        endSidebarDrag(source)
        XCTAssertEqual(source.visibleSplit?.tabs, [dropped.id, page.id])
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

    /// Clearing one profile's history takes its spaces out of a closed window and keeps the
    /// rest; a window that only had that profile's spaces goes.
    func testClearingProfileHistoryKeepsOtherProfilesClosedTabs() throws {
        let owner = BrowserState.makeWindow(from: .shared)
        let personal = Profile(name: "Personal", icon: "person.fill")
        let work = Profile(name: "Work", icon: "briefcase")
        owner.profiles = [personal, work]
        owner.currentSpace.profileID = personal.id
        let personalOnly = BrowserState.makeWindow(from: owner)
        let mixed = BrowserState.makeWindow(from: owner)
        defer { [owner, personalOnly, mixed].forEach { $0.tearDownAll() } }
        personalOnly.currentSpace.profileID = personal.id
        personalOnly.currentSpace.tabs = [Tab(url: URL(string: "https://personal.example"))]
        owner.rememberWindow(personalOnly)
        // The Personal space is the one showing when the window closes.
        mixed.currentSpace.profileID = personal.id
        let personalTab = Tab(url: URL(string: "https://personal.example/mail"))
        mixed.currentSpace.tabs = [personalTab]
        mixed.currentSpace.selectedTabID = personalTab.id
        let workSpace = mixed.addSpace(select: false)
        workSpace.profileID = work.id
        let workTab = Tab(url: URL(string: "https://work.example/doc"))
        workSpace.tabs = [workTab]
        workSpace.selectedTabID = workTab.id
        owner.rememberWindow(mixed)
        XCTAssertEqual(owner.recentlyClosedWindows.count, 2)

        owner.forgetClosedTabs(profileID: personal.id)
        XCTAssertEqual(owner.recentlyClosedWindows.count, 1)
        let id = try XCTUnwrap(owner.recentlyClosedWindows.first?.id)
        let (restored, _) = try XCTUnwrap(owner.reopenWindow(id))
        defer { restored.tearDownAll() }
        XCTAssertEqual(restored.spaces.map(\.id), [workSpace.id])
        XCTAssertEqual(restored.allTabs.map(\.id), [workTab.id])
        XCTAssertEqual(restored.selectedTab?.id, workTab.id)
        XCTAssertEqual(restored.currentProfile.id, work.id)
    }

    func testClearHistoryReplacesThePreviousLaunchSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("session.json")
        let fallback = root.appendingPathComponent("session.backup.json")
        let personal = UUID(), work = UUID(), home = UUID(), office = UUID()
        func space(_ id: UUID, _ profile: UUID, _ host: String) -> String {
            #"{"id":"\#(id)","name":"S","icon":"star","colorHex":"red","profile":"\#(profile)","pinned":[],"tabs":[{"id":"\#(UUID())","url":"https://\#(host).example","title":"T"}]}"#
        }
        func snapshot(_ host: String) throws -> BrowserState.SessionSnapshot {
            let json = #"{"spaces":[\#(space(home, personal, host)),\#(space(office, work, "work"))],"currentSpace":0,"sidebarVisible":true}"#
            return try JSONDecoder().decode(BrowserState.SessionSnapshot.self, from: Data(json.utf8))
        }
        let previous = try snapshot("since-closed")
        let current = try snapshot("still-open")
        try BrowserState.writeSession(previous, to: file, recovery: fallback)
        try BrowserState.writeSession(current, to: file, recovery: nil)
        XCTAssertTrue(String(decoding: try Data(contentsOf: fallback), as: UTF8.self).contains("since-closed"))

        try BrowserState.writeSession(current, to: file, recovery: fallback)
        let data = try Data(contentsOf: fallback)
        XCTAssertEqual(data, try Data(contentsOf: file))
        let recovered = try JSONDecoder().decode(BrowserState.SessionSnapshot.self, from: data)
        XCTAssertEqual(recovered.spaces.flatMap(\.tabs).compactMap { $0.url?.host }, ["still-open.example", "work.example"])
    }
}
