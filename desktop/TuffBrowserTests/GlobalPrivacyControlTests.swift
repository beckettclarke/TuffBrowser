import WebKit
import XCTest
@testable import Tuff

final class GlobalPrivacyControlTests: XCTestCase {
    func testOffByDefaultAndWhenMissing() throws {
        XCTAssertFalse(PrivacySettings().globalPrivacyControl)
        let saved = try JSONDecoder().decode(PrivacySettings.self, from: Data(#"{"blockAds":false}"#.utf8))
        XCTAssertFalse(saved.globalPrivacyControl)
        XCTAssertFalse(saved.blockAds)
    }

    func testNavigationsNameTheRuleListOnlyWhenOn() {
        let key = "activeContentRuleListActionPatterns"
        let before = AppSettings.shared.privacy.globalPrivacyControl
        defer { AppSettings.shared.privacy.globalPrivacyControl = before }

        AppSettings.shared.privacy.globalPrivacyControl = false
        let off = WKWebpagePreferences()
        GlobalPrivacyControl.activate(on: off)
        XCTAssertNil((off.value(forKey: key) as? [String: Set<String>])?[GlobalPrivacyControl.identifier])

        AppSettings.shared.privacy.globalPrivacyControl = true
        let on = WKWebpagePreferences()
        on.setValue(["someone-else": Set(["*://example.com/*"])], forKey: key)
        GlobalPrivacyControl.activate(on: on)
        let patterns = on.value(forKey: key) as? [String: Set<String>]
        XCTAssertEqual(patterns?[GlobalPrivacyControl.identifier], ["*://*/*"])
        XCTAssertEqual(patterns?["someone-else"], ["*://example.com/*"], "patterns already set are kept")
    }
}
