import WebKit
import XCTest
@testable import Tuff

@MainActor
final class PromptTests: XCTestCase {
    private func showing(_ browser: Browser) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = RootController(browser: browser)
        window.makeKeyAndVisible()
        return window
    }

    private func card(_ expected: Bool = true) async throws -> PromptController? {
        for _ in 0..<100 where (PromptPresenter.current?.viewIfLoaded?.window != nil) != expected { try await Task.sleep(for: .milliseconds(30)) }
        return PromptPresenter.current
    }

    /// A page's confirm() waits for the card, gets its answer, and one in the background gets "no" at once.
    func testAPagesQuestionIsAskedOnTheCard() async throws {
        let browser = Browser()
        let window = try showing(browser)
        defer { window.isHidden = true }
        let tab = browser.newTab(url: URL(string: "data:text/html,<title>Asks</title>"))
        for _ in 0..<100 where tab.title != "Asks" { try await Task.sleep(for: .milliseconds(50)) }

        async let answer = tab.webView.evaluateJavaScript("confirm('Leave?')")
        let shown = try await card()
        try XCTUnwrap(shown).answer(true)
        let confirmed = try await answer as? Bool
        XCTAssertEqual(confirmed, true)
        _ = try await card(false)

        browser.newTab(url: URL(string: "about:blank"))
        let background = try await tab.webView.evaluateJavaScript("confirm('Leave?')") as? Bool
        XCTAssertEqual(background, false)
        browser.closeAll()
    }
}
