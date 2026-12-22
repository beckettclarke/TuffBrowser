import SwiftUI
import XCTest
@testable import Tuff

@MainActor
final class PanelInterruptionTests: XCTestCase {
    /// While the search panel falls, a touch where the bar's + or ^ will land does what they do.
    func testTheBarsButtonsWorkWhileTheSearchPanelCloses() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = Browser()
        browser.newTab(url: URL(string: "about:blank"))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(0.8))
        let plus = try XCTUnwrap(browser.plusFrame)
        let panel = try XCTUnwrap(browser.searchPanel)

        func touchWhileFalling(_ point: CGPoint) async throws {
            browser.openSearch()
            try await Task.sleep(for: .seconds(0.6))
            browser.closeSearch()
            try await Task.sleep(for: .milliseconds(80))
            let hit = try XCTUnwrap(panel.view.hitTest(panel.view.convert(point, from: window), with: nil))
            hit.touchesBegan([], with: nil)
        }
        try await touchWhileFalling(CGPoint(x: plus.midX, y: plus.midY))
        XCTAssertTrue(browser.searchShown)
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertNotNil(browser.search, "the close it interrupted mustn't take it away afterwards")
        browser.closeSearch()
        try await Task.sleep(for: .seconds(1.5))

        try await touchWhileFalling(CGPoint(x: 358, y: plus.midY))
        XCTAssertTrue(browser.showsPageMenu)
        XCTAssertFalse(browser.searchShown)
    }
}
