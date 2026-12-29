import XCTest
@testable import Tuff

final class HistoryHostCompletionTests: XCTestCase {
    private let profile = UUID()
    private let other = UUID()
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID()).json")

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
        super.tearDown()
    }

    private func page(_ address: String, _ visits: Int, in owner: UUID? = nil) -> HistoryEntry {
        HistoryEntry(url: URL(string: "https://" + address)!, title: "", lastVisit: Date(),
                     visits: visits, profileID: owner)
    }

    func testCompletionRanksCombinedVisitsWithinOneProfile() throws {
        let pages = [
            page("alpha.test", 5, in: profile),
            page("www.alpine.test/one", 3, in: profile),
            page("alpine.test/two", 2, in: profile),
            page("alpha.test.uk", 1, in: profile),
            page("alpine.test/two", 20, in: other)
        ]
        try JSONEncoder().encode(pages).write(to: file)
        let store = HistoryStore(file: file, loadInBackground: false)
        defer { store.saveNow(synchronously: true) }
        XCTAssertEqual(store.hostCompletion(for: "AL", profileID: profile), "alpha.test")
        XCTAssertEqual(store.hostCompletion(for: "alpha.test", profileID: profile), "alpha.test.uk")
        XCTAssertEqual(store.hostCompletion(for: "al", profileID: other), "alpine.test")

        store.merge([page("alpine.test/two", 3)], profileID: profile)
        XCTAssertEqual(store.hostCompletion(for: "al", profileID: profile), "alpine.test")
        store.delete([pages[1].url], profileID: profile)
        XCTAssertEqual(store.hostCompletion(for: "al", profileID: profile), "alpha.test")
        store.moveAll(from: other, to: profile)
        XCTAssertNil(store.hostCompletion(for: "al", profileID: other))
        XCTAssertEqual(store.hostCompletion(for: "al", profileID: profile), "alpine.test")
        store.deleteUrl(pages[2].url, profileID: profile)
        XCTAssertEqual(store.hostCompletion(for: "al", profileID: profile), "alpha.test")
    }

    func testCompletionUsesWholeCharactersAfterLegacyAdoption() throws {
        // Percent encoding keeps Unicode in displayHost instead of converting to Punycode.
        let pages = [page("%C3%A9cole.test", 3), page("%CC%81abc.test", 1)]
        try JSONEncoder().encode(pages).write(to: file)
        let store = HistoryStore(file: file, loadInBackground: false)
        defer { store.saveNow(synchronously: true) }
        store.adoptLegacyEntries(profileID: profile)
        XCTAssertEqual(store.hostCompletion(for: "E\u{301}c", profileID: profile), "école.test")
        XCTAssertNil(store.hostCompletion(for: "e", profileID: profile))
        XCTAssertNil(store.hostCompletion(for: "e\u{301}cole.test", profileID: profile))
        XCTAssertNil(store.hostCompletion(for: "\u{301}", profileID: profile))
    }

    func testPartialDeletionsChangeWhichHostWins() {
        let store = HistoryStore(file: file, loadInBackground: false)
        defer { store.saveNow(synchronously: true) }
        var alpine = page("alpine.test", 3)
        alpine.visitDates = [1, 2, 3].map { Date(timeIntervalSince1970: $0) }
        alpine.lastVisit = alpine.visitDates.last!
        var alpha = page("alpha.test", 2)
        alpha.visitDates = [4, 5].map { Date(timeIntervalSince1970: $0) }
        alpha.lastVisit = alpha.visitDates.last!
        store.merge([alpha, alpine], profileID: profile)
        XCTAssertEqual(store.hostCompletion(for: "al", profileID: profile), "alpine.test")
        store.deleteVisit(url: alpine.url, at: 1000, profileID: profile)
        XCTAssertEqual(store.hostCompletion(for: "al", profileID: profile), "alpha.test")
        store.deleteRange(startTime: 4000, endTime: 4000, profileID: profile)
        XCTAssertEqual(store.hostCompletion(for: "al", profileID: profile), "alpine.test")
    }
}
