import AppKit
import XCTest
@testable import Tuff

@MainActor
final class NestedFolderTests: XCTestCase {

    func testCreateAndNestSubfoldersAndPreventCycles() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = false

        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let t1 = Tab(url: URL(string: "https://one.example"), title: "One")
        let t2 = Tab(url: URL(string: "https://two.example"), title: "Two")
        let t3 = Tab(url: URL(string: "https://three.example"), title: "Three")
        for t in [t1, t2, t3] { t.browser = browser }

        let outer = browser.addFolder(in: space, with: t1, interactive: false)
        browser.rename(outer, to: "Work")
        let inner = browser.addFolder(in: space, into: outer, with: t2, interactive: false)
        browser.rename(inner, to: "Q4")
        let leaf = browser.addFolder(in: space, into: inner, with: t3, interactive: false)
        browser.rename(leaf, to: "Specs")

        XCTAssertEqual(space.pinnedItems.map(\.id), [outer.id])
        XCTAssertEqual(outer.items.map(\.id), [t1.id, inner.id])
        XCTAssertEqual(inner.items.map(\.id), [t2.id, leaf.id])
        XCTAssertEqual(leaf.items.map(\.id), [t3.id])

        XCTAssertEqual(space.folders.map(\.id), [outer.id, inner.id, leaf.id])
        XCTAssertEqual(space.allPinned.map(\.id), [t1.id, t2.id, t3.id])
        XCTAssertTrue(space.folder(containing: t3) === leaf)
        XCTAssertTrue(space.parentFolder(of: leaf) === inner)
        XCTAssertTrue(space.parentFolder(of: inner) === outer)
        XCTAssertNil(space.parentFolder(of: outer))
        XCTAssertEqual(space.ancestorFolders(of: t3).map(\.id), [outer.id, inner.id, leaf.id])
        XCTAssertEqual(space.folderPathLabel(for: leaf), "Work › Q4 › Specs")

        // Cycle prevention: moving outer into itself, inner, or leaf must be ignored.
        browser.move(outer, into: outer, in: space)
        browser.move(outer, into: inner, in: space)
        browser.move(outer, into: leaf, in: space)
        XCTAssertNil(space.parentFolder(of: outer))
        XCTAssertTrue(space.parentFolder(of: inner) === outer)
        XCTAssertTrue(space.parentFolder(of: leaf) === inner)

        // AllTabs and index(of:) stay in exact sync across nested folders.
        let all = browser.allTabs
        XCTAssertEqual(all.map(\.id), [t1.id, t2.id, t3.id])
        for (idx, tab) in all.enumerated() {
            XCTAssertEqual(browser.index(of: tab), idx)
        }
    }

    func testMoveDeleteAndReorderNestedFolders() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = false

        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let t1 = Tab(url: URL(string: "https://one.example"), title: "One")
        let t2 = Tab(url: URL(string: "https://two.example"), title: "Two")
        let t3 = Tab(url: URL(string: "https://three.example"), title: "Three")
        for t in [t1, t2, t3] { t.browser = browser }

        let a = browser.addFolder(in: space, with: t1, interactive: false)
        let b = browser.addFolder(in: space, into: a, with: t2, interactive: false)
        let c = browser.addFolder(in: space, into: b, with: t3, interactive: false)

        // Reorder b before t1 inside a.
        browser.move(b, by: -1)
        XCTAssertEqual(a.items.map(\.id), [b.id, t1.id])

        // Deleting middle folder b preserves its tab and subfolder in place inside a.
        browser.delete(b)
        XCTAssertEqual(a.items.map(\.id), [t2.id, c.id, t1.id])
        XCTAssertTrue(space.parentFolder(of: c) === a)
        XCTAssertEqual(space.allPinned.map(\.id), [t2.id, t3.id, t1.id])

        // Moving c out to top-level.
        browser.move(c, into: nil, in: space, section: .pinned, at: 0)
        XCTAssertNil(space.parentFolder(of: c))
        XCTAssertEqual(space.pinnedItems.map(\.id), [c.id, a.id])
        XCTAssertEqual(a.items.map(\.id), [t2.id, t1.id])
    }

    func testOrderedTabsRespectsCollapsedAncestors() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = false

        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let t1 = Tab(url: URL(string: "https://one.example"), title: "One")
        let t2 = Tab(url: URL(string: "https://two.example"), title: "Two")
        let t3 = Tab(url: URL(string: "https://three.example"), title: "Three")
        for t in [t1, t2, t3] { t.browser = browser }

        let outer = browser.addFolder(in: space, with: t1, interactive: false)
        let inner = browser.addFolder(in: space, into: outer, with: [t2, t3], interactive: false)

        space.selectedTabID = t2.id
        XCTAssertEqual(browser.orderedTabs(in: space).map(\.id), [t1.id, t2.id, t3.id])

        // Collapsing inner keeps t2 (selected) and t1 (in open outer), hides t3.
        inner.isOpen = false
        XCTAssertEqual(browser.orderedTabs(in: space).map(\.id), [t1.id, t2.id])

        // Collapsing outer while inner is open still hides t1 and t3, keeping only selected t2.
        inner.isOpen = true
        outer.isOpen = false
        XCTAssertEqual(browser.orderedTabs(in: space).map(\.id), [t2.id])
    }

    func testUnifiedNestedFoldersCloseReopenAndRoundTrip() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = true

        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let t1 = Tab(url: URL(string: "https://a.example/"), title: "A")
        let t2 = Tab(url: URL(string: "https://b.example/"), title: "B")
        let t3 = Tab(url: URL(string: "https://c.example/"), title: "C")
        for t in [t1, t2, t3] { t.browser = browser }

        let outer = browser.addFolder(in: space, with: t1, interactive: false)
        let inner = browser.addFolder(in: space, into: outer, with: [t2, t3], interactive: false)
        space.selectedTabID = t2.id

        // Closing a tab inside a nested unified folder records it and reopens into the same subfolder.
        browser.close(t2, force: true, recordClosed: true)
        XCTAssertEqual(inner.tabs.map(\.id), [t3.id])
        browser.reopenClosedTab()
        XCTAssertEqual(inner.tabs.count, 2)
        XCTAssertEqual(inner.tabs[0].url?.absoluteString, "https://b.example/")

        // Turning unified mode off moves the nested tree to pinned and gives nested tabs homeURLs.
        AppSettings.shared.tabs.unifiedTabArea = false
        XCTAssertEqual(space.pinnedItems.map(\.id), [outer.id])
        XCTAssertTrue(space.tabItems.isEmpty)
        XCTAssertTrue(space.isPinnedFolder(inner))
        XCTAssertTrue(outer.allTabs.allSatisfy { $0.homeURL != nil })

        // Turning unified mode back on folds the nested tree back into tabItems.
        AppSettings.shared.tabs.unifiedTabArea = true
        XCTAssertTrue(space.pinnedItems.isEmpty)
        XCTAssertEqual(space.tabItems.map(\.id), [outer.id])
        XCTAssertTrue(space.isTabFolder(inner))

        // Closing all tabs in outer closes nested tabs and removes outer (and inner).
        browser.closeTabs(in: outer)
        XCTAssertTrue(space.tabItems.isEmpty)
        XCTAssertTrue(space.folders.isEmpty)
    }

    func testMoveNestedFolderToAnotherSpace() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = false

        let browser = BrowserState.makeIncognito()
        let spaceA = browser.currentSpace
        let spaceB = Space(name: "Second", icon: "star.fill", colorHex: "#111827", profileID: spaceA.profileID)
        browser.spaces.append(spaceB)

        let t1 = Tab(url: URL(string: "https://one.example"), title: "One")
        let t2 = Tab(url: URL(string: "https://two.example"), title: "Two")
        for t in [t1, t2] { t.browser = browser }

        let outer = browser.addFolder(in: spaceA, with: t1, interactive: false)
        let inner = browser.addFolder(in: spaceA, into: outer, with: t2, interactive: false)
        spaceA.selectedTabID = t2.id

        browser.move(outer, toSpace: spaceB)
        XCTAssertTrue(spaceA.folders.isEmpty)
        XCTAssertEqual(spaceB.pinnedItems.map(\.id), [outer.id])
        XCTAssertEqual(spaceB.folders.map(\.id), [outer.id, inner.id])
        XCTAssertTrue(spaceB.containsPinned(t2))
        XCTAssertNil(spaceA.selectedTabID)
    }

    func testSessionSnapshotRoundTripsNestedFolders() throws {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = false

        let json = Data(#"""
        {
          "spaces": [{
            "id": "00000000-0000-0000-0000-000000000001",
            "name": "Home",
            "icon": "bookmark.fill",
            "colorHex": "#111827",
            "pinned": [],
            "pinnedItems": [{
              "folder": {
                "id": "00000000-0000-0000-0000-000000000010",
                "name": "Outer",
                "open": true,
                "color": "blue",
                "tabs": [],
                "items": [
                  {"tab": {"id": "00000000-0000-0000-0000-000000000011", "url": "https://outer.example", "title": "Outer Tab", "homeURL": "https://outer.example"}},
                  {"folder": {
                    "id": "00000000-0000-0000-0000-000000000020",
                    "name": "Inner",
                    "open": false,
                    "color": "green",
                    "tabs": [],
                    "items": [
                      {"tab": {"id": "00000000-0000-0000-0000-000000000021", "url": "https://inner.example", "title": "Inner Tab", "homeURL": "https://inner.example"}}
                    ]
                  }}
                ]
              }
            }],
            "tabs": []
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
        XCTAssertEqual(space.pinnedItems.count, 1)
        let outer = try XCTUnwrap(space.pinnedItems.first?.folder)
        XCTAssertEqual(outer.name, "Outer")
        XCTAssertEqual(outer.color, "blue")
        XCTAssertEqual(outer.items.count, 2)
        XCTAssertEqual(outer.tabs.map(\.title), ["Outer Tab"])
        let inner = try XCTUnwrap(outer.subfolders.first)
        XCTAssertEqual(inner.name, "Inner")
        XCTAssertEqual(inner.isOpen, false)
        XCTAssertEqual(inner.color, "green")
        XCTAssertEqual(inner.tabs.map(\.title), ["Inner Tab"])
    }

    func testBackupFilterPreservesPinnedTabsInsideNestedUnifiedFolders() throws {
        let json = Data(#"""
        {
          "spaces": [{
            "id": "00000000-0000-0000-0000-000000000001",
            "name": "Home",
            "icon": "bookmark.fill",
            "colorHex": "#111827",
            "pinned": [],
            "tabs": [],
            "tabItems": [{
              "folder": {
                "id": "00000000-0000-0000-0000-000000000010",
                "name": "Outer",
                "open": true,
                "tabs": [],
                "items": [
                  {"tab": {"id": "00000000-0000-0000-0000-000000000011", "url": "https://open.example", "title": "Open"}},
                  {"folder": {
                    "id": "00000000-0000-0000-0000-000000000020",
                    "name": "Inner",
                    "open": true,
                    "tabs": [],
                    "items": [
                      {"tab": {"id": "00000000-0000-0000-0000-000000000021", "url": "https://pin.example/page", "title": "Pinned", "homeURL": "https://pin.example"}}
                    ]
                  }},
                  {"folder": {
                    "id": "00000000-0000-0000-0000-000000000030",
                    "name": "Transient",
                    "open": true,
                    "tabs": [],
                    "items": [
                      {"tab": {"id": "00000000-0000-0000-0000-000000000031", "url": "https://ephemeral.example", "title": "Ephemeral"}}
                    ]
                  }}
                ]
              }
            }]
          }],
          "currentSpace": 0,
          "sidebarVisible": true
        }
        """#.utf8)

        let filtered = try BackupSession.filtered(json, keepTabs: false)
        let text = String(decoding: filtered, as: UTF8.self)
        XCTAssertTrue(text.contains("pin.example"))
        XCTAssertFalse(text.contains("open.example"))
        XCTAssertFalse(text.contains("ephemeral.example"))
        XCTAssertFalse(text.contains("Transient"))

        let snapshot = try JSONDecoder().decode(BrowserState.SessionSnapshot.self, from: filtered)
        let outer = try XCTUnwrap(snapshot.spaces.first?.tabItems?.first?.folder)
        XCTAssertEqual(outer.name, "Outer")
        XCTAssertEqual(outer.items?.count, 1)
        let inner = try XCTUnwrap(outer.items?.first?.folder)
        XCTAssertEqual(inner.name, "Inner")
        XCTAssertEqual(inner.items?.first?.tab?.url?.absoluteString, "https://pin.example")
    }

    func testSidebarMenusOfferSubfolderAndMoveToFolder() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = false

        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let outer = browser.addFolder(in: space, interactive: false)
        browser.rename(outer, to: "Work")
        let inner = browser.addFolder(in: space, into: outer, interactive: false)
        browser.rename(inner, to: "Q4")
        let other = browser.addFolder(in: space, interactive: false)
        browser.rename(other, to: "Personal")

        let outerMenu = SidebarMenus.folder(outer, in: space, state: browser)
        XCTAssertTrue(outerMenu.contains { $0.title == "New Subfolder" })
        XCTAssertFalse(outerMenu.contains { $0.title == "Remove from Folder" })
        let outerMove = outerMenu.first { $0.title == "Move to Folder" }?.submenu?.items.map(\.title)
        XCTAssertEqual(outerMove, ["Personal"], "Move to Folder must exclude self and descendants")

        let innerMenu = SidebarMenus.folder(inner, in: space, state: browser)
        XCTAssertTrue(innerMenu.contains { $0.title == "Remove from Folder" })
        let innerMove = innerMenu.first { $0.title == "Move to Folder" }?.submenu?.items.map(\.title)
        XCTAssertEqual(innerMove, ["Personal"], "Move to Folder must exclude self and direct parent")
    }

    func testSpringOpenPreservesAncestorFolders() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }
        AppSettings.shared.tabs.unifiedTabArea = false

        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let outer = browser.addFolder(in: space, interactive: false)
        let inner = browser.addFolder(in: space, into: outer, interactive: false)
        let sibling = browser.addFolder(in: space, interactive: false)
        outer.isOpen = false
        inner.isOpen = false
        sibling.isOpen = false

        browser.springOpen(outer)
        browser.springOpen(sibling)
        XCTAssertTrue(outer.isOpen)
        XCTAssertTrue(sibling.isOpen)

        // Hovering inner closes unrelated spring-opened sibling, but keeps outer open!
        browser.closeSpringOpenedFolders(except: inner.id)
        XCTAssertTrue(outer.isOpen)
        XCTAssertFalse(sibling.isOpen)

        // Ending the drag closes outer too.
        browser.closeSpringOpenedFolders()
        XCTAssertFalse(outer.isOpen)
    }
}
