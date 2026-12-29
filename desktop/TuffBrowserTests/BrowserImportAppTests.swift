import XCTest
@testable import Tuff

/// Importing into the Mac app: its key derivation, its unzipping, and where what was read ends up. Reading other
/// browsers' files is tested in `BrowserImportTests`, which also runs on Windows.
final class BrowserImportAppTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    func testAZippedExportIsRead() throws {
        let dir = folder.appending(path: "Safari Export")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "url,username,password\nhttps://example.com/,ada,secret".write(to: dir.appending(path: "Passwords.csv"), atomically: true, encoding: .utf8)
        let zip = folder.appending(path: "Safari Export.zip")
        try Zip.compress(dir, to: zip)
        XCTAssertEqual(try BrowserImporter.readExport(zip).logins?.map(\.password), ["secret"])
    }

    func testChromiumKeyMatchesKnownDerivation() throws {
        // PBKDF2-HMAC-SHA1(password, "saltysalt", 1003 rounds, 16 bytes), as worked out by
        // Python's hashlib.pbkdf2_hmac.
        let key = ChromiumKey(password: Data("peanuts".utf8))
        XCTAssertEqual(key.key.map { String(format: "%02x", $0) }.joined(), "d9a09d499b4e1b7461f28e67972c6dbd")
        let blob = try XCTUnwrap(key.encrypt(Data("hello".utf8)))
        XCTAssertTrue(blob.starts(with: Data("v10".utf8)))
        XCTAssertEqual(key.decrypt(blob), Data("hello".utf8))
        XCTAssertNil(ChromiumKey(password: Data("other".utf8)).decrypt(blob), "the wrong key doesn't give garbage")
        XCTAssertEqual(key.decrypt(Data("plain".utf8)), Data("plain".utf8), "values from before encryption stay as they are")
    }

    @MainActor
    func testOpenTabsGoIntoTheSpace() throws {
        func tab(_ title: String) -> ImportedTab { ImportedTab(title: title, url: URL(string: "https://\(title.filter(\.isLetter)).example/\(title.last!)")!) }
        let open = ImportedOpenTabs(
            pinned: [tab("Mail")],
            groups: [ImportedTabGroup(title: "Research", color: "purple", collapsed: true, tabs: [tab("Doc 1"), tab("Doc 2")])],
            tabs: [tab("A")]
        )
        let space = Space(name: "Test", icon: "star.fill", colorHex: "#111827", profileID: UUID())
        space.tabs = [Tab(url: URL(string: "https://already.example/")!)]
        let make = { (t: ImportedTab, pinned: Bool) in Tab(url: t.url, title: t.title, homeURL: pinned ? t.url : nil) }
        let added = BrowserImporter.addOpenTabs(open, to: space, newTabsAtTop: false, make: make)
        XCTAssertEqual(added.tabs, 4)
        XCTAssertEqual(added.groups, 1)
        XCTAssertEqual(space.pinned.map(\.title), ["Mail"])
        XCTAssertEqual(space.folders.map(\.name), ["Research"])
        XCTAssertEqual(space.folders.first?.color, "purple")
        XCTAssertEqual(space.folders.first?.isOpen, false)
        XCTAssertEqual(space.folders.first?.tabs.map(\.title), ["Doc 1", "Doc 2"])
        XCTAssertEqual(space.tabs.map(\.title), ["", "A"], "the rest go in the tab list")
        XCTAssertNil(space.tabs.last?.homeURL, "a loose tab has no home page")

        var equivalent = open
        equivalent.tabs.append(ImportedTab(title: "Also A", url: URL(string: "http://www.a.example/A/#title")!))
        let again = BrowserImporter.addOpenTabs(equivalent, to: space, newTabsAtTop: false, make: make)
        XCTAssertEqual(again.tabs, 0, "importing twice adds nothing")
        XCTAssertEqual(space.folders.count, 1)

        let research = try XCTUnwrap(space.folders.first)
        let nested = Folder(name: "Notes")
        nested.tabs = [make(tab("Draft"), true)]
        research.items.insert(.folder(nested), at: 1)
        var more = open
        more.groups[0].tabs.append(tab("Doc 3"))
        _ = BrowserImporter.addOpenTabs(more, to: space, newTabsAtTop: false, make: make)
        XCTAssertEqual(research.allTabs.map(\.title), ["Doc 1", "Draft", "Doc 2", "Doc 3"])
        XCTAssertTrue(research.items[1].folder === nested)
    }

    @MainActor
    func testATabGroupsColourDecidesItsFolder() {
        func group(_ color: String, _ page: String) -> ImportedOpenTabs {
            ImportedOpenTabs(groups: [ImportedTabGroup(title: "Work", color: color, collapsed: false,
                                                       tabs: [ImportedTab(title: page, url: URL(string: "https://\(page).example/")!)])])
        }
        let space = Space(name: "Test", icon: "star.fill", colorHex: "#111827", profileID: UUID())
        space.pinnedItems = [.folder(Folder(name: "Work", isOpen: true))]
        let make = { (t: ImportedTab, pinned: Bool) in Tab(url: t.url, title: t.title, homeURL: pinned ? t.url : nil) }
        for (color, page) in [("blue", "a"), ("red", "b"), ("blue", "c")] {
            _ = BrowserImporter.addOpenTabs(group(color, page), to: space, newTabsAtTop: false, make: make)
        }
        XCTAssertEqual(space.folders.map(\.color), ["blue", "red"], "a folder with no colour takes the group's; another colour is another folder")
        XCTAssertEqual(space.folders.map { $0.tabs.map(\.title) }, [["a", "c"], ["b"]])
    }

    @MainActor
    func testAnImportStaysWithTheProfileItStartedIn() {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let personal = Profile(name: "Personal", icon: "person", usesSharedStore: true)
        let work = Profile(name: "Work", icon: "briefcase", usesSharedStore: true)
        window.profiles = [personal, work]
        let home = Space(name: "Home", icon: "house", colorHex: "#111827", profileID: personal.id)
        window.spaces = [home, Space(name: "Work", icon: "briefcase", colorHex: "#123456", profileID: work.id)]
        window.currentSpaceIndex = 0
        XCTAssertTrue(window.currentProfile === personal)
        let target = BrowserImporter.Target(window)

        // The user switches to the other profile's space while the import reads.
        window.currentSpaceIndex = 1
        XCTAssertTrue(window.currentProfile === work)

        var bundle = ImportBundle()
        bundle.layout = ImportedLayout(favorites: [ImportedTab(title: "Mail", url: URL(string: "https://mail.example/")!)])
        bundle.openTabs = ImportedOpenTabs(tabs: [ImportedTab(title: "Docs", url: URL(string: "https://docs.example/")!)])
        _ = BrowserImporter.apply(bundle, to: window, target: target)

        XCTAssertEqual(personal.favorites.map(\.title), ["Mail"])
        XCTAssertTrue(work.favorites.isEmpty)
        XCTAssertEqual(home.tabs.map(\.title), ["Docs"])
        XCTAssertTrue(window.spaces[1].tabs.isEmpty)
    }

    @MainActor
    func testDeletingDestinationStopsEntireImportBeforeWriting() async throws {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let home = Profile(name: "Personal", icon: "person")
        let work = Profile(name: "Work", icon: "briefcase")
        window.profiles = [home, work]
        window.currentSpace.profileID = home.id
        let target = BrowserImporter.Target(window, profile: work)
        // A replacement with the same name must not inherit the pending import.
        window.profiles = [home, Profile(name: "Work", icon: "briefcase")]
        let csv = folder.appendingPathComponent("logins.csv")
        try "url,username,password\nhttps://work.example/,tester,fixture"
            .write(to: csv, atomically: true, encoding: .utf8)
        let outcome = await BrowserImporter.runExport(csv, into: window, target: target)
        XCTAssertEqual(outcome, .failed(BrowserImporter.destinationGone, needsAccess: false))
        let tabs = ImportedOpenTabs(tabs: [.init(title: "Work", url: URL(string: "https://work.example/")!)])
        XCTAssertNil(BrowserImporter.apply(ImportBundle(openTabs: tabs), to: window, target: target))
        XCTAssertTrue(window.allTabs.isEmpty)
        let added = await BrowserImporter.applyCookies([], to: target, in: window)
        XCTAssertNil(added)
    }

    @MainActor
    func testOpenTabsForAProfileWithNoSpaceGetASpaceOfItsOwn() {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let personal = Profile(name: "Personal", icon: "person", usesSharedStore: true)
        let work = Profile(name: "Work", icon: "briefcase", usesSharedStore: true)
        window.profiles = [personal, work]
        let home = Space(name: "Home", icon: "house", colorHex: "#111827", profileID: personal.id)
        window.spaces = [home]
        window.currentSpaceIndex = 0
        let target = BrowserImporter.Target(window, profile: work)
        XCTAssertNil(target.space, "the Work profile has no space here")

        var bundle = ImportBundle()
        bundle.openTabs = ImportedOpenTabs(tabs: [ImportedTab(title: "Docs", url: URL(string: "https://docs.example/")!)])
        _ = BrowserImporter.apply(bundle, to: window, target: target)

        XCTAssertTrue(home.tabs.isEmpty, "nothing lands in another profile's space")
        let made = window.spaces.filter { $0.profileID == work.id }
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made.first?.tabs.map(\.title), ["Docs"])
    }

    // MARK: Several profiles at once

    /// A Chrome with two profiles called Work and one, never used, called School; each Work has a tab open.
    private func fakeChrome(kinds: [ImportKind]) throws -> BrowserSource {
        let names = ["Default": "Work", "Profile 1": "Work", "Profile 2": "School"]
        for (index, dir) in names.keys.sorted().enumerated() {
            let sessions = folder.appending(path: "\(dir)/Sessions")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            guard dir != "Profile 2" else { continue }
            func le(_ values: Int32...) -> [UInt8] { values.flatMap { v in (0..<4).map { UInt8(UInt32(bitPattern: v) >> (8 * $0) & 0xFF) } } }
            var page = ChromiumSession.PickleWriter()
            page.int32(1); page.int32(0); page.string("https://site\(index).example/"); page.string16("Tab \(index)"); page.string(""); page.int32(0)
            try ChromiumSession.file([(0, le(1, 1)), (6, page.bytes)]).write(to: sessions.appending(path: "Session_13380000000000000"))
        }
        let state = ["profile": ["info_cache": names.mapValues { ["name": $0] }]]
        try JSONSerialization.data(withJSONObject: state).write(to: folder.appending(path: "Local State"))
        return BrowserSource(id: "fake", name: "Fake", engine: .chromium, root: folder, bundleIDs: [], kinds: kinds)
    }

    @MainActor
    func testSeveralProfilesEachGetTheirOwnProfileAndSpace() async throws {
        let source = try fakeChrome(kinds: [.bookmarks, .tabs])
        let all = BrowserImporter.profiles(for: source)
        XCTAssertEqual(all.map(\.dir.lastPathComponent), ["Default", "Profile 2", "Profile 1"])
        let window = BrowserState.makeWindow(from: .shared)
        let before = BrowserState.shared.profiles
        defer {
            window.tearDownAll()
            BrowserState.shared.profiles = before
        }
        let home = Profile(name: "Personal", icon: "person")
        window.profiles = [home]
        window.currentSpace.profileID = home.id

        var heard: [String] = []
        let outcome = await BrowserImporter.run(source, profiles: all, of: all, kinds: [.bookmarks, .tabs], into: window) { name, number in
            heard.append("\(number) \(name)")
        }
        guard case .done(let text) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(text.contains("2 open tabs"), text)
        XCTAssertEqual(heard, ["1 Work", "2 School", "3 Work 2"])
        XCTAssertEqual(window.profiles.map(\.name), ["Personal", "Work", "School", "Work 2"])
        XCTAssertEqual(Set(window.profiles.map { ObjectIdentifier($0.dataStore) }).count, 4, "each keeps its own sign-ins")
        XCTAssertTrue(window.currentProfile === home, "the import doesn't move you")
        XCTAssertTrue(window.currentSpace.tabs.isEmpty)
        func tabs(_ name: String) -> [[String]] {
            let id = window.profiles.first { $0.name == name }?.id
            return window.spaces.filter { $0.profileID == id && $0.name == name }.map { $0.tabs.map(\.title) }
        }
        XCTAssertEqual(tabs("Work"), [["Tab 0"]])
        XCTAssertEqual(tabs("Work 2"), [["Tab 1"]])
        XCTAssertEqual(tabs("School"), [[]], "one with no tabs still gets a space")

        // Again, without the first: it still goes where it went before, and nothing doubles.
        _ = await BrowserImporter.run(source, profiles: Array(all.dropFirst()), of: all, kinds: [.bookmarks, .tabs], into: window)
        XCTAssertEqual(window.profiles.count, 4)
        XCTAssertEqual(window.spaces.count, 4)
        XCTAssertEqual(tabs("Work 2"), [["Tab 1"]])
    }

    @MainActor
    func testTheKeychainIsAskedOnceForSeveralProfiles() async throws {
        let source = try fakeChrome(kinds: [.cookies, .passwords])
        let all = BrowserImporter.profiles(for: source)
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let before = window.profiles.count
        var asked = 0
        let keys = ChromiumKeyCache { _ in asked += 1; throw ImportProblem.keychainDenied }
        let outcome = await BrowserImporter.run(source, profiles: all, of: all, kinds: [.cookies, .passwords], into: window, keys: keys)
        XCTAssertEqual(asked, 1, "and a refusal isn't asked about again")
        guard case .failed(let text, _) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(text.components(separatedBy: "didn’t hand over").count, 2, "said once: \(text)")
        XCTAssertEqual(window.profiles.count, before, "nothing read, so no empty profiles")
    }
}
