import WebKit
import XCTest
@testable import Tuff

@MainActor
final class WebStackTests: XCTestCase {
    /// Each tab's card has a host of its own, which has no size when the page is put in it. A page that is told it is 0 × 0 loses its scroll position.
    func testAPageKeepsItsSizeUntilItsNewHostHasOne() {
        let page = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let host = WebStackView(frame: .zero)
        host.show(page, animated: false)
        XCTAssertTrue(page.superview === host)
        XCTAssertEqual(page.frame.size, NSSize(width: 800, height: 600))

        host.setFrameSize(NSSize(width: 1000, height: 700))
        XCTAssertEqual(page.frame, NSRect(x: 0, y: 0, width: 1000, height: 700))

        host.setFrameSize(NSSize(width: 900, height: 650))
        XCTAssertEqual(page.frame, NSRect(x: 0, y: 0, width: 900, height: 650))
    }
}
