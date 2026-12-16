import JavaScriptCore
import WebKit
import XCTest
@testable import Tuff

private final class LoadWaiter: NSObject, WKNavigationDelegate {
    let loaded: XCTestExpectation
    init(_ loaded: XCTestExpectation) { self.loaded = loaded }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
}

/// Generic element hiding by class, id and link host, which a script applies where a document
/// uses them (`GenericHiding`) instead of a 13,000-selector style sheet in every frame.
final class GenericHidingTests: XCTestCase {
    func testSelectorsAreSortedByWhatTheScriptCanLookUp() {
        let partition = GenericHiding.partition([
            ".ad-banner", "#Ad_Top", ".ad.rectangle", "#ad:not(:empty)", ".Container > a[href^=\"https://x.example/\"]",
            "a[href^=\"https://Ads.Example/track/\"]", "[href^='http://go.example/']", "[href^=\"https://partial.example\"]",
            "a[href*=\"ads.example\"]", "[data-ad]", "div.ad", ".a, .b", ".caf\\e9", ".日本", "AD-SLOT", "#",
        ])
        XCTAssertEqual(partition.rules.simple, [".ad-banner", "#Ad_Top"])
        XCTAssertEqual(partition.rules.keyed[".ad"]?.map(\.selector), [".ad.rectangle"])
        XCTAssertEqual(partition.rules.keyed["#ad"]?.map(\.selector), ["#ad:not(:empty)"])
        XCTAssertEqual(partition.rules.keyed[".container"]?.map(\.selector), [".Container > a[href^=\"https://x.example/\"]"])
        XCTAssertEqual(partition.rules.keyed["@ads.example"]?.map(\.selector), ["a[href^=\"https://Ads.Example/track/\"]"])
        XCTAssertEqual(partition.rules.keyed["@go.example"]?.map(\.selector), ["[href^='http://go.example/']"])
        XCTAssertEqual(partition.rules.keyed.count, 5)
        // No `/` after the host (it could be the start of a longer one), a match anywhere in the
        // link, no class or id to go by, a list, and names the script doesn't look up.
        XCTAssertEqual(partition.other, [
            "[href^=\"https://partial.example\"]", "a[href*=\"ads.example\"]", "[data-ad]", "div.ad", ".a, .b", ".caf\\e9", ".日本",
            "AD-SLOT", "#",
        ])
    }

    /// The table Swift writes is the one the script's `hash` and `has` read.
    func testHashTableIsReadTheSameInJavaScript() throws {
        var keys = (0..<3000).map { ".class-\($0)" } + ["#id", ".Ünï", "@host.example", ".x"]
        keys.append(String(repeating: "long", count: 400))
        let table = GenericHiding.table(keys)
        XCTAssertEqual(table.utf16.count, Set(keys).count * 4)
        XCTAssertTrue(table.utf16.allSatisfy { $0 >= 0x3000 && $0 < 0xB000 })
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(GenericHiding.lookupSource + "\nfunction probe(t, key) { hash(key); return has(t); }")
        XCTAssertNil(context.exception)
        let probe = try XCTUnwrap(context.objectForKeyedSubscript("probe"))
        for key in keys {
            XCTAssertTrue(probe.call(withArguments: [table, key]).toBool(), key)
        }
        for key in [".class-3000", "#ID", ".ünï", "", ".class-1 ", "class-1"] {
            XCTAssertFalse(probe.call(withArguments: [table, key]).toBool(), key)
        }
        XCTAssertFalse(probe.call(withArguments: ["", ".x"]).toBool())
    }

    func testParserHandsClassAndIDHidingToTheScript() throws {
        let result = FilterListParser.parse(["""
        ##.banner
        ###sponsor
        ##.promo > img
        ##a[href^="https://ads.example/"]
        ##[data-ad]
        ##.advert
        a.example,~allowed.a.example#@#.advert
        ##.gone
        #@#.gone
        news.example##.site-only
        @@||quiet.example^$generichide
        @@||pass.example^$document
        """], validSelectors: { Set($0) })
        XCTAssertEqual(result.generic.simple, [".banner", "#sponsor"])
        XCTAssertEqual(result.generic.keyed[".promo"], [GenericHiding.Entry(selector: ".promo > img")])
        XCTAssertEqual(result.generic.keyed["@ads.example"], [GenericHiding.Entry(selector: "a[href^=\"https://ads.example/\"]")])
        // Everywhere but a.example, and again on the subdomain its exception leaves out.
        XCTAssertEqual(result.generic.keyed[".advert"], [GenericHiding.Entry(selector: ".advert", variants: [
            GenericHiding.Variant(included: "*", excluded: ["a.example"]),
            GenericHiding.Variant(included: "allowed.a.example", excluded: []),
        ])])
        // An exception for every site leaves nothing to apply.
        XCTAssertNil(result.generic.keyed[".gone"])
        XCTAssertEqual(result.generic.hideOffHosts, ["quiet.example"])
        XCTAssertEqual(result.generic.pageExceptions.count, 1)
        // The lists keep what can't be looked up, and hiding bound to a site.
        let selectors = try result.lists.flatMap { source in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(source.utf8)) as? [[String: Any]])
        }.compactMap { ($0["action"] as? [String: Any])?["selector"] as? String }
        XCTAssertEqual(selectors.sorted(), [".site-only", "[data-ad]"])
    }

    /// `$generichide` for sites listed in `domain=`, for entities (`name.*`) and for addresses.
    func testParserKeepsEveryKindOfGenerichideException() {
        let result = FilterListParser.parse(["""
        ##.banner
        @@$generichide,domain=a.example|b.example
        @@*$ghide,domain=c.example|gmx.*
        @@||pahe.*^$ghide
        @@||search.example/results?$generichide
        @@*$ghide,domain=d.example|~sub.d.example
        @@*$ghide,xhr,domain=e.example
        """], validSelectors: { Set($0) })
        XCTAssertEqual(result.generic.hideOffHosts, ["a.example", "b.example", "c.example", "e.example", "gmx.*", "pahe.*"])
        XCTAssertEqual(result.generic.hideOffURLs, ["^[^:]+:(//)?([^/?#]*\\.)?search\\.example/results\\?"])
        // The site left out can't be said: skipped rather than widened.
        XCTAssertEqual(result.skipped, 1)
        // The `xhr` part is still a network exception.
        XCTAssertTrue(result.lists.contains { $0.contains("ignore-previous-rules") && $0.contains("*e.example") })
    }

    // MARK: In WebKit

    private static let rules: GenericHiding.Rules = {
        var rules = GenericHiding.partition([
            ".banner", "#sponsor", ".topAdvert", ".desktop.ad", "a[href^=\"https://ads.example/\"]", ".late", ".added",
        ]).rules
        rules.keyed[".advert", default: []].append(GenericHiding.Entry(selector: ".advert", variants: [
            GenericHiding.Variant(included: "*", excluded: ["a.example"]),
            GenericHiding.Variant(included: "allowed.a.example", excluded: []),
        ]))
        rules.hideOffHosts = ["quiet.example", "pahe.*"]
        rules.hideOffURLs = ["^[^:]+:(//)?([^/?#]*\\.)?search\\.example/results\\?"]
        rules.pageExceptions = ["^[^:]+:(//)?([^/?#]*\\.)?pass\\.example[^-a-zA-Z0-9_.%]"]
        return rules
    }()

    private static let body = """
    <div id="content" class="content" data-t="show">content</div>
    <div class="banner" data-t="hide">a</div>
    <div class="x banner\ty" data-t="hide">b</div>
    <div id="sponsor" data-t="hide">c</div>
    <div class="topAdvert" data-t="hide">d</div>
    <div class="TOPADVERT" data-t="case">e</div>
    <div class="desktop ad" data-t="hide">f</div>
    <div class="desktop" data-t="show">g</div>
    <a href="https://ads.example/x" data-t="hide">h</a>
    <a href="https://ads.example.org/x" data-t="show">i</a>
    <div class="advert" data-t="advert">j</div>
    <form id="f"><input name="id"><input name="className"></form>
    <script>
    function state() {
      return [...document.querySelectorAll('[data-t]')].map(e => e.dataset.t + ':' + (getComputedStyle(e).display === 'none' ? 'hidden' : 'shown')).join(' ');
    }
    </script>
    """

    /// Loads `html` at `host` with the script, and returns `read` (JavaScript) once `until` is
    /// true. `onScreen` puts the page in a window: the script leaves a page nobody can see alone
    /// after it has loaded, until it is shown.
    private func run(
        _ html: String, on host: String, until: String = "true", read: String = "state()", onScreen: Bool = false
    ) throws -> String {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let source = try XCTUnwrap(GenericHiding.script(for: Self.rules))
        configuration.userContentController.addUserScript(WKUserScript(
            source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .world(name: "Tuff tests")
        ))
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        var window: NSWindow?
        if onScreen {
            let made = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            made.isReleasedWhenClosed = false
            made.contentView = view
            made.orderFrontRegardless()
            window = made
        }
        defer { window?.close() }
        let loaded = expectation(description: "loaded \(host)")
        let waiter = LoadWaiter(loaded)
        view.navigationDelegate = waiter
        view.loadHTMLString(html, baseURL: URL(string: "https://\(host)/")!)
        wait(for: [loaded], timeout: 10)
        defer { view.navigationDelegate = nil }
        var value = ""
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            let done = expectation(description: "read \(host)")
            view.evaluateJavaScript("(\(until)) ? \(read) : ''") { result, _ in
                value = result as? String ?? ""
                done.fulfill()
            }
            wait(for: [done], timeout: 10)
            if !value.isEmpty { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return value
    }

    private func expected(case wrongCase: String, advert: String) -> String {
        "show:shown hide:hidden hide:hidden hide:hidden hide:hidden case:\(wrongCase) hide:hidden show:shown hide:hidden show:shown advert:\(advert)"
    }

    func testScriptHidesWhatTheDocumentUses() throws {
        let page = "<!doctype html><html><body>" + Self.body + "</body></html>"
        XCTAssertEqual(try run(page, on: "news.example"), expected(case: "shown", advert: "hidden"))
        // The lists' exception for a.example, and its own exception for one subdomain.
        XCTAssertEqual(try run(page, on: "www.a.example"), expected(case: "shown", advert: "shown"))
        XCTAssertEqual(try run(page, on: "allowed.a.example"), expected(case: "shown", advert: "hidden"))
    }

    func testScriptLeavesSitesTheListsExceptAlone() throws {
        let page = "<!doctype html><html><body>" + Self.body + "</body></html>"
        let untouched = "show:shown hide:shown hide:shown hide:shown hide:shown case:shown hide:shown show:shown hide:shown show:shown advert:shown"
        XCTAssertEqual(try run(page, on: "www.quiet.example"), untouched)
        XCTAssertEqual(try run(page, on: "pass.example"), untouched)
        // An entity, with any ending of one or two parts, and one page of a site.
        XCTAssertEqual(try run(page, on: "pahe.li"), untouched)
        XCTAssertEqual(try run(page, on: "www.pahe.co.uk"), untouched)
        XCTAssertEqual(try run(page, on: "search.example/results?q=ad"), untouched)
        XCTAssertEqual(try run(page, on: "search.example/about"), expected(case: "shown", advert: "hidden"))
        XCTAssertEqual(try run(page, on: "notpahe.li"), expected(case: "shown", advert: "hidden"))
    }

    /// A document without a doctype matches classes and ids whatever their case.
    func testQuirksModeMatchesWhateverTheCase() throws {
        let page = "<html><body>" + Self.body + "</body></html>"
        XCTAssertEqual(try run(page, on: "news.example", read: "document.compatMode + ' ' + state()"),
                       "BackCompat " + expected(case: "hidden", advert: "hidden"))
    }

    /// Elements a script adds after the page has loaded, and a class put on one that was there.
    func testScriptHidesWhatIsAddedLater() throws {
        let page = """
        <!doctype html><html><body><div id="content" data-t="show">content</div>
        <script>
        setTimeout(() => {
          const late = document.createElement('div');
          late.className = 'late';
          late.id = 'late';
          late.textContent = 'late';
          document.body.appendChild(late);
        }, 300);
        setTimeout(() => document.getElementById('content').classList.add('added'), 400);
        const hidden = id => { const e = document.getElementById(id); return !!e && getComputedStyle(e).display === 'none'; };
        </script></body></html>
        """
        // With the screen locked or asleep no page is visible, and there is nothing to test.
        let visibility = try run(page, on: "news.example", read: "document.visibilityState", onScreen: true)
        try XCTSkipIf(visibility != "visible", "the page isn't visible (\(visibility))")
        XCTAssertEqual(try run(page, on: "news.example", until: "hidden('late')", read: "'late hidden'", onScreen: true), "late hidden")
        // No size or element count changes with it: the periodic sweep finds it.
        XCTAssertEqual(try run(page, on: "news.example", until: "hidden('content')", read: "'class hidden'", onScreen: true), "class hidden")
    }

    /// A page in a tab that isn't showing is left alone once loaded, and caught up with when it is shown.
    func testHiddenPageIsCaughtUpWithWhenShown() throws {
        let page = """
        <!doctype html><html><body><div id="content" data-t="show">content</div>
        <script>
        setTimeout(() => {
          const late = document.createElement('div');
          late.className = 'late';
          late.id = 'late';
          document.body.appendChild(late);
        }, 200);
        const hidden = id => { const e = document.getElementById(id); return !!e && getComputedStyle(e).display === 'none'; };
        </script></body></html>
        """
        // Not in a window: hidden from the start. What it loaded with is dealt with all the same.
        let state = try run(page, on: "news.example", until: "performance.now() > 1500 && !!document.getElementById('late')",
                            read: "document.visibilityState + ' ' + hidden('late')")
        XCTAssertEqual(state, "hidden false")
    }
}

/// The blocker's scriptlet bundles: skipped where they have nothing for a frame, and kept off the
/// tabs of sites they have nothing for at all.
final class ScriptletGatingTests: XCTestCase {
    private static let secret = "5f0c9d2e-test"

    /// A framework in uBO Lite's shape: `origins` as its own code builds them, and functions that
    /// record their calls.
    private static let begin = """
    (function uBOL_scriptletFrameworkBegin($SECRET_ID$) {
    const scriptletGlobals = self[$SECRET_ID$] = {};
    scriptletGlobals.origins = (( ) => {
        const docloc = document.location;
        const origins = [{ origin: docloc.origin, path: docloc.pathname }];
        if ( docloc.ancestorOrigins?.length ) {
            origins.push({ origin: docloc.ancestorOrigins[docloc.ancestorOrigins.length-1] });
        }
        const out = [];
        for ( let i = 0; i < origins.length; i++ ) {
            const { origin, path } = origins[i];
            const beg = origin.indexOf('://') + 3;
            if ( beg === 2 ) { continue; }
            const end = origin.indexOf(':', beg);
            const hn = origin.slice(beg, end > 0 ? end : undefined);
            if ( hn.length === 0 ) { continue; }
            const hns = [ hn ];
            for ( let pos = 0; ; ) {
                pos = hn.indexOf('.', pos) + 1;
                if ( pos === 0 ) { break; }
                hns.push(hn.slice(pos));
            }
            hns.push('*');
            const ens = [];
            for ( let hn of hns ) {
                for (;;) {
                    const pos = hn.lastIndexOf('.');
                    if ( pos === -1 ) { break; }
                    hn = hn.slice(0, pos);
                    ens.push(`${hn}.*`);
                }
            }
            out.push({ hns, ens, path, i });
        }
        return out;
    })();
    scriptletGlobals.functionRefs = /* 2 */ [(...a) => self.calls.push('zero:' + a.join('|')), (...a) => self.calls.push('one:' + a.join('|'))];
    })("\(secret)");
    """

    private static let end = """
    (function uBOL_scriptletFrameworkEnd($SECRET_ID$) {
    delete self[$SECRET_ID$];
    })("\(secret)");
    """

    /// A ruleset with uBO Lite's data lines; its body only records that it ran (the lookup that
    /// follows in the real ones is uBO's, checked against the guard on the real rulesets).
    private static func ruleset(hosts: [String], refs: [String], regexes: String? = nil, ancestors: Bool = false) -> String {
        func json(_ value: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]), encoding: .utf8)! }
        return """
        (function uBOL_scriptlets($SECRET_ID$) {
        const scriptletGlobals = self[$SECRET_ID$];
        if ( scriptletGlobals.origins.length === 0 ) { return; }
        const $hasHostnames$ = true;
        const $hasEntities$ = true;
        const $hasAncestors$ = \(ancestors);
        const $hasRegexes$ = \(regexes != nil);
        self.ran = (self.ran || 0) + 1;
        if ( $hasHostnames$ ) {
            const scriptletHostnames = /* \(hosts.count) */ \(json(hosts));
            const arglistRefs = /* \(refs.count) */ \(json(refs));
        }
        \(regexes.map { "const scriptletFromRegexes = /* 1 */ \($0);" } ?? "")
        const arglists = /* 3 */ ["","0,0,1","1,2"];
        const args = /* 3 */ ["first","se\\"cond",3];
        })("\(secret)");
        """
    }

    private func run(_ script: String, host: String, top: String? = nil, path: String = "/") throws -> (ran: Int, calls: [String]) {
        let context = try XCTUnwrap(JSContext())
        let ancestors = top.map { "['https://\($0)']" } ?? "[]"
        context.evaluateScript("""
        var self = this;
        var calls = [];
        var document = { location: { origin: 'https://\(host)', pathname: '\(path)', ancestorOrigins: \(ancestors) } };
        """)
        context.evaluateScript("(() => {\n" + script + "\n})();")
        XCTAssertNil(context.exception, "\(host): \(String(describing: context.exception))")
        return (Int(context.objectForKeyedSubscript("ran").toInt32()), (context.objectForKeyedSubscript("calls").toArray() as? [String]) ?? [])
    }

    func testRulesetRunsOnlyWhereItHasAnEntry() throws {
        let source = Self.ruleset(
            hosts: ["*", "a.example", "shop.*", "top.example>>"], refs: ["1,2", "2", "1", "2"],
            regexes: #"[{"needle":".","hn":"^[a-z]{4}\\.test$","pn":"^\\/e\\/[a-z]+$"},"2"]"#, ancestors: true
        )
        let world = try XCTUnwrap(AdvancedContentBlocker.assembleWorld(begin: Self.begin, rulesets: [source], end: Self.end))
        XCTAssertEqual(world.index.hosts, ["a.example", "shop.*"])
        XCTAssertEqual(world.index.ancestors, ["top.example"])
        XCTAssertFalse(world.index.everywhere)

        // No entry: the ruleset is skipped, and what it gives every site is called with its arguments.
        let elsewhere = try run(world.full, host: "other.example")
        XCTAssertEqual(elsewhere.ran, 0)
        XCTAssertEqual(elsewhere.calls, ["zero:first|se\"cond", "one:3"])
        // The light bundle for such sites does the same.
        XCTAssertFalse(world.everywhere.isEmpty)
        XCTAssertEqual(try run(world.everywhere, host: "other.example").calls, ["zero:first|se\"cond", "one:3"])

        // An entry of its own (a host, a subdomain, an entity, a frame under a page, a regex
        // with its path): the ruleset runs as it is, and decides everything itself.
        for (host, top, path) in [
            ("a.example", nil, "/"), ("www.a.example", nil, "/"), ("shop.co.uk", nil, "/"), ("frame.example", "top.example", "/"),
            ("abcd.test", nil, "/e/xyz"),
        ] as [(String, String?, String)] {
            let result = try run(world.full, host: host, top: top, path: path)
            XCTAssertEqual(result.ran, 1, host)
            XCTAssertEqual(result.calls, [], host)
            XCTAssertTrue(world.index.has(host: host, top: top, path: path), host)
        }
        // Not under that page, and not on that path.
        for (host, top, path) in [("frame.example", "nottop.example", "/"), ("abcd.test", nil, "/other"), ("example", nil, "/")] as [(String, String?, String)] {
            XCTAssertEqual(try run(world.full, host: host, top: top, path: path).ran, 0, host)
            XCTAssertFalse(world.index.has(host: host, top: top, path: path), host)
        }
        // The page a `>>` entry names gets the bundle too: its frames come later.
        XCTAssertTrue(world.index.has(host: "top.example", top: nil, path: "/"))
    }

    func testAnExceptionForEverySiteKeepsTheRulesetAsItIs() throws {
        // `*` with an exception (a negative reference) can't be called directly.
        let source = Self.ruleset(hosts: ["*", "a.example"], refs: ["1,-3", "2"])
        let ruleset = AdvancedContentBlocker.ruleset(source)
        XCTAssertEqual(ruleset.guarded, source)
        XCTAssertTrue(ruleset.index.everywhere)
        XCTAssertTrue(ruleset.everywhere.isEmpty)
    }

    func testHostNamesAreTheOnesTheScriptsLookUp() {
        let names = AdvancedContentBlocker.HostIndex.names(of: "www.shop.co.uk")
        XCTAssertEqual(names.hosts, ["www.shop.co.uk", "shop.co.uk", "co.uk", "uk"])
        XCTAssertEqual(names.entities, ["www.shop.co.*", "www.shop.*", "www.*", "shop.co.*", "shop.*", "co.*"])
    }

    @MainActor
    func testTabsOnlyCarryTheScriptsTheirSiteHasEntriesIn() {
        let blocker = AdvancedContentBlocker()
        let controller = WKUserContentController()
        let original = AppSettings.shared.privacy
        defer {
            AppSettings.shared.privacy = original
            blocker.settingsChanged()
        }
        var privacy = original
        privacy.blockAds = true
        privacy.adBlockAllowlist = []
        AppSettings.shared.privacy = privacy
        var needs = AdvancedContentBlocker.Needs()
        needs.main.hosts = ["main.example"]
        needs.isolated.hosts = ["isolated.example"]
        needs.isolated.ancestors = ["page.example"]
        needs.cosmetic.hosts = ["cosmetic.*"]
        blocker.activate(.init(main: "/*main*/", isolated: "/*isolated*/", cosmetic: "/*cosmetic*/", everywhere: "/*everywhere*/", needs: needs))
        blocker.activate(generic: "/*generic*/")
        func names() -> [String] {
            ["generic", "everywhere", "main", "isolated", "cosmetic"].filter { name in
                controller.userScripts.contains { $0.source.contains("/*\(name)*/") }
            }
        }
        // Before it knows where it is going: everything.
        blocker.attach(controller)
        XCTAssertEqual(names(), ["generic", "main", "isolated", "cosmetic"])
        blocker.prepare(controller, for: URL(string: "https://www.other.example/")!)
        XCTAssertEqual(names(), ["generic", "everywhere"])
        blocker.prepare(controller, for: URL(string: "https://www.main.example/")!)
        XCTAssertEqual(names(), ["generic", "main"])
        blocker.prepare(controller, for: URL(string: "https://cosmetic.co.uk/")!)
        XCTAssertEqual(names(), ["generic", "everywhere", "cosmetic"])
        // A frame from a site with entries of its own adds them; nothing is taken away for it.
        blocker.prepareFrame(controller, for: URL(string: "https://isolated.example/embed")!, in: URL(string: "https://cosmetic.co.uk/"))
        XCTAssertEqual(names(), ["generic", "everywhere", "isolated", "cosmetic"])
        blocker.prepareFrame(controller, for: URL(string: "https://main.example/embed")!, in: URL(string: "https://cosmetic.co.uk/"))
        XCTAssertEqual(names(), ["generic", "main", "isolated", "cosmetic"])
        // A page whose frames have entries (`page.example>>`) carries them from the start.
        blocker.prepare(controller, for: URL(string: "https://page.example/")!)
        XCTAssertEqual(names(), ["generic", "everywhere", "isolated"])
        // A pop-up shares its opener's scripts: nothing is taken off for where it goes.
        blocker.share(controller)
        blocker.prepare(controller, for: URL(string: "https://main.example/")!)
        XCTAssertEqual(names(), ["generic", "main", "isolated"])
        blocker.prepare(controller, for: URL(string: "https://other.example/")!)
        XCTAssertEqual(names(), ["generic", "main", "isolated"])
    }
}
