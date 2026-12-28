import JavaScriptCore
import WebKit
import XCTest
@testable import Tuff

/// Rules to block and allow requests that WebKit refuses or gets wrong (`ExtensionTabRules`).
final class ExtensionTabRulesTests: XCTestCase {
    /// The simple expressions together match just what the one they're made of does.
    func testSimpleExpressions() throws {
        let addresses = ["https://a.com/getcaptcha/", "https://a.com/checksiteconfig?x", "https://a.com/checksiteconfig", "http://b.com/x?a=%30&b=%4F", "https://b.com/%5f%2D",
                         "https://b.com/%20%41", "https://c.com/aab", "https://c.com/abab12", "https://c.com/a", "https://c.com/a1b22c333", "https://c.com/x{2}", "https://c.com/foo-bar_baz", "wss://d.com/"]
        let expected: [(String, Int?)] = [
            ("%(3[0-9]|[46][1-9a-f]|[57][0-9a]|5f|2d)", 5), (#"^https?://[^/?#]+/(getcaptcha/|checksiteconfig\?)"#, 2), ("/(get|check)captcha|%(5f|2d)", 4),
            ("0-?2-?f", 1), (#"^(?:https?|wss)://(?:a|d)\.com/$"#, 4), ("a(b|c)?a", nil), ("(ab){2}", 1), ("a{2,3}", nil), (#"\d{2,}"#, 1), (#"[\d]+c\d{3}$"#, 1), (#"\w+-\w+$"#, 1),
            (#"x\{2\}"#, 1), ("a+?b", 1), ("(a|b)", 2), ("(^h|^w)", 2), ("(ab)*", 1), (#"[^\w:/.]"#, 1), (#"\W-|foo"#, 2), ("(a||b)c", 3),
        ]
        for (pattern, count) in expected {
            let simple = try XCTUnwrap(RuleExpression.simple(pattern), pattern)
            if let count { XCTAssertEqual(simple.count, count, "\(pattern): \(simple)") }
            XCTAssertFalse(simple.contains { $0.contains("|") }, pattern)
            for address in addresses {
                func matches(_ pattern: String) -> Bool { address.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
                XCTAssertEqual(matches(pattern), simple.contains(where: matches), "\(pattern) on \(address): \(simple)")
            }
        }
        for pattern in ["(a|bc)*", "(?=a)b", #"\bx"#, #"(a)\1"#, "a^b", "a$b", "(a", "a)", "[a", "é", "*a", "(a|b|c|d|e){9}", "a{5,2}", "a{999}"] {
            XCTAssertNil(RuleExpression.simple(pattern), pattern)
        }
    }

    func testOtherDomains() {
        let hosts = ["hcaptcha.com", "a.hcaptcha.com", "xhcaptcha.com", "captcha.com", "com", "example.org", "hcaptcha.com.evil.org", "a.b.example.net", "b.example.net", "c.example.net", "127.0.0.1", "[::1]"]
        for domains in [["hcaptcha.com"], ["b.example.net", "hcaptcha.com"], ["example.net", "b.example.net"], ["127.0.0.1"]] {
            let outside = ExtensionTabRules.outside(domains), inside = domains.map(ExtensionTabRules.inside)
            for host in hosts {
                let isOne = domains.contains { host == $0 || host.hasSuffix("." + $0) }
                for address in ["https://\(host)/", "https://\(host):443/hcaptcha.com/", "http://hcaptcha.com@\(host)/?x", "http://me:hcaptcha.com@\(host):80/"] {
                    func matches(_ pattern: String) -> Bool { address.range(of: pattern, options: .regularExpression) != nil }
                    XCTAssertEqual(outside.contains(where: matches), !isOne, "\(domains) \(address)")
                    XCTAssertEqual(inside.contains(where: matches), isOne, "\(domains) \(address)")
                }
            }
        }
    }

    /// What WebKit then blocks: rules for a domain, and one that allows a part of them.
    @MainActor
    func testWhatIsBlocked() async throws {
        func rule(_ id: Int, _ type: String, _ priority: Int, _ condition: [String: Any]) throws -> ExtensionTabRules.Rule {
            try ExtensionTabRules.rule(["id": id, "priority": priority, "action": ["type": type], "condition": condition.merging(["resourceTypes": ["image"]]) { old, _ in old }])
        }
        let lists = try ExtensionTabRules.lists(for: [
            rule(1, "block", 1, ["regexFilter": "k-?e-?y"]),
            rule(2, "block", 1, ["regexFilter": "%(3[0-9]|5f)", "requestDomains": ["one.test"]]),
            rule(3, "allow", 2, ["regexFilter": #"^[a-z]+://[^/?#]+/(config|get)\?"#, "requestDomains": ["one.test"]]),
            rule(4, "block", 3, ["regexFilter": "/never|/no", "excludedRequestDomains": ["two.test"]]),
            rule(5, "block", 1, ["regexFilter": "script", "resourceTypes": ["script"]]),
        ])
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let server = Pictures()
        configuration.setURLSchemeHandler(server, forURLScheme: "pics")
        for (index, list) in lists.enumerated() {
            let name = "tab-rules-test-\(index)"
            let compiled = try await store.compileContentRuleList(forIdentifier: name, encodedContentRuleList: list)
            configuration.userContentController.add(try XCTUnwrap(compiled))
            try await store.removeContentRuleList(forIdentifier: name)
        }
        let expected: [(String, Bool)] = [
            ("pics://one.test/plain", false), ("pics://one.test/key", true), ("pics://two.test/k-ey", true), ("pics://one.test/%30", true), ("pics://a.one.test/%5F", true),
            ("pics://two.test/%30", false), ("pics://xone.test/%30", false), ("pics://one.test/config?key%30", false), ("pics://two.test/config?key", true), ("pics://two.test/config?%30", false),
            ("pics://one.test/never", true), ("pics://one.test/get?/no", true), ("pics://two.test/never", false), ("pics://one.test/script", false),
        ]
        let view = WKWebView(frame: .zero, configuration: configuration)
        let answer = try await view.callAsyncJavaScript("""
        return await Promise.all(all.map(src => new Promise(done => { const i = new Image(); i.onload = () => done(false); i.onerror = () => done(true); i.src = src; })));
        """, arguments: ["all": expected.map(\.0)], contentWorld: .page) as? [Bool]
        for ((address, blocked), result) in zip(expected, try XCTUnwrap(answer)) { XCTAssertEqual(result, blocked, address) }
        XCTAssertEqual(Set(server.asked), Set(expected.filter { !$0.1 }.map(\.0)))
    }

    /// WebKit answers with all of an extension's rules, whichever were asked for. Claude counts the ones it asked for before every click.
    func testOnlyTheRulesAskedFor() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("""
        var globalThis = this, location = { protocol: 'webkit-extension:', href: 'webkit-extension://ext/bg.html' }, answers = {}, failure;
        const native = async () => [{ id: 1 }, { id: 100 }];
        var chrome = {
          runtime: { id: 'ext', getManifest: () => ({ permissions: ['declarativeNetRequest'] }), getURL: p => 'webkit-extension://ext/' + p },
          declarativeNetRequest: { getSessionRules: native, getDynamicRules: native, updateSessionRules: async () => {}, updateDynamicRules: async () => {} },
          tabs: { create: async ({ url }) => { throw Error('__tuff_api__:' + JSON.stringify({ value: url.includes('tabRules') ? [{ id: 1000 }, { id: 1001 }] : [] })); } },
        };
        var browser = chrome;
        """)
        js.evaluateScript(ExtensionCompat.shim)
        js.evaluateScript("""
        (async () => {
          const ids = async (kind, filter) => (await chrome.declarativeNetRequest['get' + kind + 'Rules'](filter)).map(rule => rule.id).join();
          answers = { all: await ids('Session'), some: await ids('Session', { ruleIds: [1000, 1001] }), native: await ids('Session', { ruleIds: [100, 1001] }), dynamic: await ids('Dynamic', { ruleIds: [1] }) };
        })().catch(e => { failure = String(e); });
        """)
        XCTAssertTrue(js.evaluateScript("failure === undefined")!.toBool(), js.evaluateScript("failure")!.toString())
        XCTAssertEqual(js.evaluateScript("answers")!.toDictionary() as? [String: String], ["all": "1,100,1000,1001", "some": "1000,1001", "native": "100,1001", "dynamic": "1"])
    }

    private final class Pictures: NSObject, WKURLSchemeHandler {
        var asked: [String] = []
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url else { return }
            asked.append(url.absoluteString)
            let data = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"/>"#.utf8)
            task.didReceive(URLResponse(url: url, mimeType: "image/svg+xml", expectedContentLength: data.count, textEncodingName: nil))
            task.didReceive(data)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }
}
