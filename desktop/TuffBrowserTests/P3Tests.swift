import AppKit
import WebKit
import XCTest
@testable import Tuff

@MainActor
final class P3Tests: XCTestCase {

    // MARK: - WebAuthn proxy origin & rpId validation

    func testWebAuthnValidateRequestEnforcesOriginAndRPID() throws {
        // Valid exact-origin and registrable-suffix rpId
        let okExact = ExtensionWebAuthn.validateRequest(
            op: "get",
            rawJSON: #"{"challenge":"abc","rpId":"login.example.co.uk"}"#,
            scheme: "https", host: "login.example.co.uk", port: 443
        )
        let exactData = try XCTUnwrap(try okExact.get().data(using: .utf8))
        let exactObj = try XCTUnwrap(JSONSerialization.jsonObject(with: exactData) as? [String: Any])
        XCTAssertEqual(exactObj["rpId"] as? String, "login.example.co.uk")
        XCTAssertEqual(exactObj["origin"] as? String, "https://login.example.co.uk")

        let okSuffix = ExtensionWebAuthn.validateRequest(
            op: "create",
            rawJSON: #"{"challenge":"abc","rp":{"name":"Example","id":"example.co.uk"}}"#,
            scheme: "https", host: "login.example.co.uk", port: 443
        )
        let suffixData = try XCTUnwrap(try okSuffix.get().data(using: .utf8))
        let suffixObj = try XCTUnwrap(JSONSerialization.jsonObject(with: suffixData) as? [String: Any])
        XCTAssertEqual((suffixObj["rp"] as? [String: Any])?["id"] as? String, "example.co.uk")
        XCTAssertEqual(suffixObj["origin"] as? String, "https://login.example.co.uk")

        // Omitted rpId defaults to frame host
        let okDefault = ExtensionWebAuthn.validateRequest(
            op: "get",
            rawJSON: #"{"challenge":"abc"}"#,
            scheme: "http", host: "localhost", port: 3000
        )
        let defData = try XCTUnwrap(try okDefault.get().data(using: .utf8))
        let defObj = try XCTUnwrap(JSONSerialization.jsonObject(with: defData) as? [String: Any])
        XCTAssertEqual(defObj["rpId"] as? String, "localhost")
        XCTAssertEqual(defObj["origin"] as? String, "http://localhost:3000")

        // Rejects insecure HTTP origin
        if case .success = ExtensionWebAuthn.validateRequest(
            op: "get", rawJSON: #"{"rpId":"example.com"}"#,
            scheme: "http", host: "example.com", port: 80
        ) {
            XCTFail("Expected HTTP origin to be rejected")
        }

        // Rejects cross-origin rpId
        if case .success = ExtensionWebAuthn.validateRequest(
            op: "get", rawJSON: #"{"rpId":"bank.com"}"#,
            scheme: "https", host: "evil.com", port: 443
        ) {
            XCTFail("Expected cross-origin rpId to be rejected")
        }

        // Rejects public suffix rpId (co.uk, github.io)
        XCTAssertFalse(ExtensionWebAuthn.isValidRPID("co.uk", forOriginHost: "example.co.uk"))
        XCTAssertFalse(ExtensionWebAuthn.isValidRPID("github.io", forOriginHost: "alice.github.io"))
        XCTAssertFalse(ExtensionWebAuthn.isValidRPID("bob.github.io", forOriginHost: "alice.github.io"))
        XCTAssertTrue(ExtensionWebAuthn.isValidRPID("alice.github.io", forOriginHost: "app.alice.github.io"))
    }

    // MARK: - Torrent engine P3 fixes

    func testTorrentStorageRejectsOutOfRangeFileIndexOnRename() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-p3-torrent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dir = tmp.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("beta".utf8).write(to: dir.appendingPathComponent("b.txt"))

        var creator = TorrentCreator(path: dir)
        creator.format = .v1
        let data = try creator.create(progress: { _ in }, cancelled: { false })
        let source = try TorrentSource.load(torrent: data)
        let info = try XCTUnwrap(source.info)
        let storage = TorrentStorage(info: info, base: tmp)

        XCTAssertThrowsError(try storage.rename(file: -1, to: "bad.txt"))
        XCTAssertThrowsError(try storage.rename(file: 99, to: "bad.txt"))
        // Should not crash on out-of-range unskip/finish
        storage.unskip(-1) { _ in true }
        storage.unskip(99) { _ in true }
        storage.finish(file: -1)
        storage.finish(file: 99)
    }

    func testTorrentV2TreeLevelsMatchesMerkleRoot() {
        let leafCount = 6
        let pieceLevels = 2
        let pad = Merkle.zeroRoot(levels: pieceLevels)
        let leaves = (0..<leafCount).map { i -> Data in
            Data(repeating: UInt8(i + 1), count: 32)
        }
        let layer = leaves.reduce(Data(), +)
        let levels = Torrent.buildV2TreeLevels(layer: layer, pieceLevels: pieceLevels)
        XCTAssertEqual(levels.first?.count, 8)
        XCTAssertEqual(levels.last?.count, 1)
        let expectedRoot = Merkle.root(leaves, width: 8, pad: pad)
        XCTAssertEqual(levels.last?.first, expectedRoot)
    }

    func testTrackerLimitsAndBackupIncludesTorrents() {
        XCTAssertEqual(TrackerClient.maxResponseBytes, 8 * 1024 * 1024)
        XCTAssertEqual(TrackerClient.maxPeersPerReply, 1000)
        XCTAssertTrue(BackupItem.downloads.paths.contains("Torrents"))
        XCTAssertTrue(BackupItem.downloads.paths.contains("downloads.json"))
    }

    // MARK: - Sync sign-in tab & state check

    func testSyncRedirectRequiresMatchingTabAndState() {
        let sync = SyncManager.shared
        let request = MozillaAccount.SignIn()
        let authTab = Tab(url: request.url)
        let otherTab = Tab(url: URL(string: "https://evil.example"))
        sync.prepareSignInForTesting(request, tabID: authTab.id)
        defer { sync.signOut() }

        let goodRedirect = URL(string: "\(MozillaAccount.redirectURI)?code=abc&state=\(request.state)")!
        let badStateRedirect = URL(string: "\(MozillaAccount.redirectURI)?code=abc&state=wrongstate")!

        // Another tab cannot hijack or cancel the sign-in even with the right state.
        XCTAssertFalse(sync.handleRedirect(goodRedirect, from: otherTab))
        XCTAssertTrue(sync.hasPendingSignIn)

        // Wrong state on the sign-in tab does not consume the pending sign-in.
        XCTAssertFalse(sync.handleRedirect(badStateRedirect, from: authTab))
        XCTAssertTrue(sync.hasPendingSignIn)
    }

    // MARK: - Command bar calculator & unit conversion

    func testCommandBarCalculatorMathAndUnits() {
        XCTAssertEqual(CommandBarCalculator.evaluate("12*7.5")?.formatted, "90")
        XCTAssertEqual(CommandBarCalculator.evaluate("(100 + 25) / 5")?.formatted, "25")
        XCTAssertEqual(CommandBarCalculator.evaluate("2^10")?.formatted, "1024")
        XCTAssertEqual(CommandBarCalculator.evaluate("sqrt(144)")?.formatted, "12")
        XCTAssertEqual(CommandBarCalculator.evaluate("15% of 200")?.formatted, "30")
        XCTAssertEqual(CommandBarCalculator.evaluate("200 + 15%")?.formatted, "230")

        // Bare numbers, IPs, URLs and plain words should not evaluate.
        XCTAssertNil(CommandBarCalculator.evaluate("12345"))
        XCTAssertNil(CommandBarCalculator.evaluate("127.0.0.1"))
        XCTAssertNil(CommandBarCalculator.evaluate("https://example.com/1+1"))
        XCTAssertNil(CommandBarCalculator.evaluate("hello world"))

        // Unit conversions
        let kmToMi = CommandBarCalculator.evaluate("5 km in mi")
        XCTAssertNotNil(kmToMi)
        XCTAssertTrue(kmToMi!.formatted.hasPrefix("3.1068") && kmToMi!.formatted.hasSuffix(" mi"))

        let fToC = CommandBarCalculator.evaluate("32 f to c")
        XCTAssertEqual(fToC?.formatted, "0 °C")

        let cToF = CommandBarCalculator.evaluate("100 c in f")
        XCTAssertEqual(cToF?.formatted, "212 °F")

        let dataConv = CommandBarCalculator.evaluate("1024 MiB in GiB")
        XCTAssertEqual(dataConv?.formatted, "1 GiB")

        let timeConv = CommandBarCalculator.evaluate("2 hours in seconds")
        XCTAssertEqual(timeConv?.formatted, "7200 s")

        // Mismatched dimensions return nil
        XCTAssertNil(CommandBarCalculator.evaluate("5 km in kg"))
    }

    // MARK: - Folder colors & ExtensionCommands formatting

    func testFolderColorOptionsAndFormatting() {
        XCTAssertEqual(Folder.colorOptions.count, 9)
        for name in ExtensionTabGroups.colors {
            XCTAssertNotNil(Folder.tintColor(for: name), "Missing tint for \(name)")
        }
        XCTAssertNil(Folder.tintColor(for: nil))
        XCTAssertNil(Folder.tintColor(for: "nonexistent"))

        let formatted = ExtensionCommands.format(key: "u", modifiers: [.command, .shift])
        XCTAssertEqual(formatted, "Command+Shift+U")
        XCTAssertEqual(ExtensionCommands.format(key: nil, modifiers: []), "")
    }

    // MARK: - Auto-closed tabs excluded from Reopen Closed Tab & Handoff

    func testAutoClosedTabExcludedFromClosedTabsAndHandoffBehavior() {
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let autoTab = Tab(url: URL(string: "https://auto.example"), title: "Auto")
        let manualTab = Tab(url: URL(string: "https://manual.example"), title: "Manual")
        autoTab.browser = browser
        manualTab.browser = browser
        space.tabs = [autoTab, manualTab]
        space.selectedTabID = manualTab.id

        // Incognito never advertises Handoff
        browser.updateHandoff()
        XCTAssertNil(browser.activeHandoffURL)

        browser.close(autoTab, force: true, recordClosed: false)
        XCTAssertTrue(browser.closedTabIDs.isEmpty)

        browser.close(manualTab, force: true, recordClosed: true)
        XCTAssertEqual(browser.closedTabIDs.count, 1)
        XCTAssertEqual(browser.recentlyClosedForMenu(limit: 5).first?.url.absoluteString, "https://manual.example")
    }

    // MARK: - Backwards-compatible settings decoding & per-site UA

    func testLegacySettingsDecodeWithNewP3Defaults() throws {
        let tabsJSON = Data(#"{"layout":"vertical","incognitoLayout":"vertical","newTabPosition":"top","afterClose":"below","foregroundLinks":false,"closeIdleAfterHours":0,"alwaysShowCloseButton":false,"compactRows":false,"autoPictureInPicture":true,"showBookmarksBar":false,"newTabPageHorizontal":true,"newTabPageVertical":false}"#.utf8)
        let decodedTabs = try JSONDecoder().decode(TabSettings.self, from: tabsJSON)
        XCTAssertEqual(decodedTabs.sidebarSide, .left)
        XCTAssertEqual(decodedTabs.horizontalFolderStyle, .dropdown)

        let sidewaysJSON = Data(#"{"horizontalFolderStyle":"sideways"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TabSettings.self, from: sidewaysJSON).horizontalFolderStyle, .sideways)
        let unknownStyleJSON = Data(#"{"horizontalFolderStyle":"unknown"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TabSettings.self, from: unknownStyleJSON).horizontalFolderStyle, .dropdown)

        let searchMatch = SettingsSearch.results(for: "chrome tab groups").first
        XCTAssertEqual(searchMatch?.tab, .layout)
        XCTAssertEqual(searchMatch?.anchor, "Folders open")

        let advJSON = Data(#"{"defaultZoom":1.0,"minimumFontSize":0,"userAgent":"safari","customUserAgent":"","swipeNavigation":true,"linkPreviews":true,"webInspector":true}"#.utf8)
        let decodedAdv = try JSONDecoder().decode(AdvancedSettings.self, from: advJSON)
        XCTAssertFalse(decodedAdv.textOnlyZoom)

        let url = URL(string: "https://ua-p3-test.example/page")!
        SiteSettings.shared.update(url, incognito: true) {
            $0.userAgent = .custom
            $0.customUserAgent = "CustomAgent/1.0"
        }
        defer { SiteSettings.shared.forgetIncognito() }
        XCTAssertEqual(SiteSettings.shared.resolvedUserAgent(for: url, incognito: true), "CustomAgent/1.0")
        XCTAssertEqual(SiteSettings.shared.resolvedUserAgent(for: url, incognito: false), AppSettings.shared.advanced.resolvedUserAgent)
    }

    func testSelectingTabInCollapsedFolderExpandsOnlyInSidewaysHorizontalMode() {
        let savedTabs = AppSettings.shared.tabs
        defer { AppSettings.shared.tabs = savedTabs }

        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let groupedTab = Tab(url: URL(string: "https://group.example"), title: "Group Tab")
        let regularTab = Tab(url: URL(string: "https://regular.example"), title: "Regular")
        groupedTab.browser = browser
        regularTab.browser = browser
        let folder = Folder(name: "Work", isOpen: false, color: "blue")
        folder.tabs = [groupedTab]
        space.pinnedItems = [.folder(folder)]
        space.tabs = [regularTab]
        space.selectedTabID = regularTab.id

        // Vertical layout leaves the collapsed folder closed.
        AppSettings.shared.tabs.incognitoLayout = .vertical
        AppSettings.shared.tabs.horizontalFolderStyle = .sideways
        browser.select(groupedTab)
        XCTAssertFalse(folder.isOpen)

        // Horizontal dropdown mode also leaves it closed.
        browser.select(regularTab)
        AppSettings.shared.tabs.incognitoLayout = .horizontal
        AppSettings.shared.tabs.horizontalFolderStyle = .dropdown
        browser.select(groupedTab)
        XCTAssertFalse(folder.isOpen)

        // Horizontal sideways mode expands the group so the selected tab is visible in the strip.
        browser.select(regularTab)
        AppSettings.shared.tabs.horizontalFolderStyle = .sideways
        browser.select(groupedTab)
        XCTAssertTrue(folder.isOpen)
    }

    /// "Never unload" matches a site as its other settings do: the host without "www.", or a
    /// pattern; Incognito's choice stays in Incognito.
    func testNeverSleepSiteSetting() {
        let store = SiteSettings.shared
        store.update(key: "kept-awake.example", incognito: false) { $0.neverSleep = true }
        defer { store.update(key: "kept-awake.example", incognito: false) { $0.neverSleep = nil } }
        XCTAssertTrue(store.neverSleeps(URL(string: "https://kept-awake.example/a"), incognito: false))
        XCTAssertTrue(store.neverSleeps(URL(string: "https://www.kept-awake.example/"), incognito: false))
        XCTAssertTrue(store.neverSleeps(URL(string: "https://kept-awake.example/"), incognito: true))
        XCTAssertFalse(store.neverSleeps(URL(string: "https://mail.kept-awake.example/"), incognito: false))
        XCTAssertFalse(store.neverSleeps(URL(string: "https://other.example/"), incognito: false))
        XCTAssertFalse(store.neverSleeps(nil, incognito: false))
        XCTAssertTrue(store.neverSleepSites.contains("kept-awake.example"))

        let pattern = "https://*.kept-pattern.example"
        store.update(key: pattern, incognito: false) { $0.neverSleep = true }
        defer { store.update(key: pattern, incognito: false) { $0.neverSleep = nil } }
        XCTAssertTrue(store.neverSleeps(URL(string: "https://mail.kept-pattern.example/"), incognito: false))

        let secret = URL(string: "https://incognito-awake.example/")
        store.update(secret, incognito: true) { $0.neverSleep = true }
        defer { store.forgetIncognito() }
        XCTAssertTrue(store.neverSleeps(secret, incognito: true))
        XCTAssertFalse(store.neverSleeps(secret, incognito: false))
        XCTAssertFalse(store.neverSleepSites.contains("incognito-awake.example"))
    }

    // MARK: - Multi-pane Split View (2, 3, and 4 panes)

    func testSplitPairBackwardsCompatibilityAndMultiPaneOperations() throws {
        let id1 = UUID(), id2 = UUID(), id3 = UUID(), id4 = UUID(), id5 = UUID()

        // Legacy 2-pane JSON decodes cleanly
        let legacyJSON = Data(#"{"leading":"\#(id1.uuidString)","trailing":"\#(id2.uuidString)","fraction":0.35}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(SplitPair.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.tabs, [id1, id2])
        XCTAssertEqual(decodedLegacy.leading, id1)
        XCTAssertEqual(decodedLegacy.trailing, id2)
        XCTAssertEqual(decodedLegacy.fraction, 0.35, accuracy: 0.0001)

        // 4-pane round-trip and divider adjustment
        var quad = SplitPair(tabs: [id1, id2, id3, id4])
        XCTAssertEqual(quad.tabs.count, 4)
        XCTAssertFalse(quad.canAddPane)
        XCTAssertEqual(quad.partner(of: id1), id2)
        XCTAssertEqual(quad.partner(of: id4), id1)

        quad.adjustDivider(at: 1, delta: 0.1)
        XCTAssertEqual(quad.weights.reduce(0, +), 1.0, accuracy: 0.0001)
        XCTAssertEqual(quad.weights[1], 0.35, accuracy: 0.0001)
        XCTAssertEqual(quad.weights[2], 0.15, accuracy: 0.0001)

        let encoded = try JSONEncoder().encode(quad)
        let roundTripped = try JSONDecoder().decode(SplitPair.self, from: encoded)
        XCTAssertEqual(roundTripped, quad)

        // Removing a pane drops 4 -> 3 -> 2 -> false
        XCTAssertTrue(quad.removing(id2))
        XCTAssertEqual(quad.tabs, [id1, id3, id4])
        XCTAssertEqual(quad.weights.reduce(0, +), 1.0, accuracy: 0.0001)
        XCTAssertTrue(quad.removing(id3))
        XCTAssertEqual(quad.tabs, [id1, id4])
        XCTAssertFalse(quad.removing(id1))

        // BrowserState 3- and 4-pane split flow
        let browser = BrowserState.makeIncognito()
        let t1 = Tab(id: id1, url: URL(string: "https://one.example"))
        let t2 = Tab(id: id2, url: URL(string: "https://two.example"))
        let t3 = Tab(id: id3, url: URL(string: "https://three.example"))
        let t4 = Tab(id: id4, url: URL(string: "https://four.example"))
        let t5 = Tab(id: id5, url: URL(string: "https://five.example"))
        for t in [t1, t2, t3, t4, t5] { t.browser = browser }
        browser.currentSpace.tabs = [t1, t2, t3, t4, t5]
        browser.currentSpace.selectedTabID = id1

        browser.split(with: t2)
        XCTAssertEqual(browser.visibleSplit?.tabs, [id1, id2])
        browser.split(with: t3)
        XCTAssertEqual(browser.visibleSplit?.tabs, [id1, id2, id3])
        browser.split(with: t4)
        XCTAssertEqual(browser.visibleSplit?.tabs, [id1, id2, id3, id4])
        XCTAssertTrue(browser.isOnScreen(t1) && browser.isOnScreen(t2) && browser.isOnScreen(t3) && browser.isOnScreen(t4))
        XCTAssertFalse(browser.isOnScreen(t5))
        browser.unload(t1)
        browser.unload(t4)
        XCTAssertTrue(t1.isAwake && t4.isAwake)

        // Leaving a 4-pane split leaves 3 panes intact
        browser.leaveSplit(t2)
        XCTAssertEqual(browser.visibleSplit?.tabs, [id1, id3, id4])

        // Rotating 3 panes cycles order
        browser.swapSplitSides()
        XCTAssertEqual(browser.visibleSplit?.tabs, [id3, id4, id1])
    }

    func testClosingBackToASleepingSplitWakesEveryPane() {
        let browser = BrowserState.makeIncognito()
        defer { browser.tearDownAll() }
        let left = Tab(url: nil), right = Tab(url: nil), front = Tab(url: nil)
        let space = browser.currentSpace
        for tab in [left, right, front] { tab.browser = browser }
        space.tabs = [left, right, front]
        space.split = SplitPair(leading: left.id, trailing: right.id)
        space.selectedTabID = front.id
        browser.close(front, force: true)
        XCTAssertTrue(left.isAwake && right.isAwake)
    }

    // MARK: - Sidebar custom menus & multi-tab New Folder

    func testClosingPrefersAVisibleNeighbourOnTheOtherSide() {
        let saved = AppSettings.shared.tabs.afterClose
        defer { AppSettings.shared.tabs.afterClose = saved }
        AppSettings.shared.tabs.afterClose = .below
        let browser = BrowserState.makeIncognito()
        defer { browser.tearDownAll() }
        let above = Tab(url: nil), current = Tab(url: nil), below = Tab(url: nil)
        for tab in [above, current, below] { tab.browser = browser }
        below.isHidden = true
        browser.currentSpace.tabs = [above, current, below]
        browser.currentSpace.selectedTabID = current.id
        browser.close(current, force: true)
        XCTAssertTrue(browser.selectedTab === above)
        XCTAssertTrue(below.isHidden)
        browser.close(above, force: true)
        XCTAssertTrue(browser.selectedTab === below)
        XCTAssertFalse(below.isHidden)
    }

    func testRangeSelectionSkipsTabsHiddenByAnExtension() {
        let browser = BrowserState.makeIncognito()
        defer { browser.tearDownAll() }
        let first = Tab(url: nil), hidden = Tab(url: nil), last = Tab(url: nil)
        for tab in [first, hidden, last] { tab.browser = browser }
        hidden.isHidden = true
        browser.currentSpace.tabs = [first, hidden, last]
        browser.currentSpace.selectedTabID = first.id
        browser.handleTabClick(last, modifiers: .shift)
        XCTAssertEqual(browser.multiSelectedTabIDs, [first.id, last.id])
        browser.selectAdjacentTab(offset: 1)
        XCTAssertTrue(browser.selectedTab === last)
        XCTAssertTrue(hidden.isHidden)
    }

    @MainActor
    func testBulkTabMenuOffersNewFolderAndMovesAllSelectedTabs() {
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let t1 = Tab(url: URL(string: "https://one.example"), title: "One")
        let t2 = Tab(url: URL(string: "https://two.example"), title: "Two")
        let t3 = Tab(url: URL(string: "https://three.example"), title: "Three")
        for t in [t1, t2, t3] { t.browser = browser }
        space.tabs = [t1, t2, t3]
        space.selectedTabID = t1.id
        browser.multiSelectedTabIDs = [t1.id, t2.id]

        // Even with no existing folders, "Add 2 Tabs to Folder" is enabled and has "New Folder".
        let items = SidebarMenus.tab(t1, section: .tabs, state: browser)
        let folderMenu = items.first { $0.title == "Add 2 Tabs to Folder" }
        XCTAssertNotNil(folderMenu)
        XCTAssertTrue(folderMenu?.isEnabled == true)
        let newFolderItem = folderMenu?.submenu?.items.first { $0.title == "New Folder" } as? TuffMenuItem
        XCTAssertNotNil(newFolderItem)

        newFolderItem?.handler?()
        XCTAssertEqual(space.folders.count, 1)
        let folder = space.folders[0]
        XCTAssertEqual(folder.tabs.map(\.id), [t1.id, t2.id])
        XCTAssertEqual(space.tabs.map(\.id), [t3.id])
        XCTAssertTrue(browser.multiSelectedTabIDs.isEmpty)
        XCTAssertEqual(browser.renamingFolderID, folder.id)

        browser.moveTabs(folder.tabs, to: .tabs)
        XCTAssertEqual(space.tabs.map(\.id), [t1.id, t2.id, t3.id])
    }

    @MainActor
    func testCustomSidebarMenusRenderInPageContextMenu() throws {
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let folder = browser.addFolder(in: space, interactive: false)
        browser.setColor("blue", for: folder)

        let folderItems = SidebarMenus.folder(folder, in: space, state: browser)
        let card = PageContextMenu(
            items: TuffMenuItem.menu(folderItems),
            anchor: CGRect(x: 40, y: 120, width: 0, height: 0),
            placement: .point,
            areaWidth: 1200,
            state: browser,
            groupIcons: false,
            fixedWidth: false
        )
        let top = try XCTUnwrap(card.menu(at: 0))
        XCTAssertTrue(card.showsIcons(of: top))
        XCTAssertGreaterThanOrEqual(card.width(of: top, level: 0), 188)
        XCTAssertLessThanOrEqual(card.width(of: top, level: 0), PageContextMenuCard.width)

        let colorItem = folderItems.first { $0.title == "Color" }
        XCTAssertNotNil(colorItem?.submenu)
        let blueItem = colorItem?.submenu?.items.first { $0.title == "Blue" } as? TuffMenuItem
        XCTAssertEqual(blueItem?.state, .on)
        XCTAssertNotNil(blueItem?.symbolTint)

        let deleteItem = folderItems.first { $0.title == "Delete Folder" } as? TuffMenuItem
        XCTAssertEqual(deleteItem?.isDestructive, true)

        let addItems = SidebarMenus.addMenu(state: browser)
        XCTAssertTrue(addItems.contains { $0.title == "New Folder" })
        XCTAssertTrue(addItems.contains { $0.title == "New Tab" })
        XCTAssertTrue(addItems.contains { $0.title == "Settings…" })
    }

    func testSidebarDropUsesTheButtonsStillPresentAtRelease() throws {
        XCTAssertNil(SidebarView.dropIndices(for: "hidden", in: [], target: 2))
        XCTAssertNil(SidebarView.dropIndices(for: "hidden", in: ["a", "b"], target: 0))
        let drop = try XCTUnwrap(SidebarView.dropIndices(for: "b", in: ["b", "a"], target: 3))
        XCTAssertEqual(drop.source, 0)
        XCTAssertEqual(drop.destination, 1)
    }

    func testMoveSpaceKeepsSelectedSpaceAndPagerPositionInSync() {
        let browser = BrowserState.makeIncognito()
        let s0 = browser.currentSpace
        let s1 = browser.addSpace(select: false)
        let s2 = browser.addSpace(select: false)
        browser.switchSpace(to: 1) // s1 selected

        // Move active space from 1 -> 2 without animation (as drag-reorder does on drop).
        browser.moveSpace(from: 1, to: 2, animated: false)
        XCTAssertEqual(browser.spaces.map(\.id), [s0.id, s2.id, s1.id])
        XCTAssertEqual(browser.currentSpaceIndex, 2)
        XCTAssertEqual(browser.pagerPosition, 2.0)
        XCTAssertTrue(browser.currentSpace === s1)

        // Move inactive space s0 from 0 -> 2; active space s1 shifts to index 1.
        browser.moveSpace(from: 0, to: 2, animated: false)
        XCTAssertEqual(browser.spaces.map(\.id), [s2.id, s1.id, s0.id])
        XCTAssertEqual(browser.currentSpaceIndex, 1)
        XCTAssertEqual(browser.pagerPosition, 1.0)
        XCTAssertTrue(browser.currentSpace === s1)
    }

    func testSpringLoadedFolderOpensOnlyAfterHoverAndClosesWhenDragEnds() {
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let tab = Tab(url: URL(string: "https://drag.example"), title: "Drag")
        tab.browser = browser
        space.tabs = [tab]

        let collapsed = browser.addFolder(in: space, interactive: false)
        browser.toggle(collapsed) // now collapsed
        let alreadyOpen = browser.addFolder(in: space, interactive: false)
        XCTAssertFalse(collapsed.isOpen)
        XCTAssertTrue(alreadyOpen.isOpen)

        // Passing over a collapsed folder highlights it without opening immediately.
        browser.draggingTab = tab
        browser.hoverFolderForDrop(collapsed, springDelay: 0.55)
        XCTAssertEqual(browser.folderDropTargetID, collapsed.id)
        XCTAssertFalse(collapsed.isOpen)

        // Leaving cancels the spring-open timer.
        browser.leaveFolderForDrop(collapsed)
        XCTAssertNil(browser.folderDropTargetID)
        XCTAssertFalse(collapsed.isOpen)

        // Spring-opening opens the collapsed folder and tracks it; ending the drag closes it
        // back while leaving already-open folders open.
        browser.springOpen(collapsed)
        XCTAssertTrue(collapsed.isOpen)
        XCTAssertTrue(browser.springOpenedFolderIDs.contains(collapsed.id))

        endSidebarDrag(browser)
        XCTAssertFalse(collapsed.isOpen)
        XCTAssertTrue(alreadyOpen.isOpen)
        XCTAssertTrue(browser.springOpenedFolderIDs.isEmpty)
        XCTAssertNil(browser.draggingTab)
        XCTAssertNil(browser.folderDropTargetID)
    }

    @MainActor
    func testPictureInPictureReturnToInlineReattachesTabSynchronously() {
        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let videoTab = Tab(url: URL(string: "https://video.example"), title: "Video")
        let otherTab = Tab(url: URL(string: "https://other.example"), title: "Other")
        videoTab.browser = browser
        otherTab.browser = browser
        space.tabs = [videoTab, otherTab]
        space.selectedTabID = otherTab.id

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let otherWebView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let host = WebStackView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        browser.window = window
        defer {
            browser.window = nil
            window.close()
        }

        host.show(otherWebView, animated: false)
        XCTAssertNil(webView.window)
        XCTAssertTrue(videoTab.responds(to: NSSelectorFromString("_webViewFullscreenMayReturnToInline:")))

        videoTab.isInPictureInPicture = true
        videoTab.enteredPictureInPictureAutomatically = true

        videoTab.webViewFullscreenMayReturnToInline(webView)

        XCTAssertEqual(browser.selectedTab?.id, videoTab.id)
        XCTAssertFalse(videoTab.enteredPictureInPictureAutomatically)
        XCTAssertTrue(webView.window === window, "WebKit requires the web view to be back in its window synchronously")
        XCTAssertEqual(webView.alphaValue, 1)
    }

    @MainActor
    func testFolderIconsValidateSetClearMenusAndWidth() throws {
        // Every curated folder symbol must exist on macOS.
        XCTAssertFalse(Folder.icons.isEmpty)
        for symbol in Folder.icons {
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "Missing SF Symbol: \(symbol)")
        }

        let browser = BrowserState.makeIncognito()
        let space = browser.currentSpace
        let tab = Tab(url: URL(string: "https://folder.example"), title: "Page")
        tab.browser = browser
        space.tabs = [tab]

        let folder = browser.addFolder(in: space, interactive: false)
        XCTAssertNil(folder.icon)

        // Setting, trimming, and clearing icons.
        browser.setIcon("  star.fill  ", for: folder)
        XCTAssertEqual(folder.icon, "star.fill")
        browser.setColor("blue", for: folder)

        // Context menu exposes "Change Icon…" and reflects the custom icon in folder menus.
        let folderItems = SidebarMenus.folder(folder, in: space, state: browser)
        let changeIcon = try XCTUnwrap(folderItems.first { $0.title == "Change Icon…" } as? TuffMenuItem)
        XCTAssertEqual(changeIcon.symbolName, "star.fill")
        XCTAssertNotNil(changeIcon.symbolTint)
        changeIcon.handler?()
        XCTAssertEqual(browser.editingFolderIconID, folder.id)

        let tabItems = SidebarMenus.tab(tab, section: .tabs, state: browser)
        let addToFolder = try XCTUnwrap(tabItems.first { $0.title == "Add to Folder" })
        let targetItem = try XCTUnwrap(addToFolder.submenu?.items.first as? TuffMenuItem)
        XCTAssertEqual(targetItem.symbolName, "star.fill")

        // Colored sideways pill allocates width for a custom icon and omits it when cleared.
        let widthWithIcon = SidewaysStripFolder.headerWidth(for: folder, renaming: false)
        browser.setIcon("   ", for: folder)
        XCTAssertNil(folder.icon)
        let widthWithoutIcon = SidewaysStripFolder.headerWidth(for: folder, renaming: false)
        XCTAssertEqual(widthWithIcon - widthWithoutIcon, 18)

        // Deleting a folder clears editingFolderIconID.
        browser.editingFolderIconID = folder.id
        browser.delete(folder)
        XCTAssertNil(browser.editingFolderIconID)
    }

    func testFolderSnapshotPreservesIconAndDecodesLegacySnapshots() throws {
        let folderID = UUID()
        let snapshot = BrowserState.FolderSnapshot(
            id: folderID, name: "Work", open: true, color: "purple", icon: "briefcase.fill", tabs: [], items: []
        )
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(BrowserState.FolderSnapshot.self, from: data)
        XCTAssertEqual(decoded.icon, "briefcase.fill")

        let legacyJSON = """
        {"id":"\(folderID.uuidString)","name":"Legacy","open":false,"tabs":[]}
        """
        let legacy = try JSONDecoder().decode(BrowserState.FolderSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.icon)
    }

    @MainActor
    func testCopyImageAddressContextMenu() throws {
        final class FakeHitTest: NSObject {
            @objc let absoluteImageURL: URL?
            init(_ url: URL?) { self.absoluteImageURL = url }
        }
        final class FakeElement: NSObject {
            @objc let hitTestResult: FakeHitTest
            init(_ url: URL?) { self.hitTestResult = FakeHitTest(url) }
        }

        let imageURL = try XCTUnwrap(URL(string: "https://images.example/photo.png?w=800"))
        let element = FakeElement(imageURL)
        XCTAssertEqual(TuffWebView.imageURL(element), imageURL)

        let webView = TuffWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let menu = NSMenu()
        for (title, id) in [
            ("Open Image in New Window", "WKMenuItemIdentifierOpenImageInNewWindow"),
            ("Download Image", "WKMenuItemIdentifierDownloadImage"),
            ("Copy Image", "WKMenuItemIdentifierCopyImage"),
        ] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier(id)
            menu.addItem(item)
        }

        _ = webView.proposedMenu(menu, element: element)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        webView.willOpenMenu(menu, with: event)
        menu.update()

        let titles = menu.items.map(\.title)
        XCTAssertEqual(titles, [
            "Open Image in New Tab",
            "Download Image",
            "Save Image As…",
            "Copy Image",
            "Copy Image Address",
        ])

        let copyAddress = try XCTUnwrap(menu.items.first { $0.title == "Copy Image Address" })
        XCTAssertTrue(copyAddress.isEnabled)
        XCTAssertEqual(copyAddress.representedObject as? URL, imageURL)
        XCTAssertEqual(PageContextMenu.symbol(for: copyAddress), "link")

        // A menu with no image items doesn't get Copy Image Address, even if hit test was empty.
        let pageMenu = NSMenu()
        let reload = NSMenuItem(title: "Reload", action: nil, keyEquivalent: "")
        reload.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierReload")
        pageMenu.addItem(reload)
        _ = webView.proposedMenu(pageMenu, element: FakeElement(nil))
        webView.willOpenMenu(pageMenu, with: event)
        XCTAssertFalse(pageMenu.items.contains { $0.title == "Copy Image Address" })
    }
}
