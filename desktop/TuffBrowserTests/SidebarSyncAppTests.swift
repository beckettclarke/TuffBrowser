import XCTest
@testable import Tuff

/// The sidebar sync tests that need the Mac app itself. The rest also run on tuff-core (core/Tests).
final class SidebarSyncAppTests: XCTestCase {
    typealias Record = SidebarSync.Record
    private let personal = UUID(), school = UUID()
    private var options: SidebarSync.Options { .init(syncProfile: personal, includeTabs: false) }

    @MainActor
    func testSyncMovingATabBetweenExistingProfilesDropsItsOldHistory() {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        window.profiles = [Profile(id: personal, name: "Home", icon: "house"), Profile(id: school, name: "School", icon: "star")]
        window.currentSpace.profileID = personal
        let other = window.addSpace(profileID: school, select: false)
        let tab = Tab(url: URL(string: "https://example.org"), sessionState: Data([1]))
        tab.browser = window
        window.currentSpace.tabs = [tab]
        var plan = window.sidebarSnapshot()
        let moved = plan.spaces[0].tabs.removeFirst()
        plan.spaces[1].tabs.append(moved)
        window.applySidebar(plan, includeTabs: true, icons: [:])
        XCTAssertTrue(other.tabs.first === tab)
        XCTAssertNil(tab.sessionState)
    }

    @MainActor
    func testSyncedNavigationReplacesSleepingTabsSavedPage() {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let old = URL(string: "https://example.org/old")!
        let changed = Tab(url: old, sessionState: Data([1]))
        let unchanged = Tab(url: old, sessionState: Data([2]))
        window.currentSpace.tabs = [changed, unchanged]
        let pendingSave = changed.sessionStateForSave()
        var plan = window.sidebarSnapshot()
        plan.spaces[0].tabs[0].url = "https://example.org/new"
        window.applySidebar(plan, includeTabs: true, icons: [:])
        changed.didPersistSessionState(pendingSave)
        XCTAssertEqual(changed.url?.path, "/new")
        XCTAssertFalse(changed.isAwake)
        XCTAssertFalse(changed.sessionStateForSave().stored)
        XCTAssertEqual(unchanged.sessionState, Data([2]))
    }

    @MainActor
    func testMultiWindowProjectionAndIncomingChangesKeepLocalOwnership() throws {
        let first = BrowserState.makeWindow(from: .shared)
        first.profiles = [Profile(id: personal, name: "Personal", icon: "person")]
        first.currentSpace.profileID = personal
        let second = BrowserState.makeWindow(from: first)
        let incognito = BrowserState.makeIncognito()
        let windows = [first, second, incognito]
        defer { windows.forEach { $0.tearDownAll() } }
        for (i, window) in windows.enumerated() {
            window.profiles[0].favorites = [Tab(url: URL(string: "https://example.org/fav/\(i)"))]
            window.currentSpace.pinnedItems = [.tab(Tab(url: URL(string: "https://example.org/pin/\(i)")))]
        }
        let combined = WindowSidebars(windows)
        XCTAssertEqual(combined.snapshot.spaces.count, 2)
        XCTAssertEqual(combined.snapshot.profiles.count, 1)
        XCTAssertEqual(combined.snapshot.profiles.first?.favorites.count, 2)
        let favorite = second.profiles[0].favorites[0]
        let pin = second.currentSpace.pinned[0]
        var remote = combined.snapshot
        remote.spaces[1].name = "Renamed"
        remote.spaces.reverse()
        remote.profiles[0].favorites.reverse()
        remote.spaces.append(.init(id: UUID(), name: "New", icon: "star", colorHex: "#123456", profile: personal, pinned: [], tabs: []))
        for (window, plan) in combined.distribute(remote) {
            window.applySidebar(plan, includeTabs: false, icons: [:])
        }
        XCTAssertEqual(first.spaces.count, 2)
        XCTAssertEqual(second.spaces.map(\.name), ["Renamed"])
        XCTAssertTrue(second.currentSpace.pinned.first === pin)
        XCTAssertTrue(second.profiles[0].favorites.first === favorite)
        XCTAssertEqual(first.profiles[0].favorites.count, 1)
        XCTAssertFalse(WindowSidebars(windows).sameLayout(as: combined))
    }

    /// Zen syncs file: tabs, which Tuff never sends itself. Applying a sync used to add each one
    /// again as "a tab sync can't carry", so every change from Zen left another copy.
    @MainActor
    func testSyncedFileTabsAreNotRepeated() {
        let saved = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = saved }
        AppSettings.shared.tabs.unifiedTabArea = false
        let personal = UUID()
        let browser = BrowserState.makeWindow(from: .shared)
        defer { browser.tearDownAll() }
        browser.profiles = [Profile(id: personal, name: "Personal", icon: "person")]
        let space = Space(name: "Home", icon: "bookmark.fill", colorHex: "#111827", profileID: personal)
        let own = Tab(url: URL(string: "file:///Users/me/notes.html"), title: "Only here")
        space.tabs = [own]
        browser.spaces = [space]

        func file(_ name: String) -> SidebarSnapshot.Tab {
            .init(id: UUID(), url: "file:///C:/\(name).pdf", title: name, customTitle: nil)
        }
        let open = file("open"), pin = file("pin"), inFolder = file("folder"), favorite = file("favorite")
        let folder = SidebarSnapshot.Folder(id: UUID(), name: "Folder", tabs: [inFolder])
        let plan = SidebarSnapshot(
            profiles: [.init(id: personal, name: "Personal", icon: "person", favorites: [favorite])],
            spaces: [.init(id: space.id, name: "Home", icon: "bookmark.fill", colorHex: "#111827", profile: personal,
                           pinned: [.tab(pin), .folder(folder)], tabs: [open])]
        )
        for _ in 0..<3 { browser.applySidebar(plan, includeTabs: true, icons: [:]) }
        XCTAssertEqual(space.tabs.map(\.id), [own.id, open.id])
        XCTAssertEqual(space.pinnedItems.map(\.id), [pin.id, folder.id])
        XCTAssertEqual(space.folders.first?.items.map(\.id), [inFolder.id])
        XCTAssertEqual(browser.profiles[0].favorites.map(\.id), [favorite.id])
    }

    /// Sessions saved with those copies in them lose them when they're read.
    @MainActor
    func testRestoringDropsRepeatedTabs() throws {
        let saved = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = saved }
        AppSettings.shared.tabs.unifiedTabArea = false
        let copy = #"{"tab": {"id": "00000000-0000-0000-0000-000000000002", "url": "file:///C:/a.pdf", "title": "A"}}"#
        let other = #"{"tab": {"id": "00000000-0000-0000-0000-000000000003", "url": "https://b.example", "title": "B"}}"#
        let json = Data("""
        {"spaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Home", "icon": "bookmark.fill",
          "colorHex": "#111827", "pinned": [], "pinnedItems": [], "tabs": [],
          "tabItems": [\(copy), \(copy), \(other), \(copy)]}],
         "currentSpace": 0, "sidebarVisible": true}
        """.utf8)
        let browser = BrowserState.makeWindow(from: .shared)
        defer { browser.tearDownAll() }
        browser.restoreWindow(try JSONDecoder().decode(BrowserState.SessionSnapshot.self, from: json), keepOpenTabs: true)
        XCTAssertEqual(browser.spaces[0].tabs.map(\.title), ["A", "B"])
    }

    /// Tuff: Home with a.example (already imported from Zen) and b.example; an Odd Days space;
    /// a School profile.
    private func tuffSidebar() -> SidebarSnapshot {
        SidebarSnapshot(
            profiles: [
                .init(id: personal, name: "Personal", icon: "person.fill", favorites: []),
                .init(id: school, name: "School", icon: "graduationcap.fill", favorites: []),
            ],
            spaces: [
                .init(id: UUID(), name: "Home", icon: "house.fill", colorHex: "#0E1A1C", profile: personal, pinned: [
                    .tab(.init(id: UUID(), url: "https://a.example", title: "A", customTitle: nil)),
                    .tab(.init(id: UUID(), url: "https://b.example/", title: "B", customTitle: "Bee")),
                ], tabs: []),
                .init(id: UUID(), name: "Odd Days", icon: "flask.fill", colorHex: "#111827", profile: personal, pinned: [], tabs: []),
            ]
        )
    }

    /// One sync the way `SyncManager.syncSpaces` runs it.
    @discardableResult
    private func sync(_ sidebar: inout SidebarSnapshot, server: inout [String: Record], memory: inout SidebarSync.Memory, last: [String: Record]?) -> SidebarSync.Merge {
        let base = last ?? [:]
        var incoming: [String: Record?] = [:]
        for (id, r) in server where SidebarSync.digest(r) != SidebarSync.digest(base[id]) { incoming[id] = .some(r) }
        for id in base.keys where server[id] == nil { incoming[id] = .some(nil) }
        if base.isEmpty { SidebarSync.match(sidebar, remote: server, memory: &memory, options: options) }
        let local = SidebarSync.project(sidebar, remote: server, memory: &memory, options: options)
        let merge = SidebarSync.merge(base: base, incoming: incoming, local: local, lastLocal: base.isEmpty ? [:] : memory.local, includeTabs: false)
        if !merge.remoteChanged.isEmpty, let plan = SidebarSync.plan(merge.merged, current: sidebar, memory: &memory, changed: merge.remoteChanged, options: options) {
            sidebar = plan
        }
        server = merge.merged
        SidebarSync.remember(sidebar, in: &memory)
        memory.local = SidebarSync.project(sidebar, remote: merge.merged, memory: &memory, options: options).compactMapValues { SidebarSync.digest($0) }
        return merge
    }

    /// A new Tuff's one empty space becomes the account's first, not one more.
    func testANewTuffsSpaceStandsForTheFirst() throws {
        var full = tuffSidebar()
        full.spaces = [full.spaces[1], full.spaces[0]]
        full.spaces[0].name = "Everything"
        full.spaces[1].name = "Other"
        full.spaces[0].profile = personal
        full.spaces[1].profile = personal
        var server: [String: Record] = [:], first = SidebarSync.Memory()
        sync(&full, server: &server, memory: &first, last: nil)

        let start = SidebarSnapshot.Space(id: UUID(), name: "Home", icon: "bookmark.fill", colorHex: "#111827", profile: personal, pinned: [], tabs: [])
        var new = SidebarSnapshot(profiles: [.init(id: personal, name: "Personal", icon: "person.fill", favorites: [])], spaces: [start])
        var memory = SidebarSync.Memory()
        sync(&new, server: &server, memory: &memory, last: nil)
        XCTAssertEqual(new.spaces.map(\.name), ["Everything", "Other"])
        XCTAssertEqual(new.spaces.first?.id, start.id)
    }

    /// Tab icons are encoded once per image, exactly as before; another image is encoded afresh.
    func testTabIconsAreEncodedOnce() throws {
        func icon(_ color: NSColor) -> NSImage {
            NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
                color.setFill()
                rect.fill()
                return true
            }
        }
        let red = icon(.red)
        let first = try XCTUnwrap(BrowserState.cachedSyncIcon(red))
        XCTAssertEqual(first, BrowserState.encodedSyncIcon(red))
        XCTAssertTrue(first.hasPrefix("data:image/png;base64,"))
        XCTAssertEqual(BrowserState.cachedSyncIcon(red), first)
        XCTAssertNotEqual(BrowserState.cachedSyncIcon(icon(.blue)), first)
    }
}
