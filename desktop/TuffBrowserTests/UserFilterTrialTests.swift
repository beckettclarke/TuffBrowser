import WebKit
import XCTest
@testable import Tuff

final class UserFilterTrialTests: XCTestCase {
    @MainActor
    func testWebKitRejectionsKeepTheirOriginalLineNumbers() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: folder))
        var lines = ["! comment", "", "  /[/  ", "##.ad", "news.example#@#.ad"]
        lines += (0..<600).map { "||ads\($0).example^" }
        lines += ["@@||allowed.example^", "@@/[/", "/[/"]
        var calls = 0
        let problems = await ContentBlocker.rejectedUserFilters(lines) { lists in
            calls += 1
            for list in lists {
                let id = UUID().uuidString
                do {
                    _ = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: list)
                } catch { return false }
                try? await store.removeContentRuleList(forIdentifier: id)
            }
            return true
        }
        XCTAssertEqual(problems.map(\.line), [3, 607, 608])
        XCTAssertEqual(problems.map(\.text), ["/[/", "@@/[/", "/[/"])
        XCTAssertTrue(problems.allSatisfy { $0.reason == "WebKit couldn’t compile this rule" })
        XCTAssertLessThan(calls, 60)
    }

    func testOnlyTheIndependentRulesAreBatched() async throws {
        let lines = [
            "||ads.example^", "||ads.example^$badfilter", "##.banner", "#@#.banner",
            "||ads.example^", "||cdn.example^$domain=site.example|~sub.site.example", "@@||ok.example^",
        ]
        func rules(_ lists: [String]) throws -> [NSDictionary] {
            try lists.flatMap { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [NSDictionary]) }
        }
        let expected = try lines.flatMap { line in
            try rules(FilterListParser.parse([line], scriptedGenericHiding: false) { Set($0) }.lists)
        }
        var batches: [[String]] = []
        let problems = await ContentBlocker.rejectedUserFilters(lines) { batches.append($0); return true }
        XCTAssertTrue(problems.isEmpty)
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(try rules(XCTUnwrap(batches.first)), expected)
    }

    func testFailureOnlyInCombinationDoesNotBlameEitherLine() async {
        let lines = ["||first.example^", "||second.example^"]
        var calls = 0
        let problems = await ContentBlocker.rejectedUserFilters(lines) { lists in
            calls += 1
            let json = lists.joined()
            return !(json.contains("first") && json.contains("second"))
        }
        XCTAssertEqual(calls, 3)
        XCTAssertTrue(problems.isEmpty)
    }
}
