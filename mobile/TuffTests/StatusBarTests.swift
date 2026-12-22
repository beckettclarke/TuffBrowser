import SwiftUI
import XCTest
@testable import Tuff

@MainActor
final class StatusBarTests: XCTestCase {
    /// The icons follow what's behind them: the page's strip, or the black around it while searching.
    func testIconsFollowWhatIsBehindThem() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = Browser()
        let tab = browser.newTab(url: nil)
        tab.topColor = .white
        let root = RootController(browser: browser)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func expect(_ style: UIStatusBarStyle, _ when: String) async throws {
            for _ in 0..<40 where root.preferredStatusBarStyle != style { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(root.preferredStatusBarStyle, style, when)
        }
        try await expect(.darkContent, "white page")
        browser.openSearch()
        try await expect(.lightContent, "search open")
        browser.closeSearch()
        try await expect(.darkContent, "search closed")
        for _ in 0..<60 where browser.search != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(browser.search, "the panel is gone once it has landed")
        tab.topColor = .black
        try await expect(.lightContent, "black page")
    }
}
