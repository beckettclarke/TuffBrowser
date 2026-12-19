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

    /// Recovery Mode reads last launch's copy of the session: clearing a profile's history takes
    /// that profile's closed tabs, archived tabs and closed windows out of it too.
    func testClearingHistoryScrubsTheRecoveryCopyOfTheSession() throws {
        let personal = UUID(), work = UUID(), personalSpace = UUID(), workSpace = UUID()
        func space(_ id: UUID, _ profile: UUID, _ url: String) -> String {
            #"{"id":"\#(id)","name":"S","icon":"star","colorHex":"red","profile":"\#(profile)","pinned":[],"tabs":[{"id":"\#(UUID())","url":"\#(url)","title":"T"}]}"#
        }
        func closed(_ url: String, _ space: UUID, _ profile: UUID?) -> String {
            let owner = profile.map { #","profileID":"\#($0)""# } ?? ""
            return #"{"url":"\#(url)","title":"T","spaceID":"\#(space)"\#(owner)}"#
        }
        let window = #"{"spaces":[\#(space(UUID(), personal, "https://closed-window.example"))],"currentSpace":0,"sidebarVisible":true}"#
        let json = #"""
        {"spaces":[\#(space(personalSpace, personal, "https://open.example")),\#(space(workSpace, work, "https://work.example"))],
         "currentSpace":0,"sidebarVisible":true,
         "closedTabs":[\#(closed("https://cleared.example", personalSpace, personal)),\#(closed("https://legacy.example", personalSpace, nil)),\#(closed("https://kept.example", workSpace, work))],
         "archivedTabs":[{"id":"\#(UUID())","url":"https://archived.example","title":"A","spaceID":"\#(personalSpace)","archivedAt":0,"profileID":"\#(personal)"}],
         "closedWindows":[\#(window)]}
        """#
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("session-copy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(json.utf8).write(to: file)

        BrowserState.forgetClosedTabs(inSessionCopy: file, profileID: personal)
        let scrubbed = try JSONDecoder().decode(BrowserState.SessionSnapshot.self, from: Data(contentsOf: file))
        XCTAssertEqual(scrubbed.closedTabs?.map(\.url.host), ["kept.example"])
        XCTAssertEqual(scrubbed.archivedTabs?.count, 0)
        XCTAssertEqual(scrubbed.closedWindows?.count, 0)
        XCTAssertEqual(scrubbed.spaces.count, 2, "open spaces and tabs stay")

        BrowserState.forgetClosedTabs(inSessionCopy: file, profileID: nil)
        let cleared = try JSONDecoder().decode(BrowserState.SessionSnapshot.self, from: Data(contentsOf: file))
        XCTAssertEqual(cleared.closedTabs?.count, 0)

        try Data("{damaged".utf8).write(to: file)
        BrowserState.forgetClosedTabs(inSessionCopy: file, profileID: personal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "a copy that can't be checked goes")
    }
}
