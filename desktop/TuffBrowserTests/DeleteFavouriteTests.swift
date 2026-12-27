import XCTest
@testable import Tuff

/// "Delete Favourite" in a favourite's menu (`BrowserState.deleteFavourites`).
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

        state.deleteFavourites([favourites[1]])
        XCTAssertEqual(profile.favorites.map(\.id), [favourites[0].id, favourites[2].id])
        XCTAssertEqual(space.tabs.count, count, "it doesn't become an ordinary tab")

        state.reopenClosedTab()
        XCTAssertEqual(profile.favorites.count, 3)
        XCTAssertEqual(profile.favorites[1].homeURL, favourites[1].homeURL)
        XCTAssertEqual(profile.favorites[1].customTitle, "Mine")
    }
}
