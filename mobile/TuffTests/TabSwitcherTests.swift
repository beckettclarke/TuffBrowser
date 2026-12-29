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
        for (index, (name, color)) in [("One", "gold"), ("Two", "pink"), ("Three", "white"), ("Four", "teal")].enumerated() {
            browser.newTab(url: page(name, color))
            XCTAssertEqual(browser.recentTabs.count, min(index, 2), "the tabs button never shows the showing tab")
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
        browser.showTabs()
        XCTAssertFalse(browser.showsTabs, "nothing to show")
        XCTAssertEqual(browser.refusedTabs, 1)
    }

    /// The page of a pinned tab goes down to the shelf instead of being a card, and comes back up from it.
    func testAPinnedTabComesFromTheShelf() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = Browser()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let other = browser.newTab(url: page("Other", "gold"))
        let pinned = browser.newTab(url: page("Pinned", "pink"))
        browser.save(pinned, in: .pinned)
        try await Task.sleep(for: .seconds(0.6))
        let switcher = try XCTUnwrap(browser.tabSwitcher)
        browser.showTabs()
        XCTAssertEqual(switcher.cards.map(\.tab.id), [other.id])
        XCTAssertFalse(switcher.shelfUp)
        switcher.close(to: other)
        try await Task.sleep(for: .seconds(0.8))
        browser.showTabs()
        switcher.toggleShelf()
        XCTAssertTrue(browser.showsShelf)
        browser.showFromShelf(browser.pinned[0])
        XCTAssertFalse(browser.showsShelf)
        XCTAssertEqual(browser.selectedID, pinned.id)
        try await Task.sleep(for: .seconds(0.8))
        XCTAssertTrue(switcher.cards.isEmpty)
        browser.close(other)
        browser.showTabs()
        XCTAssertTrue(browser.showsShelf, "with no cards, that's what there is to show")
        browser.hideTabs()
        browser.closeAll()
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

    /// A tab left by going to another one has its picture saved, a tab brought back next launch shows it without
    /// loading its page, and closing it deletes it.
    func testPicturesComeBackNextLaunch() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = Browser()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let tab = browser.newTab(url: page("One", "red"))
        let file = TabPictures.file(for: tab.id)
        // A busy Mac can take a while to load the page.
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "taken when it loaded")
        // Changed since: only the picture taken on the way out shows this.
        _ = try await tab.webView.evaluateJavaScript("document.body.style.background = 'blue'; 1")
        try await Task.sleep(for: .seconds(0.3))
        browser.newTab(url: page("Two", "white"))
        try await Task.sleep(for: .seconds(1))

        let next = Browser()
        next.restore(from: browser.sessionFile)
        let restored = next.tabs[0]
        for _ in 0..<40 where restored.snapshot == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(restored.isLoaded)
        let color = try XCTUnwrap(PageColor.dominant(in: try XCTUnwrap(restored.snapshot)))
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        XCTAssertGreaterThan(b, 0.8)
        XCTAssertLessThan(r, 0.3, "as it was left, not as it loaded")

        browser.closeAll()
        for _ in 0..<40 where FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// The shelf holds still while a folder opens; only what there is to scroll grows.
    func testTheShelfKeepsItsHeight() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = Browser()
        for index in 0..<24 { browser.save(WebTab(url: URL(string: "https://pin\(index).example"), title: "\(index)"), in: .pinned) }
        let folder = try XCTUnwrap(browser.makeFolder(named: "Folder", around: browser.pinned[0].id))
        browser.updateFolder(folder) { $0.isOpen = false }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        browser.newTab(url: nil)
        try await Task.sleep(for: .seconds(0.5))
        browser.showTabs()
        let switcher = try XCTUnwrap(browser.tabSwitcher)
        switcher.toggleShelf()
        try await Task.sleep(for: .seconds(0.6))
        func scrollers(in view: UIView) -> [UIScrollView] { view.subviews.flatMap { [$0 as? UIScrollView].compactMap(\.self) + scrollers(in: $0) } }
        // The space's page: the only one that's taller than it shows.
        let scroller = try XCTUnwrap(scrollers(in: switcher.view).max { $0.contentSize.height - $0.bounds.height < $1.contentSize.height - $1.bounds.height })
        let shelf = try XCTUnwrap(switcher.view.subviews.first?.subviews.first { scroller.isDescendant(of: $0) })
        let frame = shelf.frame, height = scroller.contentSize.height
        browser.updateFolder(folder) { $0.isOpen = true }
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(shelf.frame, frame)
        XCTAssertGreaterThan(scroller.contentSize.height, height)
    }

    /// A swipe comes to rest on a card, quickly, and of many tabs only the few that show are drawn.
    func testSwipesSettleQuicklyOnACard() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = Browser()
        for _ in 0..<40 { browser.newTab(url: nil) }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(0.5))
        browser.showTabs()
        try await Task.sleep(for: .seconds(0.6))
        let switcher = try XCTUnwrap(browser.tabSwitcher)
        let scroller = try XCTUnwrap(switcher.view.subviews.first?.subviews.compactMap { $0 as? UIScrollView }.first)
        let step = (scroller.contentSize.width - 402) / 39
        XCTAssertEqual(scroller.contentOffset.x, 38 * step, accuracy: 1)
        XCTAssertEqual(switcher.cards.indices.filter { !switcher.cards[$0].isHidden }, Array(35...39))

        // A short flick back, let go part of the way to the card before.
        scroller.contentOffset.x -= 40
        var target = scroller.contentOffset
        switcher.scrollViewWillEndDragging(scroller, withVelocity: CGPoint(x: -0.5, y: 0), targetContentOffset: &target)
        XCTAssertEqual(target, scroller.contentOffset, "the scroll view leaves it to the spring")
        try await Task.sleep(for: .seconds(0.45))
        XCTAssertEqual(scroller.contentOffset.x, 37 * step, accuracy: 2)
        XCTAssertEqual(switcher.cards.indices.filter { switcher.cards[$0].isFront }, [37])
        XCTAssertEqual(switcher.cards.indices.filter { !switcher.cards[$0].isHidden }, Array(34...39))
        browser.closeAll()
    }
}
