import XCTest
@testable import Tuff

final class HistorySearchTests: XCTestCase {
    private let profile = UUID()
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID()).json")

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
        super.tearDown()
    }

    private func page(_ address: String, _ title: String, visits: Int = 1, owner: UUID? = nil) -> HistoryEntry {
        HistoryEntry(url: URL(string: "https://" + address)!, title: title,
                     lastVisit: Date(timeIntervalSince1970: 1000), visits: visits, profileID: owner ?? profile)
    }

    private func history(_ pages: [HistoryEntry], limit: Int = 20000) throws -> HistoryStore {
        try JSONEncoder().encode(pages).write(to: file)
        return HistoryStore(file: file, loadInBackground: false, limit: limit)
    }

    func testExtendingSearchPromotesHiddenMatchesAndPreservesTies() throws {
        let popular = page("paper.test", "Paper", visits: 20)
        let tied = (0..<8).map { page("site.test/\($0)", "Papyrus") }
        let path = page("site.test/papyrus", "")
        let store = try history([popular, path] + tied)
        let order = store.entries(profileID: profile).filter { $0.title == "Papyrus" }.map(\.url)

        XCTAssertEqual(store.search(" PAP ", limit: 1, profileID: profile).map(\.url), [popular.url])
        XCTAssertEqual(store.search("papy", limit: 3, profileID: profile).map(\.url), Array(order.suffix(3)))
        XCTAssertEqual(store.search("papyrus", limit: 12, profileID: profile).map(\.url), order + [path.url])
        XCTAssertEqual(store.search("paper", profileID: profile).map(\.url), [popular.url])
    }

    func testBroadSearchDoesNotReuseAPartialList() throws {
        let pages = (0..<4100).map { page("site.test/\($0)", "Row \($0)!") }
        let store = try history(pages)
        let last = try XCTUnwrap(store.entries(profileID: profile).last)
        _ = store.search("row", profileID: profile)
        XCTAssertEqual(store.search(last.title, profileID: profile).map(\.url), [last.url])
    }

    func testSearchRechecksUnicodeAndProfileChanges() throws {
        let other = UUID()
        // The Kelvin sign only folds to ASCII k in ByteNeedle's Unicode mode.
        let kelvin = page("one.test", "Ké")
        let second = page("two.test", "Kelp", owner: other)
        let store = try history([kelvin, second])
        XCTAssertTrue(store.search("k", profileID: profile).isEmpty)
        XCTAssertEqual(store.search("ké", profileID: profile).map(\.url), [kelvin.url])
        XCTAssertTrue(store.search("ke", profileID: profile).isEmpty)
        XCTAssertEqual(store.search("kel", profileID: other).map(\.url), [second.url])
        XCTAssertTrue(store.search("kelp", profileID: profile).isEmpty)
    }

    func testSearchReflectsEditsDeletionsAndTrimming() throws {
        let first = page("one.test", "Original")
        var newer = page("two.test", "Second")
        newer.lastVisit = first.lastVisit.addingTimeInterval(60)
        let store = try history([first, newer], limit: 1)
        defer { store.saveNow(synchronously: true) }

        XCTAssertTrue(store.search("ren", profileID: profile).isEmpty)
        store.updateTitle(url: first.url, title: "Renamed", profileID: profile)
        XCTAssertEqual(store.search("rena", profileID: profile).map(\.url), [first.url])
        store.saveNow(synchronously: true)
        XCTAssertTrue(store.search("renam", profileID: profile).isEmpty)
        XCTAssertEqual(store.search("seco", profileID: profile).map(\.url), [newer.url])
        store.deleteUrl(newer.url, profileID: profile)
        XCTAssertTrue(store.search("second", profileID: profile).isEmpty)
    }
}
