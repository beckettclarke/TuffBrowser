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
    func testAWebPageIsNotTakenForAFilterList() {
        XCTAssertTrue(ContentBlocker.looksLikeFilterList("[Adblock Plus 2.0]\n||ads.example^"))
        XCTAssertTrue(ContentBlocker.looksLikeFilterList("\u{FEFF}! Title: uBlock filters\n##.ad"))
        XCTAssertFalse(ContentBlocker.looksLikeFilterList("\n  <!DOCTYPE html><html><body>Sign in to Wi-Fi</body></html>"))
        XCTAssertFalse(ContentBlocker.looksLikeFilterList(" \n"))
    }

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

    /// The built-in lists with and without the user's exceptions folded in, plus the user's own list,
    /// all in WebKit: the exceptions undo a built-in block and built-in hiding, and the user's own
    /// rules block and hide.
    func testUserExceptionsUndoBuiltInRulesInWebKit() throws {
        let builtIn = """
        ||ads.example^
        ||tracker.example^
        news.example##.ad
        ##[class="promo"]
        """
        let user = """
        @@||ads.example^
        news.example#@#.ad
        #@#[class="promo"]
        ||extra.example^
        ##.mine
        """
        let html = """
        <div class="ad">a</div><div class="promo">p</div><div class="mine">m</div>
        <img src="https://ads.example/a.png"><img src="https://tracker.example/b.png"><img src="https://extra.example/c.png">
        """
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        var ids: [String] = []
        defer { for id in ids { store.removeContentRuleList(forIdentifier: id) { _ in } } }
        func compile(_ sources: [String]) -> [WKContentRuleList] {
            sources.compactMap { source in
                let id = "test.\(UUID().uuidString)"
                var compiled: WKContentRuleList?
                let done = expectation(description: "compiled")
                store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: source) { list, error in
                    XCTAssertNil(error)
                    compiled = list
                    done.fulfill()
                }
                wait(for: [done], timeout: 20)
                ids.append(id)
                return compiled
            }
        }
        func load(_ lists: [WKContentRuleList]) -> (blocked: [String], display: [String]) {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            lists.forEach(configuration.userContentController.add)
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
            let counter = BlockCounter()
            counter.loaded = expectation(description: "loaded")
            view.navigationDelegate = counter
            view.loadHTMLString(html, baseURL: URL(string: "https://news.example/")!)
            wait(for: [counter.loaded!], timeout: 20)
            var display: [String] = []
            let read = expectation(description: "read")
            view.evaluateJavaScript("['ad','promo','mine'].map(c => getComputedStyle(document.querySelector('.' + c)).display)") { value, _ in
                display = value as? [String] ?? []
                read.fulfill()
            }
            wait(for: [read], timeout: 10)
            // The reports come over from the web process on their own.
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            view.navigationDelegate = nil
            return (counter.blocked.sorted(), display)
        }

        let plain = compile(FilterListParser.parse([builtIn], scriptedGenericHiding: false) { Set($0) }.lists)
        let before = load(plain)
        XCTAssertEqual(before.blocked, ["https://ads.example/a.png", "https://tracker.example/b.png"])
        XCTAssertEqual(before.display, ["none", "none", "block"])

        // On its own list, an exception reaches only that list's rules: the built-in block stays.
        let own = compile(FilterListParser.parse([user], scriptedGenericHiding: false) { Set($0) }.lists)
        XCTAssertTrue(load(plain + own).blocked.contains("https://ads.example/a.png"))

        let withExceptions = compile(FilterListParser.parse(
            [builtIn, UserFilters.exceptionLines(of: user)], scriptedGenericHiding: false
        ) { Set($0) }.lists)
        let after = load(withExceptions + own)
        XCTAssertEqual(after.blocked, ["https://extra.example/c.png", "https://tracker.example/b.png"])
        XCTAssertEqual(after.display, ["block", "block", "none"])
    }

    /// The same for hiding the script does (`GenericHiding`): a user `#@#` takes the selector out.
    func testUserExceptionTakesHidingOutOfTheScript() {
        let result = FilterListParser.parse(["##.banner\n##.other", "#@#.banner"]) { Set($0) }
        XCTAssertEqual(result.generic.simple, [".other"])
        XCTAssertNil(result.generic.keyed[".banner"])
    }

    /// The count in the page menu: each blocked address once (every list that blocks a load reports
    /// it, and a script's preload is a second load), shown a moment later, and gone with the page.
    func testBlockedCountCountsEachAddressOncePerPage() {
        let tab = Tab(url: URL(string: "https://news.example"))
        let ad = URL(string: "https://ads.example/a.js")!
        tab.countBlockedRequest(ad)
        tab.countBlockedRequest(ad)
        tab.countBlockedRequest(URL(string: "https://ads.example/b.gif")!)
        tab.countBlockedRequest(ad)
        XCTAssertEqual(tab.blockedRequests, 0, "shown at most four times a second, not per report")
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(tab.blockedRequests, 2)
        tab.resetBlockedRequests()
        XCTAssertEqual(tab.blockedRequests, 0)
        tab.countBlockedRequest(ad)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(tab.blockedRequests, 1, "a new page counts its own")
    }
}
