import SwiftUI
import XCTest
@testable import Tuff

/// Settings → Appearance: the toolbar, page menu, colours and zoom the user chose.
@MainActor
final class CustomizationTests: XCTestCase {
    private func browser() throws -> Browser {
        let name = "customization-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return Browser(settings: AppSettings(defaults: defaults), hasOwnTabs: true)
    }

    func testChoicesAreKeptAndUnknownOnesLeaveTheRest() throws {
        let name = "customization-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { UserDefaults().removePersistentDomain(forName: name) }
        let first = AppSettings(defaults: defaults)
        XCTAssertNil(first.barLeft)
        first.barLeft = .back
        first.menuTiles = [.share, .closeTab]
        first.trueBlack = true
        let second = AppSettings(defaults: defaults)
        XCTAssertEqual(second.barLeft, .back)
        XCTAssertEqual(second.menuTiles, [.share, .closeTab])

        // As a newer Tuff might leave them.
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: AppSettings.defaultsKey))) as? [String: Any])
        stored["barLeft"] = "teleport"
        stored["menuTiles"] = ["share", "teleport"]
        let values = AppSettings.decode(try JSONSerialization.data(withJSONObject: stored))
        XCTAssertNil(values.barLeft)
        XCTAssertEqual(values.menuTiles, PageAction.standardTiles)
        XCTAssertTrue(values.trueBlack)
    }

    func testTheBarStaysOrHidesCompletely() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let browser = try browser()
        browser.newTab(url: URL(string: "about:blank"))
        browser.settings.barScrolling = .stay
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: RootView(onStatusBarChange: { _ in }).environment(browser))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .seconds(0.8))
        let bar = try XCTUnwrap(browser.bottomBar), slider = try XCTUnwrap(bar.view.subviews.first)
        bar.follow(40, speed: 200)
        bar.follow(40, speed: 3000)
        XCTAssertEqual(slider.frame.minY, 0)
        XCTAssertFalse(browser.barCollapsed)

        browser.settings.barScrolling = .hide
        try await Task.sleep(for: .seconds(0.3))
        XCTAssertEqual(bar.tuckedHeight, 0)
        browser.setBarCollapsed(true)
        try await Task.sleep(for: .seconds(0.7))
        XCTAssertTrue(browser.barCollapsed)
        XCTAssertEqual(slider.frame.minY, bar.view.bounds.height, "nothing of it is left")
        browser.setBarCollapsed(false)
        XCTAssertEqual(slider.frame.minY, 0)
    }

    func testColours() throws {
        let browser = try browser(), dark = UITraitCollection(userInterfaceStyle: .dark), light = UITraitCollection(userInterfaceStyle: .light)
        XCTAssertNil(browser.accent)
        browser.settings.accent = "#E5484D"
        XCTAssertEqual(browser.accent.map(PageColor.hex)?.uppercased(), "E5484D")
        browser.settings.tintStrength = 2
        XCTAssertEqual(browser.barLook.washStrength, PanelGlass.wash * 2)
        browser.settings.barStyle = .solid
        browser.settings.trueBlack = true
        XCTAssertEqual(browser.barLook.fill?.resolvedColor(with: dark), .black)
        XCTAssertNotEqual(browser.barLook.fill?.resolvedColor(with: light), .black)
    }

    func testTheTabsButtonIsWhereItsCardsFlyFrom() {
        XCTAssertEqual(BarRow.tabsCentre(in: 402, swapped: false), 52)
        XCTAssertEqual(BarRow.tabsCentre(in: 402, swapped: true), 350)
    }

    func testSitesWithoutAZoomTakeTheStandardOne() {
        let options = SiteOptions(copying: .shared), before = AppSettings.shared.pageZoom
        defer { AppSettings.shared.pageZoom = before }
        let one = URL(string: "https://zoomed.example"), other = URL(string: "https://plain.example")
        AppSettings.shared.pageZoom = 1.25
        XCTAssertEqual(options.zoom(for: other), 1.25)
        options.setZoom(1, for: one)
        XCTAssertEqual(options.zoom(for: one), 1, "100% is a choice too, when it isn't the standard")
        options.resetZoom(for: one)
        XCTAssertEqual(options.zoom(for: one), 1.25)
    }
}
