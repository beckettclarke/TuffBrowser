import WebKit
import XCTest
@testable import Tuff

/// Filling addresses and cards: the script is tested on the desktop, this app's part of it here.
@MainActor
final class FormTests: XCTestCase {
    private var window: UIWindow!
    private var tab: WebTab!
    private let store = AutofillStore.shared
    private let address = SavedAddress(profile: PageForms.profile, name: "Ada Lovelace", line1: "12 Example Street", city: "Springfield", email: "ada@example.com")
    private let card = SavedCard(profile: PageForms.profile, number: "4242424242424242", name: "Ada Lovelace", expMonth: 4, expYear: 2031, nickname: "")

    override func setUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        store.save(address)
        store.save(card)
        tab = WebTab(url: nil)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        tab.webView.frame = window.bounds
        window.rootViewController?.view.addSubview(tab.webView)
    }

    override func tearDown() async throws {
        store.removeAddress(address.id)
        store.removeCard(card.id)
        window.isHidden = true
        window = nil
        tab = nil
    }

    private func open(_ body: String, on site: String = "https://shop.example/") async throws {
        tab.webView.loadHTMLString("<!doctype html><meta name=viewport content='width=device-width'><body>\(body)</body>", baseURL: URL(string: site))
        for _ in 0..<400 {
            try await Task.sleep(for: .milliseconds(50))
            if (try? await run("return document.readyState === 'complete' ? location.href : ''")) as? String == site { return }
        }
        XCTFail("the page didn't load")
    }

    private func run(_ script: String) async throws -> Any? {
        try await tab.webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: WebEngine.scriptWorld)
    }

    private func focus(_ id: String, touched: Bool = true) async throws {
        if touched { (tab.webView as? PageWebView)?.touchedForTests() }
        _ = try await run("document.activeElement.blur(); document.getElementById('\(id)').focus(); return ''")
        if touched {
            for _ in 0..<40 where tab.formSuggestions == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
        } else {
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    private func value(_ id: String) async throws -> String? { try await run("return document.getElementById('\(id)').value") as? String }

    private let form = """
    <form><input id=name autocomplete=name><input id=street autocomplete=address-line1><input id=mail autocomplete=email>
    <input id=hidden autocomplete=address-level2 style="position:absolute;left:-9999px"></form>
    <form><input id=number autocomplete=cc-number><input id=expiry autocomplete=cc-exp><input id=code autocomplete=cc-csc></form>
    """

    func testFillsAnAddressOnlyWhereAsked() async throws {
        try await open(form)
        try await focus("street", touched: false)
        XCTAssertNil(tab.formSuggestions, "a page that moves the focus itself gets nothing offered")
        try await focus("street")
        let suggestions = try XCTUnwrap(tab.formSuggestions)
        guard case .addresses(let offered) = suggestions.choices else { return XCTFail("not addresses") }
        XCTAssertTrue(offered.contains { $0.id == address.id })
        XCTAssertEqual(suggestions.origin, "https://shop.example")
        await PageForms.fill(suggestions, address: address, in: tab)
        let filled = [try await value("name"), try await value("street"), try await value("mail"), try await value("hidden"), try await value("number")]
        XCTAssertEqual(filled, ["Ada Lovelace", "12 Example Street", "ada@example.com", "", ""])
        XCTAssertNil(tab.formSuggestions)
    }

    func testFillsACardButNeverItsCode() async throws {
        try await open(form)
        try await focus("number")
        let suggestions = try XCTUnwrap(tab.formSuggestions)
        XCTAssertTrue(suggestions.isForCards)
        XCTAssertFalse(suggestions.crossSite)
        await PageForms.fill(suggestions, card: card, in: tab)
        let filled = [try await value("number"), try await value("expiry"), try await value("code"), try await value("street")]
        XCTAssertEqual(filled, ["4242424242424242", "04/31", "", ""])
    }

    func testOffersNoCardsOnAnInsecurePageOrOnceTurnedOff() async throws {
        try await open(form, on: "http://shop.example/")
        try await focus("number")
        XCTAssertNil(tab.formSuggestions)
        AppSettings.shared.fillForms = false
        defer { AppSettings.shared.fillForms = true }
        try await open(form)
        try await focus("number")
        XCTAssertNil(tab.formSuggestions)
    }

    /// Between asking for Face ID and filling, the page may have become another.
    func testACardIsntFilledOnceThePageHasGone() async throws {
        try await open(form)
        try await focus("number")
        let suggestions = try XCTUnwrap(tab.formSuggestions)
        try await open(form, on: "https://elsewhere.example/")
        await PageForms.fill(suggestions, card: card, in: tab)
        let number = try await value("number")
        XCTAssertEqual(number, "")
    }
}
