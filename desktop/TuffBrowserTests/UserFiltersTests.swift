import WebKit
import XCTest
@testable import Tuff

/// Waits for a page and counts what WebKit reports its rule lists blocked (the private
/// `_webView:contentRuleListWithIdentifier:performedAction:forURL:`, as `Tab` uses it).
final class BlockCounter: NSObject, WKNavigationDelegate {
    var loaded: XCTestExpectation?
    private(set) var blocked: [String] = []

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.fulfill() }

    @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    func webView(_ webView: WKWebView, contentRuleListWithIdentifier identifier: String, performedAction action: NSObject, forURL url: URL) {
        if (action.value(forKey: "blockedLoad") as? Bool) == true { blocked.append(url.absoluteString) }
    }
}

/// The user's own filter rules (`UserFilters`): what isn't understood is said so, and their
/// exceptions undo the built-in lists' rules in WebKit itself, although each list is run on its own.
final class UserFiltersTests: XCTestCase {

    func testLinesThatArentUnderstoodAreListedWithTheirNumber() {
        let text = """
        ! a comment
        ||ads.example^
        example.com##.banner

        ||tracker.example^$redirect=noop.js
        example.com##+js(set-constant, x, 1)
        example.com##.x:has-text(Sponsored)
        # not a comment
        hello world
        @@||cdn.example^$generichide
        /ads{2}/
        ##body:not([style]) > .gate
        @@||good.example^
        """
        let problems = FilterListParser.problems(in: text)
        XCTAssertEqual(problems.map(\.line), [5, 6, 7, 8, 9, 11, 12], problems.map { "\($0.line) \($0.reason)" }.joined(separator: "\n"))
        XCTAssertEqual(problems.first?.text, "||tracker.example^$redirect=noop.js")
        XCTAssertTrue(problems.first?.reason.contains("$redirect") == true)
        XCTAssertTrue(problems[1].reason.contains("Scriptlets"))
        XCTAssertTrue(problems[2].reason.contains("Procedural"))
        XCTAssertEqual(UserFilters.exceptionLines(of: text), "@@||cdn.example^$generichide\n@@||good.example^")
    }

    func testOwnRulesKeepGenericHidingInTheirList() {
        let result = FilterListParser.parse(["##.mine\n||ads.example^"], scriptedGenericHiding: false) { Set($0) }
        XCTAssertTrue(result.generic.isEmpty)
        XCTAssertTrue(result.lists.joined().contains(".mine"))
    }

    /// The same for hiding the script does (`GenericHiding`): a user `#@#` takes the selector out.
    func testUserExceptionTakesHidingOutOfTheScript() {
        let result = FilterListParser.parse(["##.banner\n##.other", "#@#.banner"]) { Set($0) }
        XCTAssertEqual(result.generic.simple, [".other"])
        XCTAssertNil(result.generic.keyed[".banner"])
    }
}
