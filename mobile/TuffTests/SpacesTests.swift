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

    /// Pins belong to a space, favourites to the profile; their open tabs aren't cards, and closing one leaves it pinned.
    func testPinnedTabsAndFavourites() throws {
        let browser = makeBrowser()
        let a = browser.newTab(url: URL(string: "https://a.example"))
        let b = browser.newTab(url: URL(string: "https://b.example"))
        let c = browser.newTab(url: URL(string: "https://c.example"))
        browser.save(a, in: .pinned)
        browser.save(b, in: .favourites)
        XCTAssertEqual(browser.openTabs.map(\.id), [c.id])
        XCTAssertTrue(browser.recentTabs.isEmpty)
        let pin = browser.pinned[0], favourite = browser.favourites[0]
        XCTAssertTrue(browser.tab(for: pin) === a)
        browser.close(a)
        XCTAssertEqual(browser.pinned, [pin])
        XCTAssertEqual(browser.tab(for: pin).url, pin.url, "it opens again")

        let next = makeBrowser()
        next.restore(from: browser.sessionFile, spaces: SpacesFile(profiles: browser.profiles, spaces: browser.spaces))
        XCTAssertEqual(next.openTabs.map(\.id), [c.id])
        XCTAssertNotNil(next.openTab(of: favourite))

        browser.moveSaved(favourite.id, to: .pinned, before: pin.id)
        XCTAssertEqual(browser.pinned.map(\.id), [favourite.id, pin.id])
        XCTAssertTrue(browser.favourites.isEmpty)
        browser.unsave(favourite.id)
        XCTAssertNil(b.savedID)
        XCTAssertEqual(browser.openTabs.map(\.id), [b.id, c.id])

        browser.save(c, in: .favourites)
        _ = addSpace("Same profile", to: browser)
        XCTAssertEqual(browser.favourites.count, 1)
        XCTAssertTrue(browser.pinned.isEmpty)
        _ = addSpace("Other profile", to: browser, profile: "Other")
        XCTAssertTrue(browser.favourites.isEmpty)
    }

    /// A link's preview is no tab, and leaves nothing, until it's tapped.
    func testLinkPreview() {
        let browser = makeBrowser()
        let a = browser.newTab(url: URL(string: "https://a.example")), b = browser.newTab(url: URL(string: "https://b.example"))
        let preview = browser.preview(of: URL(string: "https://link.example")!, from: a)
        XCTAssertFalse(browser.recordsHistory(of: preview))
        XCTAssertTrue(browser.dataStore(for: preview) === browser.dataStore(for: a))
        XCTAssertEqual(browser.tabs.map(\.id), [a.id, b.id])
        browser.keep(preview, from: a)
        XCTAssertTrue(browser.recordsHistory(of: preview))
        XCTAssertEqual(browser.tabs.map(\.id), [a.id, preview.id, b.id])
        XCTAssertEqual(browser.selectedID, preview.id)
    }

    func testFoldersOfPinnedTabs() throws {
        let browser = makeBrowser()
        for name in ["a", "b", "c"] { browser.save(browser.newTab(url: URL(string: "https://\(name).example")), in: .pinned) }
        let pins = browser.pinned
        let folder = try XCTUnwrap(browser.makeFolder(named: "Reading", around: pins[1].id))
        XCTAssertEqual(browser.pinnedItems.map(\.id), [pins[0].id, folder, pins[2].id])
        browser.move(pins[0].id, intoFolder: folder)
        XCTAssertEqual(browser.pinned.map(\.id), [pins[1].id, pins[0].id, pins[2].id])
        XCTAssertNotNil(browser.openTab(of: pins[0]), "its page stays open")
        XCTAssertEqual(browser.place(of: pins[0].id), .pinned)

        let inner = try XCTUnwrap(browser.makeFolder(named: "Later", around: pins[0].id))
        browser.move(folder, intoFolder: inner)
        XCTAssertEqual(browser.space.items.folders.map(\.id), [folder, inner], "a folder can’t go inside itself")
        browser.moveFolder(folder, before: pins[0].id)
        XCTAssertEqual(browser.space.items.folders.map(\.id), [folder, inner])
        browser.moveFolder(folder, before: nil)
        XCTAssertEqual(browser.pinnedItems.map(\.id), [pins[2].id, folder])

        let space = try JSONDecoder().decode(Space.self, from: JSONEncoder().encode(browser.space))
        XCTAssertEqual(space, browser.space)
        browser.deleteFolder(folder, keepingTabs: true)
        XCTAssertEqual(browser.pinnedItems.map(\.id), [pins[2].id, pins[1].id, inner])
        browser.deleteFolder(inner, keepingTabs: false)
        XCTAssertEqual(browser.pinned.map(\.id), [pins[2].id, pins[1].id])
        XCTAssertNotNil(browser.openTabs.first { $0.url == pins[0].url }, "an open page isn't lost")

        browser.rename(pins[1], to: " Bee ")
        XCTAssertEqual(browser.pinned[1].displayTitle, "Bee")
    }

    func testLeavingAPinnedPageShows() throws {
        let browser = makeBrowser()
        browser.save(browser.newTab(url: URL(string: "https://a.example/start")), in: .pinned)
        let site = browser.pinned[0], tab = try XCTUnwrap(browser.openTab(of: site))
        tab.load(URL(string: "http://www.a.example/start/#top")!)
        XCTAssertFalse(browser.hasLeft(site, in: tab))
        tab.load(URL(string: "https://a.example/other")!)
        XCTAssertTrue(browser.hasLeft(site, in: tab))
        // Where the site itself sends it is home too, and still is next time.
        tab.savedLanding = tab.url
        XCTAssertFalse(browser.hasLeft(site, in: tab))
        XCTAssertEqual(browser.sessionFile.tabs.first?.landing, tab.url)
        browser.unsave(site.id)
        XCTAssertNil(tab.savedLanding)
    }

    func testFoldersAreMovedAbout() throws {
        let browser = makeBrowser()
        for name in ["a", "b"] { browser.save(browser.newTab(url: URL(string: "https://\(name).example")), in: .pinned) }
        let pins = browser.pinned.map(\.id)
        let outer = try XCTUnwrap(browser.newFolder(named: " Work ")), inner = try XCTUnwrap(browser.newFolder(named: "", in: outer))
        XCTAssertEqual(browser.pinnedItems.map(\.id), pins + [outer])
        XCTAssertEqual(browser.space.items.folders.map(\.name), ["Work", "Folder"])
        browser.updateFolder(outer) { $0.color = "blue" }
        XCTAssertEqual(browser.space.items.folders.first?.tint?.label, "Blue")
        XCTAssertEqual(browser.space.items.folders.map { browser.space.items.path(to: $0) }, ["Work", "Work › Folder"])

        browser.shift(outer, by: -1)
        XCTAssertEqual(browser.pinnedItems.map(\.id), [pins[0], outer, pins[1]])
        browser.shift(pins[0], by: -1)
        XCTAssertEqual(browser.pinnedItems.map(\.id), [pins[0], outer, pins[1]], "it's first already")

        browser.move(pins[1], intoFolder: inner)
        browser.takeOutOfFolder(inner)
        XCTAssertEqual(browser.pinnedItems.map(\.id), [pins[0], outer, inner])

        let home = browser.spaceID, other = Space(name: "Other", icon: "globe", colorHex: "#111827", profileID: browser.space.profileID)
        browser.save(SpaceDraft(space: other, isNew: true))
        browser.switchSpace(to: home)
        let moved = try XCTUnwrap(browser.allTabs.first { $0.savedID == pins[1] })
        browser.select(moved)
        browser.moveItem(inner, toSpace: other.id)
        XCTAssertEqual(moved.spaceID, other.id, "its open tab goes along")
        XCTAssertNotEqual(browser.selectedID, moved.id)
        XCTAssertEqual(browser.spaces.first { $0.id == other.id }?.pinned.map(\.id), [pins[1]])
        XCTAssertEqual(browser.space(with: pins[1])?.id, other.id)
    }

    /// The pinned list as it was before folders.
    func testOldPinnedTabsAreKept() throws {
        let old = Data(##"{"id":"\##(UUID())","name":"Home","icon":"globe","colorHex":"#111827","profileID":"\##(UUID())","pinned":[{"id":"\##(UUID())","url":"https://a.example","title":"A"}]}"##.utf8)
        XCTAssertEqual(try JSONDecoder().decode(Space.self, from: old).pinned.map(\.title), ["A"])
    }

    /// Private tabs are on a store of their own, and leave nothing in the session or once closed.
    func testIncognito() {
        let browser = makeBrowser()
        let a = browser.newTab(url: URL(string: "https://a.example"))
        browser.setIncognito(true)
        XCTAssertTrue(browser.tabs.isEmpty)
        let secret = browser.newTab(url: URL(string: "https://secret.example"))
        XCTAssertTrue(secret.isPrivate)
        XCTAssertFalse(browser.recordsHistory(of: secret))
        let store = browser.dataStore(for: secret)
        XCTAssertFalse(store.isPersistent)
        XCTAssertTrue(browser.dataStore(for: secret) === store)
        secret.siteOptions.setDesktop(!SiteOptions.desktopByDefault, for: secret.url)
        XCTAssertEqual(SiteOptions.shared.wantsDesktop(secret.url), SiteOptions.desktopByDefault)

        let session = browser.sessionFile
        XCTAssertEqual(session.tabs.map(\.id), [a.id])
        XCTAssertEqual(session.selected, a.id)
        XCTAssertNil(session.selections?[Browser.incognitoID])

        XCTAssertFalse(browser.switchSpace(by: 1))
        XCTAssertTrue(browser.switchSpace(by: -1))
        XCTAssertFalse(browser.isIncognito)
        XCTAssertEqual(browser.selectedID, a.id)
        browser.setIncognito(true)
        XCTAssertEqual(browser.selectedID, secret.id, "they stay open meanwhile")
        browser.close(secret)
        let next = browser.newTab(url: nil)
        XCTAssertFalse(browser.dataStore(for: next) === store, "a new session starts clean")
        XCTAssertEqual(next.siteOptions.wantsDesktop(secret.url), SiteOptions.desktopByDefault)
    }

    func testArchivingInIncognitoKeepsTheTabToReturnTo() {
        for hasOwnTabs in [false, true] {
            let settings = AppSettings(defaults: UserDefaults(suiteName: "tuff.tests.\(UUID().uuidString)")!)
            settings.archiveAfterHours = 24
            let browser = Browser(settings: settings, hasOwnTabs: hasOwnTabs)
            let idle = browser.newTab(url: URL(string: "https://idle.example"))
            let home = browser.newTab(url: URL(string: "https://home.example"))
            browser.setIncognito(true)
            let secret = browser.newTab(url: URL(string: "https://secret.example"))

            browser.archiveIdleTabs(now: Date().addingTimeInterval(25 * 3600))

            XCTAssertEqual(browser.archivedTabs.map(\.url), [idle.url!])
            XCTAssertEqual(browser.selectedID, secret.id)
            XCTAssertEqual(browser.sessionFile.selected, home.id)
            browser.setIncognito(false)
            XCTAssertEqual(browser.selectedID, home.id)
        }
    }

    func testIdleTabsAreArchivedAndComeBack() {
        let browser = makeBrowser()
        let old = Date().addingTimeInterval(-25 * 3600)
        let idle = browser.newTab(url: URL(string: "https://idle.example"))
        let pinned = browser.newTab(url: URL(string: "https://pinned.example"))
        browser.save(pinned, in: .pinned)
        let recent = browser.newTab(url: URL(string: "https://recent.example"))
        let home = browser.spaceID
        let showing = browser.newTab(url: URL(string: "https://showing.example"))
        for tab in [idle, pinned, showing] { tab.lastActive = old }
        browser.settings.archiveAfterHours = 0
        browser.archiveIdleTabs()
        XCTAssertTrue(browser.archivedTabs.isEmpty)
        browser.settings.archiveAfterHours = 24
        browser.archiveIdleTabs()
        XCTAssertEqual(browser.archivedTabs.map(\.url), [URL(string: "https://idle.example")!])
        XCTAssertEqual(browser.allTabs.map(\.id), [pinned.id, recent.id, showing.id])

        _ = addSpace("Work", to: browser)
        browser.restore(browser.archivedTabs[0])
        XCTAssertEqual(browser.spaceID, home)
        XCTAssertEqual(browser.selectedTab?.url?.host(), "idle.example")
        XCTAssertTrue(browser.archivedTabs.isEmpty)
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
