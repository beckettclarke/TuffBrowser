import XCTest
@testable import Tuff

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
}
