import AppKit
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

    // MARK: - Contact autofill profile

    func testContactProfileFieldMapping() {
        let profile = ContactProfile(
            fullName: "Ada Lovelace",
            givenName: "Ada",
            familyName: "Lovelace",
            email: "ada@example.com",
            phone: "+1 555-0100",
            street: "10 Analytical Way",
            city: "London",
            state: "LDN",
            postalCode: "SW1A 1AA",
            country: "United Kingdom"
        )
        XCTAssertFalse(profile.isEmpty)
        XCTAssertEqual(profile.value(for: .name), "Ada Lovelace")
        XCTAssertEqual(profile.value(for: .email), "ada@example.com")
        XCTAssertEqual(profile.value(for: .postalCode), "SW1A 1AA")
        XCTAssertEqual(profile.fieldMap.count, ContactFieldKind.allCases.count)

        ContactAutofill.shared.testProfile = profile
        defer { ContactAutofill.shared.testProfile = nil }
        XCTAssertEqual(ContactAutofill.shared.meCard(), profile)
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

        // Leaving a 4-pane split leaves 3 panes intact
        browser.leaveSplit(t2)
        XCTAssertEqual(browser.visibleSplit?.tabs, [id1, id3, id4])

        // Rotating 3 panes cycles order
        browser.swapSplitSides()
        XCTAssertEqual(browser.visibleSplit?.tabs, [id3, id4, id1])
    }
}
