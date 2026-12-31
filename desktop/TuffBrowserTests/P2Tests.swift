import AppKit
import XCTest
@testable import Tuff

final class P2Tests: XCTestCase {

    // MARK: - Torrent engine P2 fixes

    func testSinglePeerCannotHijackExternalIPVote() {
        let session = TorrentSession()
        // Same peer voting 15 times counts as only 1 vote — never reaches the 10-vote threshold.
        for _ in 0..<15 {
            session.voteExternalIP("203.0.113.42", weight: 1, voter: "peer:198.51.100.5")
        }
        XCTAssertNil(session.externalIP)

        // 10 distinct peers agreeing on a public IP sets externalIP.
        for i in 1...10 {
            session.voteExternalIP("203.0.113.42", weight: 1, voter: "peer:198.51.100.\(i)")
        }
        XCTAssertEqual(session.externalIP, "203.0.113.42")

        // Stale votes age out after 30 minutes, so a new address from 10 fresh peers wins cleanly.
        let later = Date().addingTimeInterval(31 * 60)
        for i in 1...10 {
            session.voteExternalIP("203.0.113.99", weight: 1, voter: "peer:198.51.101.\(i)", now: later)
        }
        XCTAssertEqual(session.externalIP, "203.0.113.99")
    }

    // MARK: - Backup pre-extraction validation

    func testBackupRejectsSymlinkAndTraversalZipEntriesBeforeExtraction() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-zip-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func runPython(_ script: String) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = ["-c", script]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }

        // 1. Symlink entry
        let symlinkZip = dir.appendingPathComponent("symlink.tuffbackup")
        try runPython("""
        import zipfile
        with zipfile.ZipFile(\(symlinkZip.path.debugDescription), "w") as z:
            zi = zipfile.ZipInfo("evil")
            zi.create_system = 3
            zi.external_attr = (0o120777 << 16)
            z.writestr(zi, "/tmp")
        """)
        do {
            _ = try await BackupReader.open(symlinkZip, password: nil)
            XCTFail("Expected symlink backup to be rejected before extraction")
        } catch BackupError.notABackup {
            // Expected
        }

        // 2. Parent traversal entry
        let traversalZip = dir.appendingPathComponent("traversal.tuffbackup")
        try runPython("""
        import zipfile
        with zipfile.ZipFile(\(traversalZip.path.debugDescription), "w") as z:
            z.writestr("../escape.txt", "boom")
        """)
        do {
            _ = try await BackupReader.open(traversalZip, password: nil)
            XCTFail("Expected traversal backup to be rejected before extraction")
        } catch BackupError.notABackup {
            // Expected
        }

        // 3. Absolute path entry
        let absZip = dir.appendingPathComponent("abs.tuffbackup")
        try runPython("""
        import zipfile
        with zipfile.ZipFile(\(absZip.path.debugDescription), "w") as z:
            z.writestr("/tmp/pwn.txt", "boom")
        """)
        do {
            _ = try await BackupReader.open(absZip, password: nil)
            XCTFail("Expected absolute-path backup to be rejected before extraction")
        } catch BackupError.notABackup {
            // Expected
        }
    }

    // MARK: - Core browser P2 fixes

    func testRemoveFromFavouritesUpdatesOtherSpacesSelectingIt() {
        let state = BrowserState.makeIncognito()
        let profile = state.profiles[0]
        let space1 = state.spaces[0]
        let space2 = Space(name: "Second", icon: "star", colorHex: Space.palette[1], profileID: profile.id)
        let tabInSpace2 = Tab(url: URL(string: "https://two.example/")!)
        tabInSpace2.browser = state
        space2.tabs = [tabInSpace2]
        state.spaces.append(space2)

        let fav = Tab(url: URL(string: "https://fav.example/")!, homeURL: URL(string: "https://fav.example/")!)
        fav.browser = state
        profile.favorites = [fav]

        // Space 2 selects the favourite, then user moves it out of favourites into space 1.
        space2.selectedTabID = fav.id
        state.currentSpaceIndex = 0
        state.move(fav, to: .tabs, in: space1)

        XCTAssertEqual(space2.selectedTabID, tabInSpace2.id)
    }

    func testMoveOnlyRegularTabToAnotherSpaceFallsBackToPinnedTab() {
        let state = BrowserState.makeIncognito()
        let profile = state.profiles[0]
        let space1 = state.spaces[0]
        let space2 = Space(name: "Dest", icon: "folder", colorHex: Space.palette[1], profileID: profile.id)
        state.spaces.append(space2)

        let pinned = Tab(url: URL(string: "https://pinned.example/")!, homeURL: URL(string: "https://pinned.example/")!)
        let regular = Tab(url: URL(string: "https://regular.example/")!)
        pinned.browser = state
        regular.browser = state
        space1.pinnedItems = [.tab(pinned)]
        space1.tabs = [regular]
        space1.selectedTabID = regular.id
        state.currentSpaceIndex = 0

        state.move(regular, to: .tabs, in: space2)

        XCTAssertEqual(space1.selectedTabID, pinned.id)
    }

    func testHistoryStoreMoveAllPreservesEntriesOnProfileDelete() {
        let original = AppSettings.shared.privacy
        var privacy = original
        privacy.saveHistory = true
        AppSettings.shared.privacy = privacy
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-hist-move-\(UUID().uuidString)")
        let store = HistoryStore(file: file, loadInBackground: false, limit: 100)
        defer {
            AppSettings.shared.privacy = original
            try? FileManager.default.removeItem(at: file)
        }

        let oldProfile = UUID()
        let newProfile = UUID()
        let sharedURL = URL(string: "https://shared.example/")!
        let onlyOldURL = URL(string: "https://old-only.example/")!
        store.record(url: sharedURL, title: "Shared Old", profileID: oldProfile)
        store.record(url: onlyOldURL, title: "Old Only", profileID: oldProfile)
        store.record(url: sharedURL, title: "Shared New", profileID: newProfile)

        store.moveAll(from: oldProfile, to: newProfile)

        XCTAssertEqual(store.count(profileID: oldProfile), 0)
        XCTAssertEqual(store.count(profileID: newProfile), 2)
    }

    // MARK: - Performance P2 fixes

    func testNotificationPermissionScriptCarriesNoOtherSitesDecisions() {
        let normalScript = WebNotifications.makeScript(incognito: false)
        XCTAssertTrue(normalScript.contains("var INCOGNITO = false;"))
        XCTAssertFalse(normalScript.contains("TABLE"))
        XCTAssertFalse(normalScript.contains("__tuffNotifyUpdate"))
        let incognitoScript = WebNotifications.makeScript(incognito: true)
        XCTAssertTrue(incognitoScript.contains("var INCOGNITO = true;"))
    }

    func testBookmarkStoreIndexedLookupAndSearch() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-bm-idx-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = BookmarkStore(file: file)
        let profile = UUID()
        let url = URL(string: "https://Swift.org/Documentation/")!
        let added = store.add(url: url, title: "Swift Docs", profile: profile)
        _ = store.add(url: URL(string: "https://example.com/swift-guide")!, title: "Guide", profile: profile)

        // Case-insensitive host + trailing slash normalization via O(1) index.
        let found = store.bookmark(for: URL(string: "https://swift.org/Documentation")!, profile: profile)
        XCTAssertEqual(found?.id, added.id)
        XCTAssertEqual(store.bookmark(withID: added.id, profile: profile)?.id, added.id)

        // ByteNeedle search ranks title matches first.
        let hits = store.search("swift", limit: 5, profile: profile)
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits.first?.id, added.id)
    }

    // MARK: - Tracking parameter stripping

    func testTrackingParametersStripsKnownTrackersAndPreservesRealQuery() {
        let dirty = URL(string: "https://example.com/article?id=42&utm_source=newsletter&fbclid=abc123&gclid=xyz&page=2")!
        let cleaned = TrackingParameters.strip(from: dirty)
        XCTAssertEqual(cleaned?.absoluteString, "https://example.com/article?id=42&page=2")

        // Clean URL returns nil (no unnecessary redirect).
        let clean = URL(string: "https://example.com/article?id=42&page=2")!
        XCTAssertNil(TrackingParameters.strip(from: clean))

        // Host-specific parameter `si` stripped on YouTube, kept elsewhere.
        let yt = URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&si=trackingtoken")!
        XCTAssertEqual(TrackingParameters.strip(from: yt)?.absoluteString, "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        let nonYT = URL(string: "https://other.example/search?si=keepme")!
        XCTAssertNil(TrackingParameters.strip(from: nonYT))
    }

    // MARK: - Custom bangs

    func testCustomBangPrecedenceAndPercentSTemplate() {
        let store = BangStore.shared
        let saved = store.saveCustomBang(trigger: "!tufftest", name: "Tuff Test", template: "https://search.example/q?term=%s")
        defer { store.removeCustomBang(trigger: "tufftest") }

        XCTAssertNotNil(saved)
        let resolved = store.bang(for: "tufftest")
        XCTAssertEqual(resolved?.name, "Tuff Test")
        XCTAssertEqual(resolved?.url(for: "hello world")?.absoluteString, "https://search.example/q?term=hello%20world")
    }

    func testBangIndexBinarySearchHandlesAllBoundariesAndMappedFile() throws {
        let sample = [
            Bang(trigger: "yt", name: "YouTube", template: "https://youtube.com/?q={{{s}}}", domain: "youtube.com"),
            Bang(trigger: "a", name: "Amazon", template: "https://amazon.com/?k={{{s}}}", domain: "amazon.com"),
            Bang(trigger: "gh", name: "GitHub", template: "https://github.com/search?q={{{s}}}", domain: "github.com"),
            Bang(trigger: "gh", name: "Duplicate", template: "https://dup.example/{{{s}}}", domain: "dup.example"),
            Bang(trigger: "z", name: "Last\tSite\n", template: "https://z.example/?q={{{s}}}", domain: "z.example"),
            Bang(trigger: "mdn", name: "MDN", template: "https://mdn.example/?q={{{s}}}", domain: "mdn.example"),
        ]
        let built = BangIndex.build(from: sample)
        XCTAssertEqual(built.count, 5)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("bangs-\(UUID().uuidString).tsv")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try built.data.write(to: tmp)

        let index = try XCTUnwrap(BangIndex(file: tmp))
        XCTAssertEqual(index.count, 5)
        XCTAssertEqual(index.lookup("a")?.name, "Amazon")
        XCTAssertEqual(index.lookup("gh")?.name, "GitHub")
        XCTAssertEqual(index.lookup("mdn")?.name, "MDN")
        XCTAssertEqual(index.lookup("yt")?.domain, "youtube.com")
        XCTAssertEqual(index.lookup("z")?.name, "Last Site ")
        XCTAssertNil(index.lookup(""))
        XCTAssertNil(index.lookup("0"))
        XCTAssertNil(index.lookup("b"))
        XCTAssertNil(index.lookup("zz"))
    }

    // MARK: - Reader speech

    func testReaderSpeechExtractsParagraphChunks() {
        let html = "<h1>Intro</h1><p>First &amp; second.</p><p>Third &ldquo;quoted&rdquo;.</p>"
        let chunks = ReaderSpeech.extractChunks(title: "Article Title", html: html)
        XCTAssertEqual(chunks, ["Article Title", "Intro", "First & second.", "Third “quoted”."])
    }

    // MARK: - Multi-tab selection

    func testMultiTabCommandAndShiftSelection() {
        let state = BrowserState.makeIncognito()
        let space = state.spaces[0]
        let t1 = Tab(url: URL(string: "https://1.example/")!)
        let t2 = Tab(url: URL(string: "https://2.example/")!)
        let t3 = Tab(url: URL(string: "https://3.example/")!)
        [t1, t2, t3].forEach { $0.browser = state }
        space.tabs = [t1, t2, t3]
        state.select(t1)

        // ⌘-click t3 selects both t1 and t3.
        state.handleTabClick(t3, modifiers: [.command])
        XCTAssertEqual(state.multiSelectedTabIDs, [t1.id, t3.id])
        XCTAssertEqual(state.multiSelectedTabs(including: t3).map(\.id), [t1.id, t3.id])

        // Plain select clears multi-selection.
        state.select(t1)
        XCTAssertTrue(state.multiSelectedTabIDs.isEmpty)

        // ⇧-click t3 from t1 selects contiguous range t1...t3.
        state.handleTabClick(t3, modifiers: [.shift])
        XCTAssertEqual(state.multiSelectedTabIDs, [t1.id, t2.id, t3.id])
    }

    // MARK: - Link routing

    func testLinkRouterMatchesAppAndHostPatterns() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-routes-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let router = LinkRouter(file: file)
        let workSpace = UUID()
        let designSpace = UUID()
        router.add(LinkRouteRule(sourceApp: "Slack", hostPattern: "", spaceID: workSpace))
        router.add(LinkRouteRule(sourceApp: "", hostPattern: "*.figma.com", spaceID: designSpace))

        let slackLink = URL(string: "https://docs.example.com/spec")!
        XCTAssertEqual(router.matchingSpaceID(for: slackLink, sourceAppBundleID: "com.tinyspeck.slackmacgap", sourceAppName: "Slack"), workSpace)

        let figmaLink = URL(string: "https://www.figma.com/file/123")!
        XCTAssertEqual(router.matchingSpaceID(for: figmaLink, sourceAppBundleID: "com.apple.mail", sourceAppName: "Mail"), designSpace)

        let unmatched = URL(string: "https://example.org/")!
        XCTAssertNil(router.matchingSpaceID(for: unmatched, sourceAppBundleID: "com.apple.mail", sourceAppName: "Mail"))
    }

    func testLinkRouterEditReorderAndPathPrefixMatching() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-routes-edit-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let router = LinkRouter(file: file)
        let workSpace = UUID()
        let personalSpace = UUID()

        router.add(LinkRouteRule(sourceApp: "  Slack ", hostPattern: "", spaceID: workSpace))
        router.add(LinkRouteRule(sourceApp: "", hostPattern: "github.com/myorg", spaceID: personalSpace))
        XCTAssertEqual(router.rules[0].sourceApp, "Slack")

        // Path prefix without glob matches subpaths, not sibling prefixes.
        let orgRepo = URL(string: "https://github.com/myorg/tuff")!
        let otherOrg = URL(string: "https://github.com/myorg2/tuff")!
        XCTAssertEqual(router.matchingSpaceID(for: orgRepo, sourceAppBundleID: nil, sourceAppName: "Mail"), personalSpace)
        XCTAssertNil(router.matchingSpaceID(for: otherOrg, sourceAppBundleID: nil, sourceAppName: "Mail"))

        // Reordering changes which rule wins when both match.
        XCTAssertEqual(router.matchingSpaceID(for: orgRepo, sourceAppBundleID: nil, sourceAppName: "Slack"), workSpace)
        router.move(from: 1, to: 0)
        XCTAssertEqual(router.matchingSpaceID(for: orgRepo, sourceAppBundleID: nil, sourceAppName: "Slack"), personalSpace)
        XCTAssertEqual(router.matchingRule(for: orgRepo, sourceAppBundleID: nil, sourceAppName: "Slack")?.id, router.rules[0].id)

        // Updating trims and persists; blank updates are rejected.
        var edited = router.rules[0]
        edited.hostPattern = "  figma.com "
        edited.spaceID = workSpace
        router.update(edited)
        XCTAssertEqual(router.rules[0].hostPattern, "figma.com")
        XCTAssertEqual(router.rules[0].spaceID, workSpace)

        var invalid = router.rules[0]
        invalid.sourceApp = "   "
        invalid.hostPattern = ""
        router.update(invalid)
        XCTAssertEqual(router.rules[0].hostPattern, "figma.com")
    }

    @MainActor
    func testLinkRouterRoutesToSpaceInSecondaryWindowAndFallsBackToActiveWindow() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-routes-multiwin-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let router = LinkRouter(file: file)

        let mainWin = BrowserState.makeWindow(from: .shared)
        let secondWin = BrowserState.makeWindow(from: mainWin)
        let incognitoWin = BrowserState.makeIncognito()
        defer {
            mainWin.tearDownAll()
            secondWin.tearDownAll()
            incognitoWin.tearDownAll()
        }

        let workSpace = secondWin.addSpace(select: true)
        router.add(LinkRouteRule(sourceApp: "", hostPattern: "figma.com", spaceID: workSpace.id))

        // Matching rule targeting a space in a secondary window routes to that window and space.
        let figmaURL = URL(string: "https://www.figma.com/file/abc")!
        let routed = router.routeDestination(
            for: figmaURL, sourceAppBundleID: nil, sourceAppName: "Slack",
            windows: [mainWin, secondWin, incognitoWin], fallback: mainWin
        )
        XCTAssertTrue(routed.browser === secondWin)
        XCTAssertTrue(routed.space === workSpace)

        // Unmatched links fall back to the preferred normal window (e.g. active window).
        let otherURL = URL(string: "https://example.org/")!
        let fallback = router.routeDestination(
            for: otherURL, sourceAppBundleID: nil, sourceAppName: "Mail",
            windows: [mainWin, secondWin], fallback: secondWin
        )
        XCTAssertTrue(fallback.browser === secondWin)
        XCTAssertNil(fallback.space)

        // Incognito windows are never matched even if passed in the window list.
        let incSpace = incognitoWin.currentSpace
        router.add(LinkRouteRule(sourceApp: "", hostPattern: "secret.example", spaceID: incSpace.id))
        let incRoute = router.routeDestination(
            for: URL(string: "https://secret.example/")!, sourceAppBundleID: nil, sourceAppName: nil,
            windows: [incognitoWin, mainWin], fallback: mainWin
        )
        XCTAssertTrue(incRoute.browser === mainWin)
        XCTAssertNil(incRoute.space)
    }

    @MainActor
    func testImportTargetHonorsExplicitProfileAcrossSpaces() {
        let win = BrowserState.makeWindow(from: .shared)
        defer { win.tearDownAll() }
        let workProfile = win.addProfile()
        workProfile.name = "Work"
        let workSpace = win.addSpace(select: false)
        win.setProfile(workProfile, for: workSpace)

        let target = BrowserImporter.Target(win, profile: workProfile)
        XCTAssertEqual(target.profile.id, workProfile.id)
        XCTAssertEqual(target.vaultProfileID, workProfile.id)
        XCTAssertEqual(target.space?.id, workSpace.id)
    }

    // MARK: - Site Mods

    func testSiteModsBuildsCSSJSAndZappedSelectors() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-sitemods-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = SiteMods(file: file)
        store.upsert(host: "https://www.Example.com/path", css: "body { color: red; }", js: "window.__modRan = true;")
        store.addZappedSelector("#promo-banner", forHost: "example.com")

        let mod = store.mod(forHost: "example.com")
        XCTAssertEqual(mod?.host, "example.com")
        XCTAssertEqual(mod?.zappedSelectors, ["#promo-banner"])
        let script = SiteMods.buildScript(for: mod!)
        XCTAssertTrue(script.contains("#promo-banner"))
        XCTAssertTrue(script.contains("body { color: red; }"))
        XCTAssertTrue(script.contains("window.__modRan = true;"))
    }

    // MARK: - TOTP & Password Health

    func testTOTPRFC6238VectorAndOtpauthParsing() {
        // RFC 6238 SHA1 test secret "12345678901234567890" -> Base32: GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ
        // At t = 59s, 8-digit TOTP SHA1 = 94287082, 6-digit = 287082.
        let uri = "otpauth://totp/Example:alice@example.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=6&period=30&algorithm=SHA1"
        let generated = TOTP.generate(from: uri, at: Date(timeIntervalSince1970: 59))
        XCTAssertEqual(generated?.code, "287082")
        XCTAssertEqual(generated?.formatted, "287 082")
        XCTAssertEqual(generated?.secondsRemaining, 1)
    }

    func testPasswordHealthDetectsWeakReusedAndHTTP() {
        let a = SavedLogin(origin: "https://a.example", username: "u", password: "password123")
        let b = SavedLogin(origin: "https://b.example", username: "u", password: "password123")
        let c = SavedLogin(origin: "http://c.example", username: "u", password: "X9!kL#m2@pQ7$vR4")
        let strong = SavedLogin(origin: "https://d.example", username: "u", password: "W8!zT#n3@bK6$yM5")

        let summary = PasswordHealth.analyze([a, b, c, strong])
        XCTAssertEqual(summary.weakCount, 2)
        XCTAssertEqual(summary.reusedCount, 2)
        XCTAssertEqual(summary.insecureCount, 1)
        XCTAssertEqual(summary.totalAtRisk, 3)
        XCTAssertNil(summary.issuesByLogin[strong.id])
    }

    // MARK: - Netscape cookies.txt import

    func testNetscapeCookiesParser() {
        let future = Int(Date().timeIntervalSince1970) + 3600
        let past = Int(Date().timeIntervalSince1970) - 3600
        let text = """
        # Netscape HTTP Cookie File
        .example.com\tTRUE\t/\tTRUE\t\(future)\tsession\tabc123
        #HttpOnly_.secure.example\tTRUE\t/app\tTRUE\t\(future)\ttoken\txyz789
        .expired.example\tTRUE\t/\tFALSE\t\(past)\told\tdead
        """
        let cookies = BrowserImporter.parseNetscapeCookies(text)
        XCTAssertEqual(cookies.count, 2)
        XCTAssertEqual(cookies[0].name, "session")
        XCTAssertFalse(cookies[0].isHTTPOnly)
        XCTAssertEqual(cookies[1].name, "token")
        XCTAssertTrue(cookies[1].isHTTPOnly)
        XCTAssertNotNil(cookies[0].httpCookie)
        XCTAssertNotNil(cookies[1].httpCookie)
    }

    // MARK: - Incognito extensions opt-in

    func testIncognitoExtensionOptInIsolation() {
        let incognito = BrowserState.makeIncognito()
        let adapter = ExtensionManager.shared.windowAdapter(for: incognito)
        XCTAssertTrue(adapter.browser.isPrivate)

        // Default: no approved extensions -> incognito BrowserState.ext is nil.
        let saved = ExtensionManager.shared.records
        ExtensionManager.shared.records = [
            ExtensionRecord(id: "ext-no", source: .chrome, name: "No", version: "1", enabled: true, allowIncognito: false)
        ]
        defer { ExtensionManager.shared.records = saved }
        XCTAssertFalse(ExtensionManager.shared.hasIncognitoExtensions)
        XCTAssertNil(incognito.ext)
        XCTAssertNil(WebEngine.makeConfiguration(dataStore: .nonPersistent()).webExtensionController)

        // Explicitly approved extension enables private window event delivery.
        ExtensionManager.shared.records.append(
            ExtensionRecord(id: "ext-yes", source: .chrome, name: "Yes", version: "1", enabled: true, allowIncognito: true)
        )
        XCTAssertTrue(ExtensionManager.shared.hasIncognitoExtensions)
        XCTAssertTrue(ExtensionManager.shared.isAllowedInIncognito("ext-yes"))
        XCTAssertFalse(ExtensionManager.shared.isAllowedInIncognito("ext-no"))
        XCTAssertNotNil(incognito.ext)
        XCTAssertTrue(WebEngine.makeConfiguration(dataStore: .nonPersistent()).webExtensionController === ExtensionManager.shared.controller)
    }
}
