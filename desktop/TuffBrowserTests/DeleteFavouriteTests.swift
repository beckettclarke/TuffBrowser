import XCTest
@testable import Tuff

/// "Delete Favourite" and "Delete Pinned Tab" in a tab's menu (`BrowserState.deleteTabs`).
final class DeleteFavouriteTests: XCTestCase {

    func testDeletesAndReopensInPlace() throws {
        let state = BrowserState.makeIncognito()
        let space = state.spaces[0]
        let profile = try XCTUnwrap(state.profiles.first { $0.id == space.profileID })
        let favourites = try ["a", "b", "c"].map { name in
            let url = try XCTUnwrap(URL(string: "https://\(name).example/"))
            let tab = Tab(url: url, homeURL: url)
            tab.browser = state
            return tab
        }
        favourites[1].customTitle = "Mine"
        profile.favorites = favourites
        let count = space.tabs.count

        // Closing one only unloads it.
        state.close(favourites[1])
        XCTAssertEqual(profile.favorites.map(\.id), favourites.map(\.id))

        state.deleteTabs([favourites[1]])
        XCTAssertEqual(profile.favorites.map(\.id), [favourites[0].id, favourites[2].id])
        XCTAssertEqual(space.tabs.count, count, "it doesn't become an ordinary tab")

        state.reopenClosedTab()
        XCTAssertEqual(profile.favorites.count, 3)
        XCTAssertEqual(profile.favorites[1].homeURL, favourites[1].homeURL)
        XCTAssertEqual(profile.favorites[1].customTitle, "Mine")
    }

    func testDeletesPinnedTabInFolderAndReopensItThere() throws {
        let unified = AppSettings.shared.tabs.unifiedTabArea
        AppSettings.shared.tabs.unifiedTabArea = false
        defer { AppSettings.shared.tabs.unifiedTabArea = unified }
        let state = BrowserState.makeIncognito()
        let space = state.spaces[0]
        let tabs = try ["a", "b", "c"].map { name in
            let url = try XCTUnwrap(URL(string: "https://\(name).example/"))
            let tab = Tab(url: url, homeURL: url)
            tab.browser = state
            return tab
        }
        let folder = Folder(name: "Work", isOpen: true)
        folder.tabs = [tabs[0], tabs[1]]
        space.pinnedItems = [.folder(folder), .tab(tabs[2])]

        state.deleteTabs([tabs[0]])
        XCTAssertEqual(folder.tabs.map(\.id), [tabs[1].id])
        state.reopenClosedTab()
        XCTAssertEqual(folder.tabs.map(\.homeURL), [tabs[0].homeURL, tabs[1].homeURL])

        state.deleteTabs([tabs[2]])
        XCTAssertEqual(space.pinnedItems.count, 1)
        state.reopenClosedTab()
        XCTAssertEqual(space.pinnedItems.last?.tab?.homeURL, tabs[2].homeURL)
    }
}
