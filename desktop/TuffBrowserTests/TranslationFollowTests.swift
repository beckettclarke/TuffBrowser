import XCTest
@testable import Tuff

final class TranslationFollowTests: XCTestCase {
    /// After "Use Google" on one page, the tab's next pages go to Google without asking only on
    /// the same site, and never in Incognito. This Mac's engine always follows along.
    func testGoogleTranslationFollowsOnlyWithinTheSiteOutsideIncognito() {
        let site = Tab.translationSite(URL(string: "https://news.example.co.uk/a"))
        XCTAssertEqual(site, "example.co.uk")
        let same = URL(string: "https://www.example.co.uk/b")
        let other = URL(string: "https://other.example/c")
        XCTAssertTrue(Tab.mayFollow(.google, from: site, to: same, incognito: false))
        XCTAssertFalse(Tab.mayFollow(.google, from: site, to: other, incognito: false))
        XCTAssertFalse(Tab.mayFollow(.google, from: site, to: same, incognito: true))
        XCTAssertFalse(Tab.mayFollow(.google, from: nil, to: same, incognito: false))
        XCTAssertFalse(Tab.mayFollow(.google, from: "github.io", to: URL(string: "https://alice.github.io"), incognito: false))
        XCTAssertTrue(Tab.mayFollow(.device, from: site, to: other, incognito: true))
    }
}
