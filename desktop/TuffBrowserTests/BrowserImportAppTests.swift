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

        let again = BrowserImporter.addOpenTabs(open, to: space, newTabsAtTop: false, make: make)
        XCTAssertEqual(again.tabs, 0, "importing twice adds nothing")
        XCTAssertEqual(space.folders.count, 1)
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
}
