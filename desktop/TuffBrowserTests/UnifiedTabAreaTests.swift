import AppKit
import XCTest
@testable import Tuff

@MainActor
final class UnifiedTabAreaTests: XCTestCase {

    func testTabSettingsDecodingDefaultsAndUnifiedFlag() throws {
        let legacy = try JSONDecoder().decode(TabSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(legacy.unifiedTabArea)

        let enabled = try JSONDecoder().decode(TabSettings.self, from: Data(#"{"unifiedTabArea":true}"#.utf8))
        XCTAssertTrue(enabled.unifiedTabArea)
    }

    func testSettingsSearchFindsUnifiedTabArea() {
        for query in ["unified tab area", "disable pinned tabs", "pinned tabs", "chrome folders"] {
            let results = SettingsSearch.results(for: query)
            XCTAssertTrue(
                results.contains { $0.tab == .layout && $0.anchor == "Tab area" },
                "Expected SettingsSearch(\"\(query)\") to find Unified tab area"
            )
        }
    }

    func testToggleUnifiedTabAreaRoundTripsWithoutLosingPinnedItemsOrFavorites() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }

        AppSettings.shared.tabs.unifiedTabArea = false
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace

        let fav = Tab(url: URL(string: "https://mail.example"), title: "Mail", homeURL: URL(string: "https://mail.example"))
        let pinned = Tab(url: URL(string: "https://slack.example"), title: "Slack", homeURL: URL(string: "https://slack.example"))
        let folderTab = Tab(url: URL(string: "https://jira.example"), title: "Jira", homeURL: URL(string: "https://jira.example"))
        let regularA = Tab(url: URL(string: "https://github.example"), title: "GitHub")
        let regularB = Tab(url: URL(string: "https://docs.example"), title: "Docs")
        for tab in [fav, pinned, folderTab, regularA, regularB] { tab.browser = browser }

        let folder = Folder(name: "Work", isOpen: true, color: "blue")
        folder.tabs = [folderTab]
        browser.currentProfile.favorites = [fav]
        space.pinnedItems = [.tab(pinned), .folder(folder)]
        space.tabs = [regularA, regularB]

        // Turn unified mode on: favourites stay put, pinned section folds into tabItems.
        AppSettings.shared.tabs.unifiedTabArea = true
        XCTAssertEqual(browser.favorites.map(\.id), [fav.id])
        XCTAssertTrue(space.pinnedItems.isEmpty)
        XCTAssertEqual(space.tabItems.map(\.id), [pinned.id, folder.id, regularA.id, regularB.id])
        XCTAssertEqual(browser.section(of: fav), .favorites)
        XCTAssertEqual(browser.section(of: pinned), .tabs)
        XCTAssertEqual(browser.section(of: folderTab), .tabs)
        XCTAssertEqual(browser.section(of: regularA), .tabs)

        // Toggle back off: previously pinned tabs and folders return to pinnedItems cleanly.
        AppSettings.shared.tabs.unifiedTabArea = false
        XCTAssertEqual(browser.favorites.map(\.id), [fav.id])
        XCTAssertEqual(space.pinnedItems.map(\.id), [pinned.id, folder.id])
        XCTAssertEqual(space.tabItems.map(\.id), [regularA.id, regularB.id])
        XCTAssertEqual(browser.section(of: pinned), .pinned)
        XCTAssertEqual(browser.section(of: folderTab), .pinned)
        XCTAssertEqual(browser.section(of: regularA), .tabs)
    }

    func testIdleCleanupLeavesUnifiedPinsAlone() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = true
        AppSettings.shared.tabs.closeIdleAfterHours = 24
        let browser = BrowserState.makeIncognito()
        defer { browser.tearDownAll() }
        let url = URL(string: "https://mail.example/")
        let pin = Tab(url: url, homeURL: url), regular = Tab(url: url)
        for tab in [pin, regular] {
            tab.browser = browser
            tab.lastActive = .distantPast
        }
        browser.currentSpace.tabs = [pin, regular]
        browser.sleepIdleTabs()
        XCTAssertEqual(browser.currentSpace.tabs.map(\.id), [pin.id])
    }

    func testReopeningAPinClosedInUnifiedModeKeepsItsHomePage() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = true
        let browser = BrowserState.makeIncognito()
        defer { browser.tearDownAll() }
        let home = URL(string: "https://mail.example/")
        let tab = Tab(url: URL(string: "https://mail.example/inbox"), homeURL: home)
        tab.browser = browser
        browser.currentSpace.tabs = [tab]
        browser.close(tab, force: true)

        AppSettings.shared.tabs.unifiedTabArea = false
        browser.reopenClosedTab()
        XCTAssertEqual(browser.currentSpace.allPinned.first?.homeURL, home)
        XCTAssertEqual(browser.currentSpace.allPinned.first?.url, tab.url)
    }

    func testUnifiedModeInterleavesFoldersAndTabsAndReordersFreely() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }

        AppSettings.shared.tabs.unifiedTabArea = true
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace

        let t1 = Tab(url: URL(string: "https://one.example"), title: "One")
        let t2 = Tab(url: URL(string: "https://two.example"), title: "Two")
        let t3 = Tab(url: URL(string: "https://three.example"), title: "Three")
        for t in [t1, t2, t3] { t.browser = browser }
        space.tabs = [t1, t2, t3]

        // Creating a folder from the middle tab keeps it in place between t1 and t3.
        let folder = browser.addFolder(in: space, with: t2, interactive: false)
        XCTAssertTrue(space.pinnedItems.isEmpty)
        XCTAssertTrue(space.isTabFolder(folder))
        XCTAssertEqual(space.tabItems.map(\.id), [t1.id, folder.id, t3.id])
        XCTAssertEqual(folder.tabs.map(\.id), [t2.id])
        XCTAssertEqual(browser.section(of: t2), .tabs)

        // Reorder folder past t3, then back before t1.
        browser.move(folder, by: 1)
        XCTAssertEqual(space.tabItems.map(\.id), [t1.id, t3.id, folder.id])

        browser.move(folder, to: 0)
        XCTAssertEqual(space.tabItems.map(\.id), [folder.id, t1.id, t3.id])

        // Opening a tab beside a grouped tab inserts it right after that tab inside the same folder.
        let child = browser.newTab(url: URL(string: "https://child.example"), select: false, in: space, after: t2)
        XCTAssertEqual(folder.tabs.map(\.id), [t2.id, child.id])
        XCTAssertEqual(space.tabItems.map(\.id), [folder.id, t1.id, t3.id])

        // Collapsing the folder hides its non-selected tabs from orderedTabs.
        space.selectedTabID = t1.id
        folder.isOpen = false
        XCTAssertEqual(browser.orderedTabs(in: space).map(\.id), [t1.id, t3.id])
        space.selectedTabID = child.id
        XCTAssertEqual(browser.orderedTabs(in: space).map(\.id), [child.id, t1.id, t3.id])

        // Ungrouping (delete folder) leaves its tabs in place inside tabItems.
        browser.delete(folder)
        XCTAssertEqual(space.tabItems.map(\.id), [t2.id, child.id, t1.id, t3.id])
        XCTAssertTrue(space.folders.isEmpty)
    }

    func testClosingAndReopeningTabInUnifiedFolderRestoresToSameFolder() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }

        AppSettings.shared.tabs.unifiedTabArea = true
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace

        let a = Tab(url: URL(string: "https://a.example/"), title: "A")
        let b = Tab(url: URL(string: "https://b.example/"), title: "B")
        let c = Tab(url: URL(string: "https://c.example/"), title: "C")
        for t in [a, b, c] { t.browser = browser }
        let folder = Folder(name: "Research", isOpen: true)
        folder.tabs = [a, b]
        space.tabItems = [.folder(folder), .tab(c)]
        space.selectedTabID = a.id

        // Closing a tab inside a unified folder actually closes it (doesn't merely unload it).
        browser.rename(a, to: "Reference")
        browser.close(a, force: true, recordClosed: true)
        XCTAssertEqual(folder.tabs.map(\.id), [b.id])
        XCTAssertTrue(browser.hasClosedTabs)
        XCTAssertEqual(browser.recentlyClosedForMenu(limit: 1).first?.title, "Reference")

        // Reopening restores it back into the same folder at its original slot.
        browser.reopenClosedTab()
        XCTAssertEqual(folder.tabs.count, 2)
        XCTAssertEqual(folder.tabs[0].url?.absoluteString, "https://a.example/")
        XCTAssertEqual(folder.tabs[0].customTitle, "Reference")
        XCTAssertEqual(folder.tabs[1].id, b.id)

        // Closing all tabs in the folder removes both its tabs and the folder itself.
        browser.closeTabs(in: folder)
        XCTAssertEqual(space.tabItems.map(\.id), [c.id])
        XCTAssertTrue(space.folders.isEmpty)
    }

    func testSidebarMenuOmitsPinInUnifiedModeAndAllowsFolderOperations() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }

        AppSettings.shared.tabs.unifiedTabArea = true
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace

        let tab = Tab(url: URL(string: "https://example.com"), title: "Example")
        tab.browser = browser
        space.tabs = [tab]

        let titles = SidebarMenus.tab(tab, section: .tabs, state: browser).map(\.title)
        XCTAssertFalse(titles.contains("Pin Tab"))
        XCTAssertTrue(titles.contains("Add to Favourites"))
        XCTAssertTrue(titles.contains("Add to Folder"))
        XCTAssertTrue(titles.contains("Close Tab"))

        // Moving to .pinned while unified is coerced to .tabs so pinnedItems stays empty.
        browser.move(tab, to: .pinned, in: space)
        XCTAssertTrue(space.pinnedItems.isEmpty)
        XCTAssertEqual(browser.section(of: tab), .tabs)
    }

    func testBackupFilterScrubsUnifiedTabItemsWhenExcludingTabs() throws {
        let json = Data(#"""
        {
          "spaces": [{
            "id": "00000000-0000-0000-0000-000000000001",
            "name": "Home",
            "icon": "bookmark.fill",
            "colorHex": "#111827",
            "pinned": [],
            "tabs": [{"id": "00000000-0000-0000-0000-000000000002", "url": "https://secret.example", "title": "Secret"}],
            "tabItems": [{"folder": {"id": "00000000-0000-0000-0000-000000000003", "name": "Group", "open": true, "tabs": [{"id": "00000000-0000-0000-0000-000000000002", "url": "https://secret.example", "title": "Secret"}]}}]
          }],
          "currentSpace": 0,
          "sidebarVisible": true
        }
        """#.utf8)

        let filtered = try BackupSession.filtered(json, keepTabs: false)
        let text = String(decoding: filtered, as: UTF8.self)
        XCTAssertFalse(text.contains("secret.example"))
        XCTAssertFalse(text.contains("tabItems"))
    }

    func testSyncSeesTheSamePinsWhicheverLayoutIsOn() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }

        AppSettings.shared.tabs.unifiedTabArea = false
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let pinned = Tab(url: URL(string: "https://slack.example/room"), title: "Slack", homeURL: URL(string: "https://slack.example"))
        let folderTab = Tab(url: URL(string: "https://jira.example"), title: "Jira", homeURL: URL(string: "https://jira.example"))
        let regular = Tab(url: URL(string: "https://github.example"), title: "GitHub")
        for tab in [pinned, folderTab, regular] { tab.browser = browser }
        let folder = Folder(name: "Work", isOpen: true)
        folder.tabs = [folderTab]
        space.pinnedItems = [.tab(pinned), .folder(folder)]
        space.tabs = [regular]

        func wire() -> (pinned: [UUID], tabs: [UUID]) {
            let s = browser.sidebarSnapshot().spaces[0]
            let pins = s.pinned.map { item -> UUID in
                switch item {
                case .tab(let tab): tab.id
                case .folder(let folder): folder.id
                }
            }
            return (pins, s.tabs.map(\.id))
        }
        let separate = wire()
        XCTAssertEqual(separate.pinned, [pinned.id, folder.id])
        XCTAssertEqual(separate.tabs, [regular.id])

        AppSettings.shared.tabs.unifiedTabArea = true
        let unified = wire()
        XCTAssertEqual(unified.pinned, separate.pinned)
        XCTAssertEqual(unified.tabs, separate.tabs)

        // A sync that comes back with the same sidebar changes nothing and duplicates nothing.
        let plan = browser.sidebarSnapshot()
        browser.applySidebar(plan, includeTabs: false, icons: [:])
        XCTAssertEqual(space.tabItems.map(\.id), [pinned.id, folder.id, regular.id])
        XCTAssertTrue(space.pinnedItems.isEmpty)
        browser.applySidebar(plan, includeTabs: true, icons: [:])
        XCTAssertEqual(space.tabItems.map(\.id), [pinned.id, folder.id, regular.id])
        XCTAssertEqual(pinned.homeURL, URL(string: "https://slack.example"))
    }

    func testPinsAndFoldersInTheUnifiedAreaSurviveWithoutReopeningTabs() throws {
        let savedTabs = AppSettings.shared.tabs, savedGeneral = AppSettings.shared.general
        defer {
            AppSettings.shared.tabs = savedTabs
            AppSettings.shared.general = savedGeneral
        }
        AppSettings.shared.tabs.unifiedTabArea = true
        AppSettings.shared.general.restoreSession = false
        let json = Data(#"""
        {
          "spaces": [{
            "id": "00000000-0000-0000-0000-000000000001", "name": "Home", "icon": "bookmark.fill", "colorHex": "#111827",
            "pinned": [], "pinnedItems": [], "tabs": [],
            "tabItems": [
              {"tab": {"id": "00000000-0000-0000-0000-000000000002", "url": "https://slack.example/room", "title": "Slack", "homeURL": "https://slack.example"}},
              {"folder": {"id": "00000000-0000-0000-0000-000000000003", "name": "Work", "open": true, "tabs": [
                {"id": "00000000-0000-0000-0000-000000000004", "url": "https://jira.example", "title": "Jira"}]}},
              {"tab": {"id": "00000000-0000-0000-0000-000000000005", "url": "https://github.example", "title": "GitHub"}}
            ]
          }],
          "currentSpace": 0,
          "sidebarVisible": true
        }
        """#.utf8)
        let snapshot = try JSONDecoder().decode(BrowserState.SessionSnapshot.self, from: json)
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        window.restoreWindow(snapshot)

        let space = try XCTUnwrap(window.spaces.first)
        XCTAssertEqual(space.tabItems.map(\.id.uuidString), ["00000000-0000-0000-0000-000000000002", "00000000-0000-0000-0000-000000000003"])
        XCTAssertEqual(space.tabItems.first?.tab?.url, URL(string: "https://slack.example"), "a pinned tab starts again on its pinned page")
        XCTAssertEqual(space.tabFolders.first?.tabs.count, 1)
    }
}
