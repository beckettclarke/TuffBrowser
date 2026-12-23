import XCTest
@testable import Tuff

/// Zen's sidebar sync (`SidebarSync`), with records shaped like the ones Zen uploads.
final class SidebarSyncTests: XCTestCase {
    typealias Record = SidebarSync.Record
    private let personal = UUID(), school = UUID()
    private var options: SidebarSync.Options { .init(syncProfile: personal, includeTabs: false) }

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

    private func record(_ id: String, _ kind: String, _ data: [String: Any]) -> Record { ["id": id, "kind": kind, "data": data] }

    private func zenTab(_ id: String, _ url: String, space: String?, folder: String? = nil, essential: Bool = false, pinned: Bool = true, container: String? = nil) -> Record {
        record(id, "tab", [
            "tabId": id, "url": url, "title": "Title of \(url)", "icon": "", "containerGuid": container as Any? ?? NSNull(),
            "essential": essential, "pinned": pinned, "workspaceUuid": space as Any? ?? NSNull(), "folderId": folder as Any? ?? NSNull(),
            "staticLabel": NSNull(), "hasStaticIcon": false, "defaultContainer": true,
        ])
    }

    /// Zen: Home (no container) with a pinned tab, a split and an unpinned tab; Science (School)
    /// with a folder holding a nested folder; one Essential.
    private func zenServer() -> [String: Record] {
        var s: [String: Record] = [:]
        s["c1"] = record("c1", "container", ["guid": "c1", "name": "School", "icon": "briefcase", "color": "cyan"])
        s["{home}"] = record("{home}", "space", [
            "uuid": "{home}", "name": "Home", "icon": "chrome://browser/skin/zen-icons/selectable/bookmark.svg",
            "theme": ["type": "gradient", "gradientColors": [["c": [1, 8, 29], "isPrimary": true]], "opacity": 0.5],
            "containerGuid": NSNull(), "children": ["t-a", "split1", "t-open"],
        ])
        s["{sci}"] = record("{sci}", "space", [
            "uuid": "{sci}", "name": "Science", "icon": "chrome://browser/skin/zen-icons/selectable/flask.svg",
            "theme": ["type": "gradient", "gradientColors": [], "opacity": 0.5], "containerGuid": "c1", "children": ["f1"],
        ])
        s["f1"] = record("f1", "folder", ["folderId": "f1", "name": "Labs", "icon": NSNull(), "workspaceUuid": "{sci}", "parentFolderId": NSNull(), "live": NSNull(), "children": ["t-lab", "f2"]])
        s["f2"] = record("f2", "folder", ["folderId": "f2", "name": "Old", "icon": NSNull(), "workspaceUuid": "{sci}", "parentFolderId": "f1", "live": NSNull(), "children": ["t-old"]])
        s["t-a"] = zenTab("t-a", "https://a.example/", space: "{home}")
        s["t-open"] = zenTab("t-open", "https://open.example/", space: "{home}", pinned: false)
        s["t-lab"] = zenTab("t-lab", "https://lab.example/", space: "{sci}", folder: "f1", container: "c1")
        s["t-old"] = zenTab("t-old", "https://old.example/", space: "{sci}", folder: "f2", container: "c1")
        s["t-ess"] = zenTab("t-ess", "https://mail.example/", space: nil, essential: true)
        s["split1"] = record("split1", "split", ["splitId": "split1", "tabs": ["x", "y"], "gridType": "vsep"])
        s["layout"] = record("layout", "layout", ["spaces": ["{home}", "{sci}"], "essentials": ["default": ["t-ess"]]])
        return s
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

    func testFirstSyncWithZenMergesBothSidebars() throws {
        var sidebar = tuffSidebar(), server = zenServer(), memory = SidebarSync.Memory()
        let tuffHome = sidebar.spaces[0]
        let merge = sync(&sidebar, server: &server, memory: &memory, last: nil)

        // Home matched rather than doubled; Science arrived on the School profile.
        XCTAssertEqual(sidebar.spaces.map(\.name), ["Home", "Science", "Odd Days"])
        XCTAssertEqual(sidebar.spaces[0].id, tuffHome.id)
        XCTAssertEqual(sidebar.spaces[1].profile, school)
        let homeURLs = sidebar.spaces[0].pinned.compactMap { if case .tab(let t) = $0 { t.url } else { nil } }
        XCTAssertEqual(homeURLs.count, 2, "a.example matched, b.example kept")
        XCTAssertTrue(homeURLs.contains("https://b.example/"))
        // The nested folder stays nested inside its parent; the Essential is a favourite.
        let topFolders = sidebar.spaces[1].pinned.compactMap { if case .folder(let f) = $0 { f } else { nil } }
        XCTAssertEqual(topFolders.map(\.name), ["Labs"])
        let nestedFolders = topFolders[0].items.compactMap { if case .folder(let f) = $0 { f.name } else { nil } }
        XCTAssertEqual(nestedFolders, ["Old"])
        XCTAssertEqual(topFolders[0].allTabs.map(\.url), ["https://lab.example/", "https://old.example/"])
        XCTAssertEqual(sidebar.profiles[0].favorites.map(\.url), ["https://mail.example/"])
        // Zen's space wins on a first sync: its colour comes across.
        XCTAssertEqual(sidebar.spaces[0].colorHex, "#01081D")

        // Uploaded: Tuff's new things only, as Zen-shaped records.
        let up = merge.uploads.compactMapValues { $0 }
        XCTAssertTrue(merge.uploads.values.allSatisfy { $0 != nil }, "nothing deleted")
        let bee = try XCTUnwrap(up.values.first { SidebarSync.data($0)?["url"] as? String == "https://b.example/" })
        XCTAssertEqual(SidebarSync.data(bee)?["workspaceUuid"] as? String, "{home}")
        XCTAssertEqual(SidebarSync.data(bee)?["staticLabel"] as? String, "Bee")
        XCTAssertEqual(SidebarSync.data(bee)?["pinned"] as? Bool, true)
        XCTAssertNotNil(up.values.first { SidebarSync.kind($0) == "space" && SidebarSync.data($0)?["name"] as? String == "Odd Days" })
        XCTAssertFalse(merge.uploads.keys.contains("{home}"), "Home itself didn't change here")
        XCTAssertFalse(merge.uploads.keys.contains("split1"))
        XCTAssertFalse(merge.uploads.keys.contains("t-open"))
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

    func testANextSyncWithNoChangesSendsNothing() {
        var sidebar = tuffSidebar(), server = zenServer(), memory = SidebarSync.Memory()
        sync(&sidebar, server: &server, memory: &memory, last: nil)
        let last = server
        let again = sync(&sidebar, server: &server, memory: &memory, last: last)
        XCTAssertTrue(again.uploads.isEmpty, "\(again.uploads.keys.sorted())")
        XCTAssertTrue(again.remoteChanged.isEmpty)
    }

    func testChangesFromEitherSideGoAcross() throws {
        var sidebar = tuffSidebar(), server = zenServer(), memory = SidebarSync.Memory()
        sync(&sidebar, server: &server, memory: &memory, last: nil)

        // Zen renames Science; Tuff unpins b.example and renames the Labs folder.
        var last = server
        var sci = server["{sci}"]!["data"] as! [String: Any]
        sci["name"] = "Chemistry"
        server["{sci}"]!["data"] = sci
        let bee = sidebar.spaces[0].pinned.firstIndex { if case .tab(let t) = $0 { t.url == "https://b.example/" } else { false } }!
        let beeID = { if case .tab(let t) = sidebar.spaces[0].pinned[bee] { t.id } else { UUID() } }()
        sidebar.spaces[0].pinned.remove(at: bee)
        if case .folder(var labs) = sidebar.spaces[1].pinned[0] {
            labs.name = "Lab work"
            sidebar.spaces[1].pinned[0] = .folder(labs)
        }
        let merge = sync(&sidebar, server: &server, memory: &memory, last: last)

        XCTAssertEqual(sidebar.spaces[1].name, "Chemistry")
        let beeRecord = try XCTUnwrap(memory.ids[beeID])
        XCTAssertEqual(merge.uploads[beeRecord].map { $0 == nil }, true, "unpinning deletes the record")
        XCTAssertEqual(SidebarSync.data(merge.uploads["f1"].flatMap { $0 })?["name"] as? String, "Lab work")
        // Labs still lists its nested folder.
        XCTAssertEqual(SidebarSync.data(merge.uploads["f1"].flatMap { $0 })?["children"] as? [String], ["t-lab", "f2"])
        XCTAssertFalse(merge.uploads.keys.contains("{sci}"))

        // Tuff nests a new subfolder inside Labs and syncs it to Zen with `parentFolderId`.
        last = server
        let childID = UUID()
        let childTab = SidebarSnapshot.Tab(id: UUID(), url: "https://newsub.example/", title: "Sub", customTitle: nil)
        if case .folder(var labs) = sidebar.spaces[1].pinned[0] {
            labs.items.append(.folder(.init(id: childID, name: "New Sub", items: [.tab(childTab)])))
            sidebar.spaces[1].pinned[0] = .folder(labs)
        }
        let nestedMerge = sync(&sidebar, server: &server, memory: &memory, last: last)
        let subRecordID = try XCTUnwrap(memory.ids[childID])
        let subRecord = try XCTUnwrap(nestedMerge.uploads[subRecordID].flatMap { $0 })
        XCTAssertEqual(SidebarSync.data(subRecord)?["parentFolderId"] as? String, "f1")
        XCTAssertEqual(SidebarSync.data(nestedMerge.uploads["f1"].flatMap { $0 })?["children"] as? [String], ["t-lab", "f2", subRecordID])

        // Zen deletes the Essential and a space.
        last = server
        server["t-ess"] = nil
        server["{sci}"] = nil
        sync(&sidebar, server: &server, memory: &memory, last: last)
        XCTAssertTrue(sidebar.profiles[0].favorites.isEmpty)
        XCTAssertFalse(sidebar.spaces.contains { $0.name == "Chemistry" })
    }

    /// A PDF open in Zen on a PC can't open here: it isn't shown, and stays as it is on the server.
    func testAnotherDevicesFilesAreIgnored() throws {
        var sidebar = tuffSidebar(), server = zenServer(), memory = SidebarSync.Memory()
        server["t-a"] = zenTab("t-a", "file:///C:/Users/me/Notes.pdf", space: "{home}")
        server["t-ess"] = zenTab("t-ess", "FILE:///C:/Users/me/Essential.pdf", space: nil, essential: true)
        server["t-open"] = zenTab("t-open", "file:///C:/Users/me/Open.pdf", space: "{home}", pinned: false)
        let files = ["t-a", "t-ess", "t-open"]
        let before = files.map { SidebarSync.digest(server[$0]) }
        sync(&sidebar, server: &server, memory: &memory, last: nil)
        let last = server
        // Something of Tuff's changes too, so Home's order is sent.
        sidebar.spaces[0].pinned.reverse()
        let merge = sync(&sidebar, server: &server, memory: &memory, last: last)

        XCTAssertEqual(sidebar.spaces[0].pinned.count, 2)
        XCTAssertTrue(sidebar.profiles.allSatisfy(\.favorites.isEmpty))
        XCTAssertEqual(files.map { SidebarSync.digest(server[$0]) }, before)
        let children = try XCTUnwrap(SidebarSync.data(merge.uploads["{home}"].flatMap { $0 })?["children"] as? [String])
        XCTAssertTrue(children.contains("t-a"), "Zen keeps its place in the list")

        // With open tabs synced as well.
        var openMemory = SidebarSync.Memory()
        let plan = try XCTUnwrap(SidebarSync.plan(
            zenServer().merging(["t-open": server["t-open"]!]) { $1 }, current: tuffSidebar(), memory: &openMemory,
            changed: ["t-open"], options: .init(syncProfile: personal, includeTabs: true)
        ))
        XCTAssertTrue(plan.spaces.allSatisfy(\.tabs.isEmpty))
    }

    /// A synced tab that goes to a file in Zen keeps its web page here, without sending that page
    /// back over the file, and follows Zen again once it's on the web.
    func testATabThatGoesToAFileElsewhereStaysHere() throws {
        var sidebar = tuffSidebar(), server = zenServer(), memory = SidebarSync.Memory()
        sync(&sidebar, server: &server, memory: &memory, last: nil)
        let id = try XCTUnwrap(memory.ids.first { $0.value == "t-lab" }?.key)
        func lab() -> SidebarSnapshot.Tab? {
            sidebar.spaces.flatMap(\.pinned).flatMap { item -> [SidebarSnapshot.Tab] in
                if case .folder(let f) = item { f.allTabs } else { [] }
            }.first { $0.id == id }
        }

        var last = server
        server["t-lab"] = zenTab("t-lab", "file:///C:/lab.pdf", space: "{sci}", folder: "f1", container: "c1")
        XCTAssertTrue(sync(&sidebar, server: &server, memory: &memory, last: last).uploads.isEmpty)
        XCTAssertEqual(lab()?.url, "https://lab.example/")
        last = server
        XCTAssertTrue(sync(&sidebar, server: &server, memory: &memory, last: last).uploads.isEmpty)

        last = server
        server["t-lab"] = zenTab("t-lab", "https://lab.example/next", space: "{sci}", folder: "f1", container: "c1")
        sync(&sidebar, server: &server, memory: &memory, last: last)
        XCTAssertEqual(lab()?.url, "https://lab.example/next")
    }

    /// Home's children keep Zen's split and unpinned tab (which Tuff doesn't show) in place.
    func testWhatTuffCantShowStaysInPlace() throws {
        var sidebar = tuffSidebar(), server = zenServer(), memory = SidebarSync.Memory()
        sync(&sidebar, server: &server, memory: &memory, last: nil)
        let last = server
        sidebar.spaces[0].pinned.reverse()
        let merge = sync(&sidebar, server: &server, memory: &memory, last: last)
        let children = try XCTUnwrap(SidebarSync.data(merge.uploads["{home}"].flatMap { $0 })?["children"] as? [String])
        XCTAssertTrue(children.contains("split1"))
        XCTAssertTrue(children.contains("t-open"))
        XCTAssertEqual(children.filter { $0.hasPrefix("t-") || $0.contains("-") }.count, children.count - 1)
        // The space's gradient is Zen's still: only its order changed here.
        let theme = SidebarSync.data(merge.uploads["{home}"].flatMap { $0 })?["theme"] as? [String: Any]
        XCTAssertEqual(ZenTheme.hex(theme), "#01081D")
    }

    /// A new device leaves an account with one space listed, and the Mac that joins it next has more: its order has to
    /// get to the server, or other devices can only guess where those go. One that guessed doesn't make it the order.
    func testTheOrderOfSpacesReachesOtherDevices() throws {
        struct Device { var sidebar: SidebarSnapshot; var memory = SidebarSync.Memory(); var base: [String: Record] = [:] }
        var server: [String: Record] = [:]
        func sync(_ device: inout Device) -> Int {
            var incoming: [String: Record?] = [:]
            for (id, r) in server where SidebarSync.digest(r) != SidebarSync.digest(device.base[id]) { incoming[id] = .some(r) }
            if device.base.isEmpty { SidebarSync.match(device.sidebar, remote: server, memory: &device.memory, options: options) }
            let local = SidebarSync.project(device.sidebar, remote: server, memory: &device.memory, options: options)
            let merge = SidebarSync.merge(base: device.base, incoming: incoming, local: local, lastLocal: device.base.isEmpty ? [:] : device.memory.local, includeTabs: false)
            if !merge.remoteChanged.isEmpty,
               let plan = SidebarSync.plan(merge.merged, current: device.sidebar, memory: &device.memory, changed: merge.remoteChanged, options: options) { device.sidebar = plan }
            server = merge.merged
            device.base = server
            SidebarSync.remember(device.sidebar, in: &device.memory)
            device.memory.local = SidebarSync.project(device.sidebar, remote: server, memory: &device.memory, options: options).compactMapValues { SidebarSync.digest($0) }
            return merge.uploads.count
        }
        func home(_ names: [String]) -> SidebarSnapshot {
            SidebarSnapshot(profiles: [.init(id: personal, name: "Personal", icon: "person.fill", favorites: [])], spaces: names.map {
                .init(id: UUID(), name: $0, icon: "globe", colorHex: "#111827", profile: personal, pinned: [], tabs: [])
            })
        }
        let names = ["Home", "One", "Two", "Three", "Four", "Five", "Six"]
        var phone = Device(sidebar: home(["Home"])), mac = Device(sidebar: home(names))
        _ = sync(&phone)
        _ = sync(&mac)
        // The phone comes by before the Mac does again, and guesses.
        _ = sync(&phone)
        XCTAssertEqual(Set(phone.sidebar.spaces.map(\.name)), Set(names))
        XCTAssertEqual(sync(&phone), 0, "its guess stays its own")
        _ = sync(&mac)
        _ = sync(&phone)
        XCTAssertEqual(mac.sidebar.spaces.map(\.name), names)
        XCTAssertEqual(phone.sidebar.spaces.map(\.name), names)
        XCTAssertEqual([sync(&mac), sync(&phone)], [0, 0], "it settles")
    }

    /// A folder's colour goes along in a field Zen doesn't have. A Tuff that got the record before it knew of the
    /// field picks it up, and never takes it away by not knowing it.
    func testFolderColoursSync() throws {
        func folder(_ sidebar: SidebarSnapshot) -> SidebarSnapshot.Folder? {
            for item in sidebar.spaces.flatMap(\.pinned) { if case .folder(let folder) = item { return folder } }
            return nil
        }
        func color(_ records: [String: Record]) -> String? { (records["f1"]?["data"] as? [String: Any])?[SidebarSync.exactColor] as? String }
        var server = zenServer(), memory = SidebarSync.Memory()
        var sidebar = try XCTUnwrap(SidebarSync.plan(server, current: tuffSidebar(), memory: &memory, changed: Set(server.keys), options: options))
        XCTAssertNil(folder(sidebar)?.color)
        XCTAssertNil(color(SidebarSync.project(sidebar, remote: server, memory: &memory, options: options)))

        var data = try XCTUnwrap(server["f1"]?["data"] as? [String: Any])
        data[SidebarSync.exactColor] = "blue"
        server["f1"]?["data"] = data
        XCTAssertEqual(color(SidebarSync.project(sidebar, remote: server, memory: &memory, options: options)), "blue")
        sidebar = try XCTUnwrap(SidebarSync.plan(server, current: sidebar, memory: &memory, changed: [], options: options))
        XCTAssertEqual(folder(sidebar)?.color, "blue")
        SidebarSync.remember(sidebar, in: &memory)

        // Taken away here, it goes; and stays gone however often it's looked at.
        for (index, space) in sidebar.spaces.enumerated() {
            sidebar.spaces[index].pinned = space.pinned.map { item in
                guard case .folder(var folder) = item else { return item }
                folder.color = nil
                return .folder(folder)
            }
        }
        server = SidebarSync.project(sidebar, remote: server, memory: &memory, options: options)
        XCTAssertEqual(color(server), "")
        SidebarSync.remember(sidebar, in: &memory)
        XCTAssertEqual(color(SidebarSync.project(sidebar, remote: server, memory: &memory, options: options)), "")
        let other = try XCTUnwrap(SidebarSync.plan(server, current: sidebar, memory: &memory, changed: ["f1"], options: options))
        XCTAssertNil(folder(other)?.color)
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

    func testIconsAndThemesTranslate() {
        XCTAssertEqual(ZenIcons.symbol(forZen: "chrome://browser/skin/zen-icons/selectable/flask.svg"), "flask.fill")
        XCTAssertEqual(ZenIcons.zen(forSymbol: "graduationcap.fill"), "chrome://browser/skin/zen-icons/selectable/school.svg")
        XCTAssertNil(ZenIcons.symbol(forZen: "🍕"))
        XCTAssertEqual(ZenTheme.hex(ZenTheme.theme(hex: "#3E5266")), "#3E5266")
        // Out-of-range numbers from the server are clamped, not a crash.
        XCTAssertEqual(ZenTheme.hex(["gradientColors": [["c": [1e300, -5, 128.4]]]]), "#FF0080")
    }

    func testFoldersThatAreEachOthersParentsStillShow() throws {
        var sidebar = tuffSidebar(), server = zenServer(), memory = SidebarSync.Memory()
        var f1 = try XCTUnwrap(SidebarSync.data(server["f1"]))
        f1["parentFolderId"] = "f2"
        server["f1"] = record("f1", "folder", f1)
        sync(&sidebar, server: &server, memory: &memory, last: nil)
        let science = try XCTUnwrap(sidebar.spaces.first { $0.name == "Science" })
        let folders = science.pinned.compactMap { if case .folder(let f) = $0 { f } else { nil } }
        XCTAssertEqual(Set(folders.map(\.name)), ["Labs", "Old"])
        XCTAssertEqual(Set(folders.flatMap(\.tabs).map(\.url)), ["https://lab.example/", "https://old.example/"])
    }

    /// Spaces sync plans from a snapshot taken before it waits; it applies only if the sidebar
    /// still looks the same right before (page titles don't count).
    func testSidebarChangesAreSeenButTitlesAreNot() {
        let before = tuffSidebar()
        var retitled = before
        if case .tab(var tab) = retitled.spaces[0].pinned[0] {
            tab.title = "A page that finished loading"
            retitled.spaces[0].pinned[0] = .tab(tab)
        }
        XCTAssertTrue(retitled.sameLayout(as: before))

        var newTab = before
        newTab.spaces[1].pinned.append(.tab(.init(id: UUID(), url: "https://new.example/", title: "", customTitle: nil)))
        XCTAssertFalse(newTab.sameLayout(as: before))

        var renamed = before
        renamed.spaces[1].name = "Even Days"
        XCTAssertFalse(renamed.sameLayout(as: before))

        var newSpace = before
        newSpace.spaces.append(.init(id: UUID(), name: "Work", icon: "briefcase", colorHex: "#000000", profile: personal, pinned: [], tabs: []))
        XCTAssertFalse(newSpace.sameLayout(as: before))
    }

    /// A sync whose upload fails keeps the pairings it made (as `syncSpaces` stores them before
    /// uploading), so the next one doesn't make the new space and its tab a second time.
    func testAFailedUploadDoesNotDoubleWhatCameIn() {
        var sidebar = tuffSidebar(), server = zenServer(), memory = SidebarSync.Memory()
        sync(&sidebar, server: &server, memory: &memory, last: nil)

        // Zen adds a space with a tab; Tuff gets it, but its own upload doesn't reach the server.
        let last = server
        server["{work}"] = record("{work}", "space", [
            "uuid": "{work}", "name": "Work", "icon": "", "theme": ["type": "gradient", "gradientColors": [], "opacity": 0.5],
            "containerGuid": NSNull(), "children": ["t-work"],
        ])
        server["t-work"] = zenTab("t-work", "https://work.example/", space: "{work}")
        let before = memory
        var lost = server
        sync(&sidebar, server: &lost, memory: &memory, last: last)
        XCTAssertEqual(sidebar.spaces.filter { $0.name == "Work" }.count, 1)
        var kept = before
        kept.ids = memory.ids
        memory = kept

        sync(&sidebar, server: &server, memory: &memory, last: last)
        XCTAssertEqual(sidebar.spaces.filter { $0.name == "Work" }.count, 1)
        let spaces = server.values.filter { SidebarSync.kind($0) == "space" && (SidebarSync.data($0)?["name"] as? String) == "Work" }
        XCTAssertEqual(spaces.count, 1, "the server must not get a second Work space")
        let tabs = server.values.filter { (SidebarSync.data($0)?["url"] as? String) == "https://work.example/" }
        XCTAssertEqual(tabs.count, 1)
    }

    func testFolderIconsSyncBothWays() throws {
        var sidebar = tuffSidebar(), server = zenServer(), memory = SidebarSync.Memory()
        sync(&sidebar, server: &server, memory: &memory, last: nil)

        // Tuff sets an icon on Labs; it uploads in Zen's selectable icon format.
        var last = server
        if case .folder(var labs) = sidebar.spaces[1].pinned[0] {
            labs.icon = "flask.fill"
            sidebar.spaces[1].pinned[0] = .folder(labs)
        }
        let upload = sync(&sidebar, server: &server, memory: &memory, last: last)
        XCTAssertEqual(
            SidebarSync.data(upload.uploads["f1"].flatMap { $0 })?["icon"] as? String,
            "chrome://browser/skin/zen-icons/selectable/flask.svg"
        )

        // Zen changes Labs's icon to star; Tuff receives "star.fill".
        last = server
        var f1 = try XCTUnwrap(SidebarSync.data(server["f1"]))
        f1["icon"] = "chrome://browser/skin/zen-icons/selectable/star.svg"
        server["f1"] = record("f1", "folder", f1)
        sync(&sidebar, server: &server, memory: &memory, last: last)
        if case .folder(let labs) = sidebar.spaces[1].pinned[0] {
            XCTAssertEqual(labs.icon, "star.fill")
        } else {
            XCTFail("Expected Labs folder")
        }

        // Tuff clears the icon; server receives NSNull.
        last = server
        if case .folder(var labs) = sidebar.spaces[1].pinned[0] {
            labs.icon = nil
            sidebar.spaces[1].pinned[0] = .folder(labs)
        }
        let cleared = sync(&sidebar, server: &server, memory: &memory, last: last)
        XCTAssertTrue(SidebarSync.data(cleared.uploads["f1"].flatMap { $0 })?["icon"] is NSNull)
    }
}
