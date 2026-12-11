import XCTest
@testable import Tuff

final class FilterListParserPerformanceTests: XCTestCase {
    private func rules(_ filters: [String]) throws -> [[String: Any]] {
        let result = FilterListParser.parse(filters, validSelectors: { Set($0) })
        return try result.lists.flatMap { source in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(source.utf8)) as? [[String: Any]])
        }
    }

    private func rules(_ filters: String) throws -> [[String: Any]] {
        try rules([filters])
    }

    private func type(_ rule: [String: Any]) -> String? {
        (rule["action"] as? [String: Any])?["type"] as? String
    }

    private func trigger(_ rule: [String: Any]) -> [String: Any]? {
        rule["trigger"] as? [String: Any]
    }

    func testDuplicateBlocksAndExceptionsAcrossListsAreEmittedOnce() throws {
        let source = """
        ||ads.example.test/asset.js$script
        @@||allowed.example.test/asset.js$script
        """
        let rules = try rules([source, source])
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules.map(type), ["block", "ignore-previous-rules"])
    }

    func testNonIdenticalNestedTriggersAreNotDeduplicated() throws {
        let rules = try rules("""
        ||cdn.example.test/asset.js$script,domain=one.example|two.example
        ||cdn.example.test/asset.js$script,domain=one.example
        ||cdn.example.test/asset.js$image,domain=one.example|two.example
        """)
        XCTAssertEqual(rules.count, 3)
        XCTAssertEqual(trigger(rules[0])?["if-domain"] as? [String], ["*one.example", "*two.example"])
        XCTAssertEqual(trigger(rules[1])?["if-domain"] as? [String], ["*one.example"])
        XCTAssertEqual(trigger(rules[0])?["resource-type"] as? [String], ["script"])
        XCTAssertEqual(trigger(rules[2])?["resource-type"] as? [String], ["image"])
    }

    func testNestedArrayOrderRemainsSignificant() throws {
        let rules = try rules("""
        ||cdn.example.test/asset.js$script,domain=one.example|two.example
        ||cdn.example.test/asset.js$script,domain=two.example|one.example
        """)
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(trigger(rules[0])?["if-domain"] as? [String], ["*one.example", "*two.example"])
        XCTAssertEqual(trigger(rules[1])?["if-domain"] as? [String], ["*two.example", "*one.example"])
    }

    func testImportantDuplicateSurvivesNormalBlockAndStaysAfterExceptions() throws {
        let rules = try rules("""
        ||ads.example.test/asset.js$script
        ||ads.example.test/asset.js$script
        @@||ads.example.test/asset.js$script
        ||ads.example.test/asset.js$script,important
        ||ads.example.test/asset.js$script,important
        @@||ads.example.test/asset.js$script
        """)
        XCTAssertEqual(rules.count, 3)
        XCTAssertEqual(rules.map(type), ["block", "ignore-previous-rules", "block"])
        XCTAssertEqual(trigger(rules[0])?["url-filter"] as? String, trigger(rules[2])?["url-filter"] as? String)
    }

    func testDuplicatePageExceptionsRemainLast() throws {
        let source = """
        ||ads.example.test/asset.js$script
        @@||allowed.example.test/asset.js$script
        @@||page.example.test/path$document
        """
        let rules = try rules([source, source])
        XCTAssertEqual(rules.count, 3)
        XCTAssertEqual(rules.map(type), ["block", "ignore-previous-rules", "ignore-previous-rules"])
        XCTAssertNil(trigger(rules[1])?["if-top-url"])
        XCTAssertNotNil(trigger(rules[2])?["if-top-url"])
    }

    func testGeneratedDomainExclusionExceptionsAreDeduplicated() throws {
        let source = "||ads.example.test/asset.js$script,domain=news.example|~allowed.news.example"
        let rules = try rules([source, source])
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules.map(type), ["block", "ignore-previous-rules"])
        XCTAssertEqual(trigger(rules[1])?["if-domain"] as? [String], ["*allowed.news.example"])
    }
}
