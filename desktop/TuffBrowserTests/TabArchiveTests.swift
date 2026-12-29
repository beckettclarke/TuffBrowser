import XCTest
@testable import Tuff

final class TabArchiveTests: XCTestCase {
    private func entry(_ daysAgo: Double, now: Date) -> ArchivedTab {
        ArchivedTab(
            id: UUID(), url: URL(string: "https://example.com/\(daysAgo)")!, title: "Page \(daysAgo)",
            spaceID: UUID(), archivedAt: now.addingTimeInterval(-daysAgo * 24 * 3600)
        )
    }

    @MainActor
    func testProfileClearPreservesOtherWindowsClosedTabsAfterSpaceMoves() throws {
        let first = UUID(), second = UUID()
        let windows = [BrowserState.makeWindow(from: .shared), BrowserState.makeWindow(from: .shared)]
        defer { windows.forEach { $0.tearDownAll() } }
        for window in windows {
            let space = window.currentSpace
            for id in [first, second] {
                space.profileID = id
                let tab = Tab(url: URL(string: "https://example.com/\(id)"))
                tab.browser = window
                space.tabs.append(tab)
                window.archive(tab)
                window.close(tab, force: true)
            }
            space.profileID = first
        }
        windows[0].forgetClosedTabs(profileID: first)
        for window in windows {
            XCTAssertEqual(window.archivedTabs.compactMap(\.profileID), [second])
            XCTAssertEqual(window.recentlyClosedForMenu(limit: 10).map { $0.url.lastPathComponent }, [second.uuidString])
        }
    }

    @MainActor
    func testReopeningAfterSpaceMovesUsesOriginalProfile() throws {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        let original = Profile(name: "Original", icon: "person")
        let other = Profile(name: "Other", icon: "star")
        window.profiles = [original, other]
        let moved = window.currentSpace
        moved.profileID = original.id
        let tab = Tab(url: URL(string: "about:blank"))
        tab.browser = window
        moved.tabs = [tab]
        window.archive(tab)
        window.close(tab, force: true)
        moved.profileID = other.id
        XCTAssertNil(window.restoreSession(id: UUID().uuidString))
        window.reopenClosedTab()
        XCTAssertEqual(window.currentProfile.id, original.id)
        XCTAssertEqual(window.currentSpace.tabs.count, 1)
        let archived = try XCTUnwrap(window.archivedTabs.first)
        XCTAssertNotNil(window.restoreArchived(id: archived.id))
        XCTAssertEqual(window.currentSpace.tabs.count, 2)
        XCTAssertTrue(moved.tabs.isEmpty)
    }

    @MainActor
    func testOpeningArchivedTabInSplitKeepsTheCurrentPage() throws {
        let window = BrowserState.makeWindow(from: .shared)
        defer { window.tearDownAll() }
        window.profiles = [Profile(id: window.currentSpace.profileID, name: "Personal", icon: "person")]
        let current = window.newTab(url: nil)
        let original = window.addSpace(select: false)
        let tab = Tab(url: URL(string: "about:blank"))
        original.tabs = [tab]
        window.archive(tab)
        window.close(tab, force: true)
        let entry = try XCTUnwrap(window.archivedTabs.first)
        let restored = try XCTUnwrap(window.restoreArchived(id: entry.id, inSplit: true))
        XCTAssertEqual(window.visibleSplit?.tabs, [current.id, restored.id])
        XCTAssertTrue(window.archivedTabs.isEmpty)
        XCTAssertTrue(original.tabs.isEmpty)
    }

    func testPruneDropsTabsOlderThanThirtyDays() {
        let now = Date()
        let list = [entry(45, now: now), entry(31, now: now), entry(29, now: now), entry(1, now: now)]
        let kept = ArchivedTab.pruned(list, now: now)
        XCTAssertEqual(kept.map(\.title), ["Page 29.0", "Page 1.0"])
    }

    func testPruneKeepsTheNewestPastTheLimit() {
        let now = Date()
        let list = (0..<(ArchivedTab.limit + 5)).map { i in
            ArchivedTab(id: UUID(), url: URL(string: "https://example.com/\(i)")!, title: "\(i)", spaceID: UUID(), archivedAt: now)
        }
        let kept = ArchivedTab.pruned(list, now: now)
        XCTAssertEqual(kept.count, ArchivedTab.limit)
        XCTAssertEqual(kept.first?.title, "5")
        XCTAssertEqual(kept.last?.title, "\(ArchivedTab.limit + 4)")
    }

    func testArchivedTabRoundTripsThroughJSON() throws {
        let original = entry(2, now: Date())
        let decoded = try JSONDecoder().decode(ArchivedTab.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.url, original.url)
        XCTAssertEqual(decoded.spaceID, original.spaceID)
    }
}
