import XCTest
@testable import Tuff

/// Regional filter lists (`ContentBlocker.regionalLists`): which are suggested, and how their
/// generic hiding joins the built-in lists' in one script.
final class RegionalListsTests: XCTestCase {
    func testTheMacsLanguagesPickTheLists() {
        XCTAssertEqual(ContentBlocker.suggestedRegionalLists(for: ["de-CH", "en-GB"]).map(\.id), ["de"])
        XCTAssertEqual(ContentBlocker.suggestedRegionalLists(for: ["pt-BR"]).map(\.id), ["es-pt"])
        XCTAssertEqual(ContentBlocker.suggestedRegionalLists(for: ["es", "fr"]).map(\.id), ["es", "es-pt", "fr"])
        XCTAssertEqual(ContentBlocker.suggestedRegionalLists(for: ["nb-NO"]).map(\.id), ["nordic"])
        XCTAssertEqual(ContentBlocker.suggestedRegionalLists(for: ["zh-Hant-TW", "ja"]).map(\.id), ["zh", "ja"])
        XCTAssertTrue(ContentBlocker.suggestedRegionalLists(for: ["en-US"]).isEmpty)
        XCTAssertEqual(Set(ContentBlocker.regionalLists.map(\.id)).count, ContentBlocker.regionalLists.count)
        XCTAssertTrue(ContentBlocker.regionalLists.allSatisfy { $0.url.scheme == "https" })
    }

    /// AdGuard's lists write "every site" as `*##`; with an exception for one site it became an
    /// `if-domain` of `**` beside an `unless-domain`, which WebKit refuses (and with it the list).
    func testStarDomainHidingIsGeneric() {
        let result = FilterListParser.parse(["*##.x-ad\nkomachi.example#@#.x-ad\n*##[data-x]\nkomachi.example#@#[data-x]"]) { Set($0) }
        XCTAssertFalse(result.lists.joined().contains("\"**\""))
        XCTAssertEqual(result.generic.keyed[".x-ad"]?.first?.variants?.first?.excluded, ["komachi.example"])
    }

    func testRegionalHidingJoinsTheBuiltInScript() throws {
        let main = FilterListParser.parse(["##.ad-main\n@@||quiet.example^$generichide"]) { Set($0) }.generic
        let regional = FilterListParser.parse(["##.werbung\n##.ad-main\n##.x > .y"]) { Set($0) }.generic
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("regional-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(regional).write(to: file)
        let merged = ContentBlocker.merging(main, with: [file, file.appendingPathExtension("missing")])
        XCTAssertEqual(merged.simple, [".ad-main", ".werbung"])
        XCTAssertNotNil(merged.keyed[".x"])
        XCTAssertEqual(merged.hideOffHosts, ["quiet.example"])
        XCTAssertNotNil(GenericHiding.script(for: merged))
    }
}
