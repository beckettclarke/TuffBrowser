import WebKit
import XCTest
@testable import Tuff

/// The colour the Seamless background takes from the top of a page.
final class HeaderColorTests: XCTestCase {
    private let header = "<div style='height:60px;background:rgb(1,2,3)'>Header</div>"

    @MainActor
    func testLoadingBarOverTheHeaderIsLookedPast() async throws {
        // GitHub's: a fixed track with the bar inside it.
        let github = "<div style='position:fixed;top:0;left:0;width:100%;height:2px;z-index:9'><span style='display:block;height:2px;width:90%;background:rgb(31,111,235)'></span></div>"
        // Turbo's: the bar itself is fixed.
        let turbo = "<div style='position:fixed;top:0;left:0;width:90%;height:3px;z-index:9;background:rgb(0,118,255)'></div>"
        for bar in [github, turbo] {
            let color = try await color(of: bar + header)
            XCTAssertEqual(color, "rgb(1, 2, 3)")
        }
    }

    @MainActor
    func testStripeInThePageAndFixedHeaderStillCount() async throws {
        let stripe = try await color(of: "<div style='height:4px;background:rgb(200,0,0)'></div>" + header)
        XCTAssertEqual(stripe, "rgb(200, 0, 0)")
        let fixed = try await color(of: "<div style='position:fixed;top:0;width:100%;height:50px;background:rgb(9,9,9)'></div>" + header)
        XCTAssertEqual(fixed, "rgb(9, 9, 9)")
    }

    @MainActor
    private func color(of body: String) async throws -> String? {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.loadHTMLString("<!doctype html><body style='margin:0;background:rgb(250,250,250)'>\(body)<i id='end'></i></body>", baseURL: nil)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let ready = try? await view.evaluateJavaScript("!!document.getElementById('end')") as? Bool, ready { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        return try await view.evaluateJavaScript(Tab.headerColorScript) as? String
    }
}
