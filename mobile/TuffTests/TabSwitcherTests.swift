import SwiftUI
import WebKit
import XCTest
@testable import Tuff

@MainActor
final class TabSwitcherTests: XCTestCase {
    private func page(_ name: String, _ color: String) -> URL {
        URL(string: "data:text/html,<title>\(name)</title><body style='background:\(color);font:60px sans-serif'><h1>\(name)</h1><p>text text text text text text text text</p>")!
    }

    /// The tab view opens on the tab used before, picking a card shows its page and leaves nothing behind,
    /// and closing cards keeps one in front.
    func testOpensOnThePreviousTabAndPicksIt() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = Browser()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for (name, color) in [("One", "gold"), ("Two", "pink"), ("Three", "white"), ("Four", "teal")] {
            browser.newTab(url: page(name, color))
            try await Task.sleep(for: .seconds(0.7))
        }
        let switcher = try XCTUnwrap(browser.tabSwitcher)
        let three = browser.tabs[2], four = browser.tabs[3]

        browser.showTabs()
        XCTAssertTrue(browser.showsTabs)
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(switcher.cards.map(\.tab.displayTitle), ["One", "Two", "Three", "Four"])
        XCTAssertEqual(switcher.cards.filter(\.isFront).map(\.tab.id), [three.id])

        switcher.close(to: three)
        XCTAssertFalse(browser.showsTabs)
        XCTAssertEqual(browser.selectedID, three.id)
        try await Task.sleep(for: .seconds(0.8))
        XCTAssertTrue(switcher.cards.isEmpty, "nothing is left over the page")
        XCTAssertFalse(browser.bottomBar?.isCovered ?? true)

        browser.showTabs()
        XCTAssertEqual(switcher.cards.filter(\.isFront).map(\.tab.id), [four.id], "back and forth between two")
        browser.close(four)
        XCTAssertEqual(switcher.cards.count, 3)
        XCTAssertEqual(switcher.cards.filter(\.isFront).count, 1)
        try await Task.sleep(for: .seconds(0.6))
        browser.closeAll()
        XCTAssertFalse(browser.showsTabs, "with no tabs left it closes")
        try await Task.sleep(for: .seconds(0.5))
        XCTAssertTrue(switcher.cards.isEmpty)
    }

    /// + in the tab view goes back to the page with the search over it.
    func testSearchFromTheTabView() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = Browser()
        browser.newTab(url: URL(string: "about:blank"))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(0.5))
        browser.showTabs()
        try await Task.sleep(for: .seconds(0.5))
        browser.searchFromTabs()
        XCTAssertTrue(browser.searchShown)
        XCTAssertFalse(browser.showsTabs)
        try await Task.sleep(for: .seconds(0.8))
        XCTAssertTrue(browser.bottomBar?.isCovered ?? false, "the panel still stands in for the bar")
        browser.closePanel()
        for _ in 0..<60 where browser.panelOnScreen { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(browser.bottomBar?.isCovered ?? true)
    }
}
