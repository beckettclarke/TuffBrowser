import SwiftUI
import XCTest
@testable import Tuff

@MainActor
final class PanelInterruptionTests: XCTestCase {
    /// While the search panel falls, a touch where the bar's + or ^ will land does what they do.
    func testTheBarsButtonsWorkWhileThePanelCloses() async throws {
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
        let panel = try XCTUnwrap(browser.barPanel)

        func touchWhileFalling(_ point: CGPoint) async throws {
            browser.openSearch()
            try await Task.sleep(for: .seconds(0.6))
            browser.closePanel()
            try await Task.sleep(for: .milliseconds(80))
            let hit = try XCTUnwrap(panel.view.hitTest(panel.view.convert(point, from: window), with: nil))
            hit.touchesBegan([], with: nil)
        }
        try await touchWhileFalling(CGPoint(x: plus.midX, y: plus.midY))
        XCTAssertTrue(browser.searchShown)
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertTrue(browser.panelOnScreen, "the close it interrupted mustn't take it away afterwards")
        browser.closePanel()
        try await Task.sleep(for: .seconds(1.5))

        try await touchWhileFalling(CGPoint(x: 358, y: plus.midY))
        XCTAssertTrue(browser.showsPageMenu)
        XCTAssertFalse(browser.searchShown)
    }

    /// Tapping the address in the page menu turns it into the search panel with the page's address in
    /// the field, all selected; deleting it leaves what + opens.
    func testTheMenusAddressOpensInTheSearchAllSelected() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let server = try await TestServer.start()
        defer { server.stop() }
        let browser = Browser()
        let address = server.url("/page").absoluteString
        browser.newTab(url: URL(string: address))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(0.8))
        browser.openPageMenu()
        try await Task.sleep(for: .seconds(0.6))
        browser.editAddress()
        try await Task.sleep(for: .seconds(0.6))

        let panel = try XCTUnwrap(browser.barPanel)
        let field = try XCTUnwrap(textField(in: panel.view))
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertEqual(field.text, address)
        XCTAssertEqual(field.selectedTextRange.flatMap { field.text(in: $0) }, address)
        field.deleteBackward()
        XCTAssertEqual(field.text, "")
        XCTAssertTrue(browser.searchShown)
    }

    private func textField(in view: UIView) -> UITextField? {
        view as? UITextField ?? view.subviews.lazy.compactMap { self.textField(in: $0) }.first
    }
}
