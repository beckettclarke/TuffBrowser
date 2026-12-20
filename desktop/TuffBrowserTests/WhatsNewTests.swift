import XCTest
@testable import Tuff

final class WhatsNewTests: XCTestCase {
    func testVersionsCompareByTheirNumbers() {
        XCTAssertTrue(WhatsNew.isOlder("0.6.1", than: "1.0.0"))
        XCTAssertTrue(WhatsNew.isOlder("0.10.0", than: "1.0.0"))
        XCTAssertTrue(WhatsNew.isOlder("0.9", than: "0.10"))
        XCTAssertFalse(WhatsNew.isOlder("1.0", than: "1.0.0"))
        XCTAssertFalse(WhatsNew.isOlder("1.0.0", than: "1.0.0"))
        XCTAssertFalse(WhatsNew.isOlder("1.0.1", than: "1.0.0"))
        XCTAssertFalse(WhatsNew.isOlder("2.0.0", than: "1.0.0"))
    }

    func testANightlyCountsAsItsRelease() {
        XCTAssertFalse(WhatsNew.isOlder("1.0.0-nightly.20261220", than: "1.0.0"))
        XCTAssertTrue(WhatsNew.isOlder("0.7.0-nightly.20261101", than: "1.0.0"))
    }
}
