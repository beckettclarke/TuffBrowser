import XCTest
@testable import Tuff

@MainActor
final class PrivacyTests: XCTestCase {
    func testBlockingIsOnUntilTurnedOffForASite() {
        let options = SiteOptions(file: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).json"))
        let page = URL(string: "https://www.news.example/story")!, other = URL(string: "https://other.example")!
        XCTAssertTrue(options.blocks(.ads, on: page))
        options.setBlocks(.ads, false, for: page)
        XCTAssertFalse(options.blocks(.ads, on: URL(string: "https://news.example/")!))
        XCTAssertTrue(options.blocks(.trackers, on: page))
        XCTAssertTrue(options.blocks(.ads, on: other))
        options.setBlocks(.ads, true, for: page)
        XCTAssertTrue(options.entries.isEmpty)
    }

    func testSettingsSurviveWhatTheyCantRead() throws {
        var values = AppSettings.decode(nil)
        values.bangs = false
        values.blockTrackers = false
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(values)) as? [String: Any])
        object["searchEngine"] = "an engine from the future"
        object["blockAds"] = nil
        let read = AppSettings.decode(try JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(read.profileID, values.profileID)
        XCTAssertEqual(read.searchEngine, .google)
        XCTAssertFalse(read.bangs)
        XCTAssertFalse(read.blockTrackers)
        XCTAssertTrue(read.blockAds)
    }

    /// A site with no secure version: `HTTPSUpgrade` is tested on the desktop, this app's part of it here.
    func testContinuingToAnInsecureSiteIsRememberedForIt() {
        let tab = WebTab(url: nil)
        let url = URL(string: "http://insecure-\(UUID().uuidString.lowercased()).example/")!
        XCTAssertEqual(HTTPSUpgrade.policy(for: url, incognito: false, upgrades: true, only: true), .errorOnFailure)
        tab.continueInsecurely(to: url)
        XCTAssertEqual(HTTPSUpgrade.policy(for: url, incognito: false, upgrades: true, only: true), .keepAsRequested)
        XCTAssertEqual(tab.url, url)
    }
}
