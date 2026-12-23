import WebKit
import XCTest
@testable import Tuff

@MainActor
final class SpacesTests: XCTestCase {
    private func makeBrowser() -> Browser {
        Browser(settings: AppSettings(defaults: UserDefaults(suiteName: "tuff.tests.\(UUID().uuidString)")!))
    }

    private func addSpace(_ name: String, to browser: Browser, profile: String? = nil) -> Space {
        browser.startSpace()
        var draft = browser.editedSpace!
        browser.editedSpace = nil
        draft.space.name = name
        draft.newProfile = profile
        browser.save(draft)
        return browser.space
    }

    func testEachSpaceKeepsItsOwnTabsAndTheOneItWasLeftOn() {
        let browser = makeBrowser()
        let home = browser.space
        let a = browser.newTab(url: URL(string: "https://a.example"))
        browser.newTab(url: URL(string: "https://b.example"))
        browser.select(a)
        let work = addSpace("Work", to: browser)
        XCTAssertNotEqual(work.icon, home.icon)
        XCTAssertTrue(browser.tabs.isEmpty)
        XCTAssertNil(browser.selectedID, "a new space starts empty")
        let c = browser.newTab(url: URL(string: "https://c.example"))

        XCTAssertFalse(browser.switchSpace(by: 1))
        XCTAssertTrue(browser.switchSpace(by: -1))
        XCTAssertEqual(browser.spaceID, home.id)
        XCTAssertEqual(browser.selectedID, a.id)
        XCTAssertEqual(browser.tabs.count, 2)
        browser.select(c)
        XCTAssertEqual(browser.spaceID, work.id, "showing a tab shows its space")

        browser.move(c, to: home.id)
        XCTAssertEqual(browser.spaceID, home.id)
        XCTAssertEqual(browser.selectedID, c.id)
        browser.deleteSpace(home.id)
        XCTAssertEqual(browser.spaces.map(\.id), [work.id])
        XCTAssertTrue(browser.allTabs.isEmpty)
        browser.deleteSpace(work.id)
        XCTAssertEqual(browser.spaces.count, 1, "the last space stays")
    }

    func testProfilesHaveTheirOwnWebsiteData() {
        let browser = makeBrowser()
        let a = browser.newTab(url: nil)
        let school = addSpace("School", to: browser, profile: "School")
        let b = browser.newTab(url: nil)
        XCTAssertEqual(browser.profiles.map(\.name), ["Personal", "School"])
        XCTAssertTrue(browser.dataStore(for: a) === WKWebsiteDataStore.default())
        XCTAssertEqual(browser.dataStore(for: b).identifier, school.profileID)
        XCTAssertFalse(browser.canDelete(browser.profiles[1]), "a space is on it")

        // On another profile, its pages load again with that one's data.
        _ = b.webView
        var draft = SpaceDraft(space: school, isNew: false)
        draft.space.profileID = browser.profiles[0].id
        browser.save(draft)
        XCTAssertFalse(b.isLoaded)
        XCTAssertTrue(b.webView.configuration.websiteDataStore === WKWebsiteDataStore.default())
        XCTAssertTrue(browser.canDelete(browser.profiles[1]))
    }

    func testSpacesComeBackAndOldSessionsGoInTheFirst() throws {
        let browser = makeBrowser()
        let a = browser.newTab(url: URL(string: "https://a.example"))
        let work = addSpace("Work", to: browser)
        let b = browser.newTab(url: URL(string: "https://b.example"))
        browser.switchSpace(by: -1)
        let saved = SpacesFile(profiles: browser.profiles, spaces: browser.spaces)
        let session = try JSONDecoder().decode(SessionFile.self, from: JSONEncoder().encode(browser.sessionFile))

        let next = makeBrowser()
        next.restore(from: session, spaces: saved)
        XCTAssertEqual(next.selectedID, a.id)
        next.switchSpace(to: work.id)
        XCTAssertEqual(next.selectedID, b.id)

        let old = Data(#"{"tabs":[{"id":"\#(a.id)","url":"https://a.example","title":"A","lastActive":0}],"selected":"\#(a.id)"}"#.utf8)
        let upgraded = makeBrowser()
        upgraded.restore(from: try JSONDecoder().decode(SessionFile.self, from: old))
        XCTAssertEqual(upgraded.tabs.map(\.id), [a.id])
        XCTAssertEqual(upgraded.selectedID, a.id)
    }

    func testDamagedSpacesAreMadeUsable() {
        let main = UUID()
        let file = SpacesFile(profiles: [], spaces: [Space(name: "Lost", icon: "globe", colorHex: "#111827", profileID: UUID())])
        let repaired = file.repaired(mainProfile: main)
        XCTAssertEqual(repaired.profiles.map(\.id), [main])
        XCTAssertEqual(repaired.spaces.map(\.profileID), [main])
        XCTAssertEqual(SpacesFile(profiles: [], spaces: []).repaired(mainProfile: main).spaces.count, 1)
    }
}
