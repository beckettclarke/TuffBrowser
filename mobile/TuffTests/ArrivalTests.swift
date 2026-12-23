import XCTest
@testable import Tuff

@MainActor
final class ArrivalTests: XCTestCase {
    func testLinksSayWhatTheyWere() throws {
        let page = try XCTUnwrap(URL(string: "https://example.com/a?b=c&d=é#e"))
        for arrival in [Arrival.open(page), .search("cats & dogs?"), .newTab, .incognito] {
            XCTAssertEqual(try Arrival(link: XCTUnwrap(arrival.link)), arrival)
        }
        XCTAssertEqual(Arrival(link: page), .open(page))
    }

    /// Any website can link to Tuff.
    func testLinksCannotDoWhatTheyShouldNot() {
        XCTAssertNil(Arrival.voice.link)
        for link in ["open?url=javascript:alert(1)", "open?url=file:///etc/hosts", "voice", "search", "elsewhere"] {
            XCTAssertNil(Arrival(link: URL(string: Arrival.scheme + "://" + link)!), link)
        }
        XCTAssertNil(Arrival(link: URL(string: "mailto:a@example.com")!))
    }

    /// Something from another app shows over the private tabs and the tab view, as an ordinary tab.
    func testAPageFromElsewhereIsNeverPrivate() {
        let browser = Browser()
        browser.setIncognito(true)
        browser.receive(.open(URL(string: "about:blank")!))
        XCTAssertFalse(browser.isIncognito)
        XCTAssertEqual(browser.selectedTab?.url?.absoluteString, "about:blank")
        browser.receive(.incognito)
        XCTAssertTrue(browser.isIncognito)
    }
}
