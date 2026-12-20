import XCTest
@testable import Tuff

/// The bookmark store: finding pages, moving things around the tree, and saving.
final class BookmarkTests: XCTestCase {
    private var file: URL!
    private let profile = UUID()

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarks-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
    }

    func testAddFindAndSearch() {
        let store = BookmarkStore(file: file)
        store.add(url: URL(string: "https://example.com/")!, title: "Example", profile: profile)
        store.add(url: URL(string: "https://swift.org/docs")!, title: "Swift Docs", profile: profile)
        XCTAssertNotNil(store.bookmark(for: URL(string: "https://example.com")!, profile: profile))
        XCTAssertNil(store.bookmark(for: URL(string: "https://example.com")!, profile: UUID()))
        XCTAssertEqual(store.search("swift doc", limit: 5, profile: profile).map(\.title), ["Swift Docs"])
        XCTAssertTrue(store.search("nothing", limit: 5, profile: profile).isEmpty)
    }

    func testMatchingKeepsPathCase() {
        let store = BookmarkStore(file: file)
        store.add(url: URL(string: "https://en.wikipedia.org/wiki/Apple")!, title: "Apple", profile: profile)
        XCTAssertNotNil(store.bookmark(for: URL(string: "HTTPS://EN.Wikipedia.org/wiki/Apple/")!, profile: profile))
        XCTAssertNil(store.bookmark(for: URL(string: "https://en.wikipedia.org/wiki/apple")!, profile: profile))
        XCTAssertNotEqual(Bookmark.matchKey(URL(string: "https://x.com/?q=A")!), Bookmark.matchKey(URL(string: "https://x.com/?q=a")!))
    }

    func testMoveReorderAndIntoFolders() {
        let store = BookmarkStore(file: file)
        let a = store.add(url: URL(string: "https://a.example")!, title: "A", profile: profile)
        let b = store.add(url: URL(string: "https://b.example")!, title: "B", profile: profile)
        let folder = store.addFolder(named: "F", profile: profile)
        let inner = store.addFolder(named: "Inner", profile: profile)

        store.move(b.id, into: nil, at: 0, profile: profile)
        XCTAssertEqual(store.items(for: profile).map(\.title), ["B", "A", "F", "Inner"])

        store.move(a.id, into: folder.id, at: nil, profile: profile)
        store.move(inner.id, into: folder.id, at: nil, profile: profile)
        XCTAssertEqual(store.items(for: profile).map(\.title), ["B", "F"])
        XCTAssertEqual(store.bookmark(withID: folder.id, profile: profile)?.children.map(\.title), ["A", "Inner"])

        // A folder can't go inside itself or a folder within it.
        store.move(folder.id, into: inner.id, at: nil, profile: profile)
        store.move(folder.id, into: folder.id, at: nil, profile: profile)
        XCTAssertEqual(store.items(for: profile).map(\.title), ["B", "F"])
        // Nor into a page.
        store.move(a.id, into: b.id, at: nil, profile: profile)
        XCTAssertEqual(store.bookmark(withID: folder.id, profile: profile)?.children.count, 2)

        XCTAssertEqual(store.bookmark(withID: folder.id, profile: profile)?.pages.map(\.title), ["A"])
        store.remove(folder.id, profile: profile)
        XCTAssertEqual(store.items(for: profile).map(\.title), ["B"])
    }

    func testUpdateAndSaveRoundTrip() {
        let store = BookmarkStore(file: file)
        let page = store.add(url: URL(string: "https://a.example")!, title: "A", profile: profile)
        store.update(page.id, title: "  Renamed ", url: URL(string: "https://b.example")!, profile: profile)
        let other = UUID()
        store.add(url: URL(string: "https://c.example")!, title: "C", profile: other)
        store.moveAll(from: other, to: profile)
        store.saveNow(synchronously: true)

        let reloaded = BookmarkStore(file: file)
        XCTAssertEqual(reloaded.items(for: profile).map(\.title), ["Renamed", "C"])
        XCTAssertEqual(reloaded.items(for: profile).first?.url, URL(string: "https://b.example"))
        XCTAssertTrue(reloaded.items(for: other).isEmpty)
    }

    func testSharingBetweenProfiles() {
        let store = BookmarkStore(file: file)
        let other = UUID()
        let a = store.add(url: URL(string: "https://a.example")!, title: "A", profile: profile)
        let work = store.addFolder(named: "Work", profile: profile)
        store.add(url: URL(string: "https://w1.example")!, title: "W1", profile: profile, into: work.id)
        store.add(url: URL(string: "https://a.example/")!, title: "A again", profile: other)
        let otherWork = store.addFolder(named: "work", profile: other)
        store.add(url: URL(string: "https://w2.example")!, title: "W2", profile: other, into: otherWork.id)
        store.add(url: URL(string: "https://b.example")!, title: "B", profile: other)
        XCTAssertEqual(store.profilesWithBookmarks(among: [profile, other]), 2)

        // On: one set, the first profile's as it was, the other's pages added once, folders joined.
        store.setShared(true, profiles: [profile, other])
        XCTAssertTrue(store.isShared)
        XCTAssertEqual(store.items(for: profile).map(\.title), ["A", "Work", "B"])
        XCTAssertEqual(store.items(for: other), store.items(for: profile))
        XCTAssertEqual(store.items(for: profile)[1].children.map(\.title), ["W1", "W2"])
        XCTAssertEqual(store.items(for: profile).first?.id, a.id)

        // A change in one profile shows in every other, even one made later.
        let later = UUID()
        store.add(url: URL(string: "https://c.example")!, title: "C", profile: other)
        XCTAssertNotNil(store.bookmark(for: URL(string: "https://c.example")!, profile: later))
        XCTAssertEqual(store.search("c.example", limit: 5, profile: profile).map(\.title), ["C"])
        store.moveAll(from: other, to: profile)
        XCTAssertEqual(store.items(for: later).count, 4)

        store.saveNow(synchronously: true)
        let reloaded = BookmarkStore(file: file)
        XCTAssertTrue(reloaded.isShared)
        XCTAssertEqual(reloaded.items(for: UUID()).map(\.title), ["A", "Work", "B", "C"])

        // Off: each profile keeps its own copy, changed on its own from then on.
        reloaded.setShared(false, profiles: [profile, other])
        XCTAssertFalse(reloaded.isShared)
        reloaded.remove(a.id, profile: other)
        XCTAssertEqual(reloaded.items(for: profile).map(\.title), ["A", "Work", "B", "C"])
        XCTAssertEqual(reloaded.items(for: other).map(\.title), ["Work", "B", "C"])

        // On again: the copies don't come back twice, and no two bookmarks share an ID.
        reloaded.update(reloaded.items(for: other)[0].id, title: "Job", url: nil, profile: other)
        reloaded.setShared(true, profiles: [profile, other])
        let titles = reloaded.items(for: profile).map(\.title)
        XCTAssertEqual(titles, ["A", "Work", "B", "C"])
        func ids(_ items: [Bookmark]) -> [UUID] { items.flatMap { [$0.id] + ids($0.children) } }
        let all = ids(reloaded.items(for: profile))
        XCTAssertEqual(Set(all).count, all.count)
    }

    func testWhatCanBeSaved() {
        XCTAssertTrue(Bookmark.canSave(URL(string: "https://example.com")))
        XCTAssertFalse(Bookmark.canSave(URL(string: "about:blank")))
        XCTAssertFalse(Bookmark.canSave(nil))
    }

    func testAFailedSaveIsTriedAgain() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("bookmarks.json")
        let store = BookmarkStore(file: file)
        store.add(url: URL(string: "https://example.com/")!, title: "Example", profile: profile)
        // The folder isn't there, so the write fails.
        store.saveNow(synchronously: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        // Once it can be written, the next save (a retry, or the one at quit) writes it.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store.saveNow(synchronously: true)
        let saved = try JSONDecoder().decode([String: [Bookmark]].self, from: Data(contentsOf: file))
        XCTAssertEqual(saved[profile.uuidString]?.map(\.title), ["Example"])
    }
}
