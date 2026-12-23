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
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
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
        browser.closePanel()
        try await expect(.darkContent, "search closed")
        for _ in 0..<60 where browser.panelOnScreen { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(browser.panelOnScreen, "the panel is gone once it has landed")
        tab.topColor = .black
        try await expect(.lightContent, "black page")
        // Wide, they're over the window's own surface.
        browser.setIncognito(true)
        window.frame.size.width = 1200
        for _ in 0..<40 where !browser.isWide { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(browser.isWide)
        try await expect(.lightContent, "private tabs, wide")
    }
}
