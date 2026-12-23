import SwiftUI
import XCTest
@testable import Tuff

/// An iPhone's own tabs, apart from those in the spaces.
@MainActor
final class OwnTabsTests: XCTestCase {
    private func page(_ name: String) -> URL { URL(string: "https://\(name).example")! }

    private func makeBrowser(hasOwnTabs: Bool = true) -> Browser {
        Browser(settings: AppSettings(defaults: UserDefaults(suiteName: "tuff.tests.\(UUID().uuidString)")!), hasOwnTabs: hasOwnTabs)
    }

    /// One space with a favourite, a pinned tab and a tab open on the Mac, and another on a profile of its own.
    private func fill(_ browser: Browser) -> (home: UUID, work: UUID) {
        let home = browser.spaceID
        browser.save(browser.newTab(url: page("favourite")), in: .favourites)
        browser.save(browser.newTab(url: page("pinned")), in: .pinned)
        browser.newTab(url: page("mac"), in: home, select: false)
        browser.save(SpaceDraft(space: Space(name: "Work", icon: "briefcase.fill", colorHex: "#7C3AED", profileID: browser.profiles[0].id),
                                isNew: true, newProfile: "Work"))
        let work = browser.spaceID
        browser.newTab(url: page("report"), in: work, select: false)
        browser.switchSpace(to: home)
        return (home, work)
    }

    func testTheCardsAreOnlyThePhonesOwn() throws {
        let browser = makeBrowser(), (home, work) = fill(browser)
        let own = browser.newTab(url: page("own"))
        XCTAssertEqual(browser.openTabs.map(\.id), [own.id])
        XCTAssertFalse(browser.sidebarSnapshot().spaces.flatMap(\.tabs).contains { $0.id == own.id }, "never synced")
        XCTAssertEqual(browser.sidebarSnapshot().spaces.map { $0.tabs.map(\.url) }, [[page("mac").absoluteString], [page("report").absoluteString]])

        // The sidebar on another space leaves the page alone.
        browser.switchSpace(to: work)
        XCTAssertEqual(browser.selectedID, own.id)
        XCTAssertTrue(browser.favourites.isEmpty)
        let report = try XCTUnwrap(browser.openTabs(in: work).first)
        browser.showPage(report)
        XCTAssertEqual(browser.selectedID, report.id)
        XCTAssertEqual(browser.openTabs.map(\.id), [own.id], "still no card")
        XCTAssertEqual(browser.selectedID(in: work), report.id)
        XCTAssertNil(browser.selectedID(in: home))

        // What it opens is the phone's own, signed in as it is.
        let link = browser.openLink(page("link"), from: report)
        XCTAssertEqual(link.spaceID, Browser.ownID)
        XCTAssertEqual(browser.profileID(of: link), browser.profileID(of: report))
        XCTAssertNotEqual(browser.profileID(of: link), browser.profileID(of: own))
        browser.close(report)
        XCTAssertEqual(browser.selectedTab?.spaceID, Browser.ownID, "back to the phone's own")
    }

    func testMovingBetweenThePhoneAndASpace() throws {
        let browser = makeBrowser(), (home, work) = fill(browser)
        let own = browser.newTab(url: page("own")), profile = browser.profileID(of: own)
        browser.save(own, in: .pinned)
        XCTAssertEqual(own.spaceID, home)
        XCTAssertEqual(browser.selectedID, own.id, "still showing")
        XCTAssertTrue(browser.openTabs.isEmpty)
        browser.unsave(own.id)
        XCTAssertTrue(browser.openTabs(in: home).contains { $0 === own })
        browser.move(own, to: work)
        XCTAssertNotEqual(browser.profileID(of: own), profile)
        browser.move(own, to: Browser.ownID)
        XCTAssertEqual(browser.openTabs.map(\.id), [own.id])
        XCTAssertEqual(browser.profileID(of: own), browser.spaces.first { $0.id == work }?.profileID, "signed in as it was")
        browser.showPage(try XCTUnwrap(browser.openTabs(in: work).first))
        browser.deleteSpace(work)
        XCTAssertEqual(browser.selectedID, own.id)
    }

    func testSyncLeavesThemAlone() {
        let browser = makeBrowser()
        _ = fill(browser)
        let own = browser.newTab(url: page("own"))
        var plan = browser.sidebarSnapshot()
        plan.spaces[0].tabs = [.init(id: UUID(), url: page("new").absoluteString, title: "New", customTitle: nil)]
        browser.applySidebar(plan, includeTabs: true, icons: [:])
        XCTAssertEqual(browser.selectedID, own.id)
        XCTAssertEqual(browser.openTabs.map(\.id), [own.id])
        XCTAssertEqual(browser.openTabs(in: plan.spaces[0].id).map(\.url), [page("new")])
    }

    func testTheyComeBackAndOldTabsBecomeThem() throws {
        let browser = makeBrowser(), (_, work) = fill(browser)
        let report = browser.openTabs(in: work)[0], own = browser.openLink(page("own"), from: report)
        browser.showPage(report)
        func next(_ session: SessionFile, _ from: Browser) throws -> Browser {
            let next = makeBrowser()
            next.restore(from: try JSONDecoder().decode(SessionFile.self, from: JSONEncoder().encode(session)),
                         spaces: SpacesFile(profiles: from.profiles, spaces: from.spaces))
            return next
        }
        let again = try next(browser.sessionFile, browser)
        XCTAssertEqual(again.openTabs.map(\.id), [own.id])
        XCTAssertEqual(again.profileID(of: again.openTabs[0]), browser.profileID(of: report))
        XCTAssertEqual(again.selectedID, report.id, "a space's page may be the one showing")

        // Before, they were in the spaces.
        let old = makeBrowser(hasOwnTabs: false), (home, _) = fill(old)
        let upgraded = try next(old.sessionFile, old)
        XCTAssertEqual(Set(upgraded.openTabs.compactMap(\.url)), [page("mac"), page("report")])
        XCTAssertEqual(Set(upgraded.openTabs.map(upgraded.profileID(of:))).count, 2, "each as it was signed in")
        XCTAssertTrue(upgraded.openTabs(in: home).isEmpty)
        XCTAssertNotNil(upgraded.openTab(of: upgraded.pinned[0], in: home))
    }

    /// Pinning on the phone and in a space are two things.
    func testThePhoneHasPinsOfItsOwn() throws {
        let browser = makeBrowser(), (_, work) = fill(browser)
        let before = browser.sidebarSnapshot(), spacePins = browser.pinned
        let own = browser.openLink(page("own"), from: browser.openTabs(in: work)[0]), profile = browser.profileID(of: own)
        browser.showPage(own)
        AppCommand.pin.run(in: browser)
        let pin = try XCTUnwrap(browser.ownPins.first)
        XCTAssertEqual(browser.place(of: own.savedID), .own)
        XCTAssertEqual(own.spaceID, Browser.ownID)
        XCTAssertTrue(browser.openTabs.isEmpty, "a pin is no card")
        XCTAssertEqual(browser.pinned, spacePins)
        XCTAssertEqual(browser.sidebarSnapshot(), before, "never synced")
        browser.applySidebar(before, includeTabs: true, icons: [:])
        XCTAssertEqual(browser.ownPins, [pin])
        XCTAssertEqual(browser.selectedID, own.id)
        XCTAssertFalse(browser.drop(DraggedTab(id: pin.id), in: .pinned, before: nil))
        XCTAssertFalse(browser.drop(DraggedTab(id: spacePins[0].id), in: .own, before: nil))

        // Closed, and back in the next launch, it opens signed in as it was, whichever space the sidebar is on.
        browser.close(own)
        let next = makeBrowser()
        next.restore(from: browser.sessionFile, spaces: try JSONDecoder().decode(SpacesFile.self, from: JSONEncoder().encode(browser.spacesFile)))
        XCTAssertEqual(next.ownPins, [pin])
        next.showFromShelf(pin)
        XCTAssertEqual(next.selectedTab?.spaceID, Browser.ownID)
        XCTAssertEqual(next.selectedTab.map(next.profileID(of:)), profile)
        XCTAssertTrue(next.openTab(of: pin) === next.selectedTab)
        AppCommand.pin.run(in: next)
        XCTAssertTrue(next.ownPins.isEmpty)
        XCTAssertEqual(next.openTabs.map(\.id), [next.selectedID], "unpinned, it's a card")
    }

    func testClosedArchivedAndPrivateTabs() {
        let browser = makeBrowser(), (home, work) = fill(browser)
        let own = browser.newTab(url: page("own"))
        browser.close(own)
        browser.reopenClosedTab()
        XCTAssertEqual(browser.openTabs.map(\.url), [page("own")])
        browser.switchSpace(to: work)
        browser.clearTabs()
        XCTAssertTrue(browser.openTabs(in: work).isEmpty)
        XCTAssertEqual(browser.openTabs.count, 1, "clearing a space leaves the phone's own")
        browser.reopenClosedTab()
        XCTAssertEqual(browser.selectedTab?.spaceID, work)

        browser.setIncognito(true)
        let secret = browser.newTab(url: page("secret"))
        XCTAssertTrue(browser.openPopup(configuration: .init(), from: secret).isPrivate)
        XCTAssertEqual(browser.sessionFile.selected.flatMap { id in browser.allTabs.first { $0.id == id }?.spaceID }, work)
        browser.switchSpace(to: home)
        XCTAssertFalse(browser.isIncognito)
        XCTAssertEqual(browser.spaceID, home)
        XCTAssertEqual(browser.openTabs.map(\.url), [page("own")])
    }

    /// The row of spaces goes from the cards to each space's sidebar, and picking a page there closes the tab view.
    func testTheSidebarInTheTabView() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = makeBrowser(), (home, work) = fill(browser)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for (name, colour) in [("One", "gold"), ("Two", "pink"), ("Three", "teal")] {
            browser.newTab(url: URL(string: "data:text/html,<title>\(name)</title><body style='background:\(colour)'><h1>\(name)</h1>"))
            try await Task.sleep(for: .seconds(0.6))
        }
        browser.showTabs()
        try await Task.sleep(for: .seconds(0.8))
        let switcher = try XCTUnwrap(browser.tabSwitcher)
        XCTAssertEqual(switcher.cards.map(\.tab.displayTitle), ["One", "Two", "Three"])
        let two = switcher.cards[1].tab
        for name in ["a", "b"] { browser.save(WebTab(url: page(name)), in: .own) }
        browser.save(two, in: .own)
        XCTAssertEqual(switcher.cards.map(\.tab.displayTitle), ["One", "Three"])
        browser.unsave(two.id)
        XCTAssertEqual(switcher.cards.count, 3)
        XCTAssertFalse(browser.switchSpace(by: -1))
        XCTAssertTrue(browser.switchSpace(by: 1))
        XCTAssertTrue(browser.showsShelf)
        XCTAssertEqual(browser.spaceID, home)
        try await Task.sleep(for: .seconds(0.8))
        XCTAssertTrue(browser.switchSpace(by: 1))
        XCTAssertEqual(browser.spaceID, work)
        XCTAssertFalse(browser.switchSpace(by: 1))
        XCTAssertEqual(switcher.cards.count, 3, "the cards stay as they were")
        try await Task.sleep(for: .seconds(0.8))

        browser.openSearchFromSidebar()
        XCTAssertFalse(browser.showsTabs)
        browser.open(page("new"))
        XCTAssertEqual(browser.selectedTab?.spaceID, work, "New Tab in a space opens there")
        try await Task.sleep(for: .seconds(0.8))
        browser.showTabs()
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(switcher.cards.count, 3)
        browser.showSidebar(of: work)
        browser.showOwnTabs()
        XCTAssertFalse(browser.showsShelf)
        browser.hideTabs()
        XCTAssertEqual(browser.selectedTab?.url?.host(), "new.example")
        try await Task.sleep(for: .seconds(0.6))
        browser.closeAll()
    }
}
