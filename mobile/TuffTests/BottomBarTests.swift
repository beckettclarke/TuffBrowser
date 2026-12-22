import SwiftUI
import WebKit
import XCTest
@testable import Tuff

@MainActor
final class BottomBarTests: XCTestCase {
    /// The bar goes down as far as the page scrolls, finishes on its own when the finger lifts, and
    /// leaves the page the touches where it was.
    func testTheBarFollowsTheScrollAndSettles() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = Browser()
        browser.newTab(url: URL(string: "about:blank"))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(0.8))
        let bar = try XCTUnwrap(browser.bottomBar)
        let slider = try XCTUnwrap(bar.view.subviews.first)
        let plus = try XCTUnwrap(browser.plusFrame)
        let barFrame = bar.view.convert(bar.view.bounds, to: window)
        XCTAssertEqual(barFrame.maxY, 874)
        XCTAssertEqual(plus.minY - barFrame.minY, 12, accuracy: 0.5)
        let range = bar.view.bounds.height - bar.tuckedHeight

        bar.follow(10, speed: 200)
        XCTAssertEqual(slider.frame.minY, 10)
        XCTAssertFalse(browser.barCollapsed)
        bar.release(speed: 300)
        XCTAssertTrue(browser.barCollapsed)
        try await Task.sleep(for: .seconds(0.7))
        XCTAssertEqual(slider.frame.minY, range)
        let hit = try XCTUnwrap(window.hitTest(CGPoint(x: plus.midX, y: barFrame.minY + 6), with: nil))
        XCTAssertFalse(hit.isDescendant(of: bar.view), "the page has the touches where the bar was")
        XCTAssertEqual(browser.plusFrame, plus, "the panel still lands where the bar is when it's up")

        bar.follow(-range - 50, speed: -200)
        XCTAssertEqual(slider.frame.minY, 0)
        XCTAssertFalse(browser.barCollapsed)
        bar.follow(range / 4, speed: 200)
        bar.release(speed: 0)
        XCTAssertEqual(slider.frame.minY, 0, "let go near the top, it goes back")

        try await Task.sleep(for: .seconds(0.7))
        bar.follow(200, speed: 3000)
        try await Task.sleep(for: .milliseconds(50))
        let drawn = try XCTUnwrap(slider.layer.presentation()).frame.minY
        XCTAssertLessThan(drawn, range * 0.75, "a quick swipe doesn't hurry it")
        bar.follow(200, speed: 100)
        XCTAssertEqual(slider.layer.presentation()?.frame.minY ?? 0, drawn, accuracy: range * 0.3, "nor does more scrolling the same way")
        try await Task.sleep(for: .seconds(0.8))
        XCTAssertEqual(slider.frame.minY, range)

        browser.openSearch()
        XCTAssertFalse(browser.barCollapsed)
        browser.closePanel()
    }
}
