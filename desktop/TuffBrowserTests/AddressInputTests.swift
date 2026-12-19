import XCTest
@testable import Tuff

final class AddressInputTests: XCTestCase {
    func testSuggestionsAreNotAskedForAddresses() {
        let addresses = [
            "https://example.com/reset?token=abc123",
            "http://intranet",
            "ftp://files.example.com",
            "mailto:someone@example.com",
            "javascript:alert(1)",
            "about:blank",
            "file:///Users/me/notes.txt",
            "/Users/me/Documents/secret.pdf",
            "~/Desktop/plan.key",
            "./build.sh",
            "C:\\Users\\me",
            "localhost",
            "localhost:3000",
            "app.localhost/admin",
            "printer.local",
            "printer.local.",
            "intranet.corp",
            "wiki.intranet.corp/team",
            "router.lan",
            "nas.home",
            "gateway.home.arpa",
            "api.internal",
            "box.localdomain",
            "portal.intranet",
            "host.private",
            "dev.test",
            "nas/",
            "::1",
            "fe80::1",
            "open printer.local please",
            "127.0.0.1",
            "192.168.1.1/admin",
            "10.0.0.2:8080",
            "[::1]:8080",
            "nas.example:5000",
            "intranet:8443/login",
            "example.com/account?id=7",
            "example.com?q=1",
            "example.com#section",
            "docs.google.com/document/d/abc/edit",
            "xn--mnchen-3ya.de/page",
            "me@example.com",
            "admin:hunter2@router.lan",
            "look at https://example.com/x please",
            "send to bob@example.org",
        ]
        for text in addresses {
            XCTAssertFalse(SearchSuggestions.mayAsk(for: text), text)
        }
        let searches = [
            "git", "githu", "github", "github.com", "weather in paris", "node.js", "3.14", "10.5",
            "std::vector", "re: meeting notes", "c# tutorial", "and/or", "@tuffbrowser", "what is 2/3",
            "John 3:16", "e.g. examples", "1.1.1",
        ]
        for text in searches {
            XCTAssertTrue(SearchSuggestions.mayAsk(for: text), text)
        }
        XCTAssertFalse(SearchSuggestions.mayAsk(for: "   "))
    }
}

final class TranslationFollowTests: XCTestCase {
    /// After "Use Google" on one page, the tab's next pages go to Google without asking only on
    /// the same site, and never in Incognito. This Mac's engine always follows along.
    func testGoogleTranslationFollowsOnlyWithinTheSiteOutsideIncognito() {
        let site = Tab.translationSite(URL(string: "https://news.example.co.uk/a"))
        XCTAssertEqual(site, "example.co.uk")
        let same = URL(string: "https://www.example.co.uk/b")
        let other = URL(string: "https://other.example/c")
        XCTAssertTrue(Tab.mayFollow(.google, from: site, to: same, incognito: false))
        XCTAssertFalse(Tab.mayFollow(.google, from: site, to: other, incognito: false))
        XCTAssertFalse(Tab.mayFollow(.google, from: site, to: same, incognito: true))
        XCTAssertFalse(Tab.mayFollow(.google, from: nil, to: same, incognito: false))
        XCTAssertFalse(Tab.mayFollow(.google, from: "github.io", to: URL(string: "https://alice.github.io"), incognito: false))
        XCTAssertTrue(Tab.mayFollow(.device, from: site, to: other, incognito: true))
    }
}
