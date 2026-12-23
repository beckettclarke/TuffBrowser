import UIKit
import XCTest
@testable import Tuff

/// The spaces as sync sees them, and taking in what it made of them.
@MainActor
final class SyncTests: XCTestCase {
    private func page(_ name: String) -> URL { URL(string: "https://\(name).example")! }

    private func makeBrowser() -> Browser {
        let browser = Browser()
        browser.save(browser.newTab(url: page("favourite")), in: .favourites)
        for name in ["one", "two"] { browser.save(browser.newTab(url: page(name)), in: .pinned) }
        _ = browser.makeFolder(named: "Reading", around: browser.pinned[1].id)
        browser.newTab(url: page("open"))
        return browser
    }

    func testSnapshot() {
        let browser = makeBrowser()
        browser.save(browser.newTab(url: URL(string: "file:///notes.html")), in: .pinned)
        browser.newTab(url: nil)
        browser.rename(browser.pinned[0], to: "Uno")
        let folder = browser.pinnedItems.folders[0]
        let snapshot = browser.sidebarSnapshot()
        XCTAssertEqual(snapshot.profiles.map { $0.favorites.map(\.id) }, [browser.favourites.map(\.id)])
        XCTAssertEqual(snapshot.spaces.count, 1)
        XCTAssertEqual(snapshot.spaces[0].pinned.map(\.allIDs), [[browser.pinned[0].id], [folder.id, browser.pinned[1].id]])
        if case .tab(let first) = snapshot.spaces[0].pinned[0] { XCTAssertEqual(first.customTitle, "Uno") }
        XCTAssertEqual(snapshot.spaces[0].tabs.map(\.url), [page("open").absoluteString], "no blank, file or pinned tabs")

        browser.setIncognito(true)
        browser.newTab(url: page("secret"))
        XCTAssertEqual(browser.sidebarSnapshot(), snapshot, "nothing of incognito")
    }

    func testPinnedTabKeepsItsID() {
        let browser = Browser()
        let tab = browser.newTab(url: page("a"))
        browser.save(tab, in: .pinned)
        XCTAssertEqual(browser.pinned.map(\.id), [tab.id])
        XCTAssertEqual(tab.savedID, tab.id)
    }

    func testApplyingWhatIsThereChangesNothing() {
        let browser = makeBrowser()
        browser.save(browser.newTab(url: URL(string: "file:///notes.html")), in: .pinned)
        let blank = browser.newTab(url: nil)
        let folder = browser.pinnedItems.folders[0].id
        browser.updateFolder(folder) { $0.isOpen = true }
        let spaces = browser.spaces, profiles = browser.profiles, tabs = Set(browser.allTabs.map(\.id)), snapshot = browser.sidebarSnapshot()
        for includeTabs in [false, true, true] { browser.applySidebar(snapshot, includeTabs: includeTabs, icons: [:]) }
        XCTAssertEqual(browser.spaces, spaces)
        XCTAssertEqual(browser.profiles.map(\.favourites), profiles.map(\.favourites))
        XCTAssertEqual(Set(browser.allTabs.map(\.id)), tabs)
        XCTAssertEqual(browser.selectedID, blank.id)
    }

    func testChangesFromAnotherDevice() throws {
        let browser = makeBrowser()
        let pins = browser.pinned, open = try XCTUnwrap(browser.openTabs.first { $0.url == page("open") })
        browser.showPage(open)
        var plan = browser.sidebarSnapshot()
        plan.spaces[0].name = "Renamed"
        plan.spaces[0].pinned = [.tab(.init(id: pins[1].id, url: page("moved").absoluteString, title: "Moved", customTitle: nil))]
        let profile = SidebarSnapshot.Profile(id: UUID(), name: "Work", icon: "briefcase.fill", favorites: [])
        plan.profiles.append(profile)
        plan.spaces.append(.init(id: UUID(), name: "Work", icon: "star", colorHex: "#123456", profile: profile.id,
                                 pinned: [], tabs: [.init(id: UUID(), url: page("elsewhere").absoluteString, title: "E", customTitle: nil)]))
        browser.applySidebar(plan, includeTabs: false, icons: [:])
        XCTAssertEqual(browser.spaces.map(\.name), ["Renamed", "Work"])
        XCTAssertEqual(browser.pinned.map(\.url), [page("moved")])
        XCTAssertFalse(browser.allTabs.contains { $0.savedID == pins[0].id }, "the page of a pinned tab that's gone goes too")
        XCTAssertTrue(browser.allTabs.contains { $0 === open })
        XCTAssertFalse(browser.allTabs.contains { $0.url == page("elsewhere") }, "open tabs aren't synced")
        XCTAssertEqual(browser.selectedID, open.id)
        XCTAssertEqual(browser.profiles.last?.icon, "briefcase.fill")

        browser.applySidebar(plan, includeTabs: true, icons: [:])
        XCTAssertEqual(browser.allTabs.filter { $0.spaceID == plan.spaces[1].id }.map(\.url), [page("elsewhere")])
        // Closed there, its space too, and the open tab pinned.
        plan.spaces.removeLast()
        plan.spaces[0].pinned.append(.tab(plan.spaces[0].tabs.removeFirst()))
        browser.applySidebar(plan, includeTabs: true, icons: [:])
        XCTAssertFalse(browser.allTabs.contains { $0.url == page("elsewhere") })
        XCTAssertEqual(open.savedID, open.id)
        XCTAssertEqual(browser.selectedID, open.id)
        XCTAssertEqual(browser.sidebarSnapshot().spaces, plan.spaces)
    }

    func testIconsTravel() throws {
        let host = "icon-\(UUID().uuidString.lowercased()).example", url = URL(string: "https://\(host)")!
        let image = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { UIColor.red.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 20, height: 20)) }
        Favicons.shared.adopt(image, for: url)
        let browser = Browser()
        browser.newTab(url: url)
        browser.becomeMain()
        let encoded = try XCTUnwrap(SyncSidebar().icons()(browser.allTabs[0].id))
        XCTAssertEqual(SyncSidebar.image(fromDataURL: encoded)?.cgImage?.width, 32)
    }
}
