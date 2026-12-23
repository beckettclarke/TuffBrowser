import XCTest
@testable import Tuff

/// The bookmark tests that need the Mac app itself. The rest also run on tuff-core (core/Tests).
final class BookmarkAppTests: XCTestCase {
    private var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarks-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
    }

    func testWhatCanBeSaved() {
        XCTAssertTrue(Bookmark.canSave(URL(string: "https://example.com")))
        XCTAssertFalse(Bookmark.canSave(URL(string: "about:blank")))
        XCTAssertFalse(Bookmark.canSave(nil))
    }
}
