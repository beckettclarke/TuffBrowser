import WebKit
import XCTest
@testable import Tuff

private final class PageLoaded: NSObject, WKNavigationDelegate {
    let done: XCTestExpectation
    init(_ done: XCTestExpectation) { self.done = done }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done.fulfill() }
}

/// Address autofill: the sealed store, what each kind of field gets, and the page script's
/// choices (which fields of which form, selects, sections, and never a field the user can't see).
final class AutofillTests: XCTestCase {
    private var folder: URL!
    private let profile = UUID()

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("autofill-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func settle() {
        let done = expectation(description: "written")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    private var sample: SavedAddress {
        SavedAddress(profile: profile, name: "Ada Lovelace", organization: "Analytical Engines", line1: "12 Example Street",
                     line2: "Suite 4", city: "Springfield", state: "California", postalCode: "90210",
                     country: "United States", phone: "+1 (415) 555-0123", email: "ada@example.com")
    }

    // MARK: Store

    func testRemovingProfileDataNeverTransfersIt() {
        let other = UUID()
        let passwords = PasswordStore(folder: folder)
        let autofill = AutofillStore(folder: folder)
        for id in [profile, other] {
            passwords.save(origin: "https://example.com", username: "me", password: id.uuidString, profile: id)
            passwords.neverSave("https://other.example", profile: id)
            autofill.save(SavedAddress(profile: id, name: "Test", line1: "1 Example Road"))
            XCTAssertTrue(autofill.save(SavedCard(profile: id, number: "4242424242424242", name: "Test", expMonth: 1, expYear: 2030)))
        }
        passwords.removeAll(for: profile)
        autofill.removeAll(for: profile)
        passwords.flush()
        autofill.flush()
        let saved = PasswordStore(folder: folder)
        XCTAssertEqual(saved.logins.map(\.password), [other.uuidString])
        XCTAssertFalse(saved.isNever("https://other.example", profile: profile))
        let reopened = AutofillStore(folder: folder)
        XCTAssertEqual(reopened.cards.map(\.profile), [other])
        XCTAssertEqual(reopened.addresses.map(\.profile), [other])
    }

    func testAddressesSealedPerProfileAndReadBack() throws {
        let store = AutofillStore(folder: folder)
        store.save(sample)
        store.save(SavedAddress(profile: UUID(), name: "Someone Else", line1: "1 Other Road"))
        settle()
        let sealed = try Data(contentsOf: folder.appendingPathComponent(AutofillStore.fileName))
        XCTAssertNil(sealed.range(of: Data("Example Street".utf8)), "addresses must not be on disk in the clear")
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(AutofillStore.keyName).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let reopened = AutofillStore(folder: folder)
        XCTAssertEqual(reopened.addresses(for: profile).map(\.line1), ["12 Example Street"])
        XCTAssertEqual(reopened.addresses.count, 2)

        var edited = reopened.addresses(for: profile)[0]
        edited.city = "Shelbyville"
        reopened.save(edited)
        XCTAssertEqual(reopened.addresses(for: profile).map(\.city), ["Shelbyville"], "saving the same ID replaces it")

        let other = UUID()
        reopened.moveAll(from: profile, to: other)
        XCTAssertTrue(reopened.addresses(for: profile).isEmpty)
        XCTAssertEqual(reopened.addresses(for: other).count, 1)
        reopened.removeAddress(edited.id)
        XCTAssertTrue(reopened.addresses(for: other).isEmpty)
    }

    func testUnreadableFileIsSetAsideNotOverwritten() throws {
        let store = AutofillStore(folder: folder)
        store.save(sample)
        settle()
        // Lose the key: the file can't be opened, so it goes aside with nothing written over it.
        try FileManager.default.removeItem(at: folder.appendingPathComponent(AutofillStore.keyName))
        let reopened = AutofillStore(folder: folder)
        XCTAssertTrue(reopened.addresses.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("autofill-unreadable-") }, "\(names)")
    }

    // MARK: Values

    func testValuesForEachKindOfField() {
        let values = AutofillValues.contact(sample)
        XCTAssertEqual(values["given-name"], ["Ada"])
        XCTAssertEqual(values["family-name"], ["Lovelace"])
        XCTAssertEqual(values["organization"], ["Analytical Engines"])
        XCTAssertEqual(values["address-line1"], ["12 Example Street"])
        XCTAssertEqual(values["address-line2"], ["Suite 4"])
        XCTAssertEqual(values["street-address"], ["12 Example Street\nSuite 4"])
        XCTAssertEqual(values["address-level1"], ["California", "CA"])
        XCTAssertEqual(values["tel-country-code"], ["+1"])
        XCTAssertEqual(values["tel-national"], ["4155550123"])
        XCTAssertEqual(values["tel-area-code"], ["415"])
        XCTAssertEqual(values["tel-local"], ["5550123"])
        XCTAssertEqual(values["tel-local-prefix"], ["555"])
        XCTAssertEqual(values["tel-local-suffix"], ["0123"])
        XCTAssertEqual(values["tel"]?.first, "+1 (415) 555-0123")
        XCTAssertTrue(values["country"]?.contains("US") == true)
        XCTAssertEqual(values["country"]?.first, "United States")

        XCTAssertEqual(AutofillValues.regionCode(for: "usa"), "US")
        XCTAssertEqual(AutofillValues.regionCode(for: "de"), "DE")
        XCTAssertEqual(AutofillValues.regionCode(for: "Germany"), "DE")
        XCTAssertEqual(AutofillValues.stateNames("on", region: "CA"), ["on", "ON", "Ontario"])

        let london = PhoneNumber("+44 20 7946 0000", region: "GB")
        XCTAssertEqual(london.countryCode, "44")
        XCTAssertEqual(london.national, "2079460000")
        XCTAssertNil(london.areaCode, "only North American numbers are split")
        let local = PhoneNumber("(415) 555-0123", region: "US")
        XCTAssertEqual(local.countryCode, "1")
        XCTAssertEqual(local.areaCode, "415")
        XCTAssertEqual(PhoneNumber("0049 30 123456", region: nil).countryCode, "49")
    }

    func testMeCardEntriesComeBeforeSavedAddresses() {
        ContactAutofill.shared.testMeCards = [SavedAddress(profile: UUID(), name: "Me Card", email: "me@example.com")]
        defer { ContactAutofill.shared.testMeCards = nil }
        let sources = ContactAutofill.shared.sources(profile: nil)
        XCTAssertEqual(sources.map(\.title), ["Me Card"])
    }

    // MARK: Page script

    /// Loads `body` as https://shop.example in a web view with the contact script, focuses
    /// `#focus`, fills from `sample`, and returns every field's value by id.
    private func fillPage(_ body: String, allFields: Bool = true) throws -> (filled: Int, values: [String: String]) {
        try runPage(body, call: "return window.__tuffContacts.fill(origin, values, allFields)",
                    arguments: ["origin": "https://shop.example", "values": AutofillValues.contact(sample), "allFields": allFields])
    }

    private func runPage(_ body: String, call: String, arguments: [String: Any]) throws -> (filled: Int, values: [String: String]) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(WKUserScript(
            source: ContactAutofill.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: WebEngine.scriptWorld))
        // The script stays quiet without its message handler.
        final class Quiet: NSObject, WKScriptMessageHandler {
            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {}
        }
        configuration.userContentController.add(Quiet(), contentWorld: WebEngine.scriptWorld, name: ContactAutofill.handlerName)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        let loaded = expectation(description: "loaded")
        let waiter = PageLoaded(loaded)
        view.navigationDelegate = waiter
        view.loadHTMLString("<!doctype html><meta charset=utf-8><body style='margin:8px'>\(body)</body>", baseURL: URL(string: "https://shop.example/")!)
        wait(for: [loaded], timeout: 10)

        var filled = -1
        let done = expectation(description: "filled")
        view.callAsyncJavaScript(
            "const f = document.getElementById('focus'); if (f) f.focus(); " + call,
            arguments: arguments,
            in: nil, in: WebEngine.scriptWorld
        ) { result in
            if case .success(let value) = result { filled = (value as? NSNumber)?.intValue ?? -1 }
            done.fulfill()
        }
        wait(for: [done], timeout: 10)

        var values: [String: String] = [:]
        let read = expectation(description: "read")
        view.evaluateJavaScript("JSON.stringify(Object.fromEntries([...document.querySelectorAll('input,select,textarea')].map(e => [e.id, e.value])))") { result, _ in
            if let text = result as? String, let data = text.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] { values = object }
            read.fulfill()
        }
        wait(for: [read], timeout: 10)
        return (filled, values)
    }

    func testFillsTheFormsVisibleFieldsByAutocompleteAndGuesses() throws {
        let page = try fillPage("""
        <form>
          <input id="focus" autocomplete="shipping name">
          <input id="company" name="company">
          <input id="line1" autocomplete="shipping address-line1">
          <input id="line2" autocomplete="shipping address-line2">
          <input id="city" autocomplete="shipping address-level2">
          <select id="state" autocomplete="shipping address-level1"><option value="">--</option><option value="NY">New York</option><option value="CA">California</option></select>
          <input id="zip" autocomplete="shipping postal-code">
          <select id="country" autocomplete="shipping country"><option value="">--</option><option value="CA">Canada</option><option value="US">United States of America</option></select>
          <input id="countryname" autocomplete="shipping country-name">
          <input id="cc" autocomplete="tel-country-code" maxlength="4">
          <input id="national" autocomplete="tel-national">
          <input id="email" type="email" autocomplete="email">
          <input id="billcity" autocomplete="billing address-level2">
          <input id="typed" autocomplete="shipping organization" value="Typed by me">
        </form>
        <input id="outside" autocomplete="email">
        """)
        let v = page.values
        XCTAssertEqual(v["focus"], "Ada Lovelace")
        XCTAssertEqual(v["company"], "Analytical Engines", "a guess from the name attribute")
        XCTAssertEqual(v["line1"], "12 Example Street")
        XCTAssertEqual(v["line2"], "Suite 4")
        XCTAssertEqual(v["city"], "Springfield")
        XCTAssertEqual(v["state"], "CA", "a select matched by its option's text")
        XCTAssertEqual(v["zip"], "90210")
        XCTAssertEqual(v["country"], "US", "matched by the ISO code in the option's value")
        XCTAssertEqual(v["countryname"], "United States", "country-name is a country, not a name")
        XCTAssertEqual(v["cc"], "+1")
        XCTAssertEqual(v["national"], "4155550123")
        XCTAssertEqual(v["email"], "ada@example.com", "an unmarked email belongs to every section")
        XCTAssertEqual(v["billcity"], "", "the billing section isn't the one the user is in")
        XCTAssertEqual(v["typed"], "Typed by me", "what the user typed stays")
        XCTAssertEqual(v["outside"], "", "only the form the user is in")
    }

    /// The classic autofill attack: fields the user can't see, filled with details they never
    /// noticed handing over.
    func testNeverFillsFieldsTheUserCannotSee() throws {
        let page = try fillPage("""
        <form>
          <input id="focus" autocomplete="email">
          <input id="offpage" autocomplete="tel" style="position:absolute;left:-9999px">
          <input id="none" autocomplete="street-address" style="display:none">
          <input id="invisible" autocomplete="organization" style="visibility:hidden">
          <div style="opacity:0.2"><input id="faded" autocomplete="address-level2"></div>
          <input id="seethrough" autocomplete="postal-code" style="opacity:0">
          <div style="height:0;overflow:hidden"><input id="clipped" autocomplete="country"></div>
          <input id="tiny" autocomplete="name" style="width:2px;height:2px">
          <input id="clippath" autocomplete="address-level1" style="clip-path:inset(50%)">
          <div style="height:1400px"></div>
          <input id="belowfold" autocomplete="address-line1">
        </form>
        """)
        let v = page.values
        XCTAssertEqual(v["focus"], "ada@example.com")
        for id in ["offpage", "none", "invisible", "faded", "seethrough", "clipped", "tiny", "clippath"] {
            XCTAssertEqual(v[id], "", "\(id) is hidden and must stay empty")
        }
        XCTAssertEqual(v["belowfold"], "12 Example Street", "a visible field further down the form is filled")
        XCTAssertEqual(page.filled, 2)
    }

    func testReactStyleInputsSeeTheValueAndOnlyFieldFill() throws {
        let page = try fillPage("""
        <form>
          <input id="focus" autocomplete="given-name">
          <input id="family" autocomplete="family-name">
        </form>
        <script>
          // React keeps its own copy of value on the node; the prototype's setter still reaches the DOM.
          const el = document.getElementById('focus');
          Object.defineProperty(el, 'value', { configurable: true, get() { return HTMLInputElement.prototype.__lookupGetter__('value').call(this) }, set(v) { window.__ownSetter = v } });
          el.addEventListener('input', () => { el.dataset.inputs = (Number(el.dataset.inputs || 0) + 1) + '' });
        </script>
        """, allFields: false)
        XCTAssertEqual(page.values["focus"], "Ada")
        XCTAssertEqual(page.values["family"], "", "only the focused field")
        XCTAssertEqual(page.filled, 1)
    }

    // MARK: Cards

    private var card: SavedCard { SavedCard(profile: profile, number: "4242 4242 4242 4242", name: "Ada Lovelace", expMonth: 7, expYear: 2030) }

    func testCardNumbersChecksAndNeverPrinted() {
        XCTAssertTrue(CardNumber.isValid("4242 4242 4242 4242"))
        XCTAssertTrue(CardNumber.isValid("5555-5555-5555-4444"))
        XCTAssertTrue(CardNumber.isValid("378282246310005"))
        XCTAssertFalse(CardNumber.isValid("4242 4242 4242 4241"), "fails Luhn")
        XCTAssertFalse(CardNumber.isValid("4242a4242424242"), "letters")
        XCTAssertFalse(CardNumber.isValid("42424242"), "too short")
        XCTAssertEqual(CardBrand(number: "4242424242424242"), .visa)
        XCTAssertEqual(CardBrand(number: "5555555555554444"), .mastercard)
        XCTAssertEqual(CardBrand(number: "2223003122003222"), .mastercard)
        XCTAssertEqual(CardBrand(number: "378282246310005"), .amex)
        XCTAssertEqual(CardBrand(number: "6011111111111117"), .discover)
        XCTAssertTrue(CardNumber.parseExpiry("07/30")! == (7, 2030))
        XCTAssertTrue(CardNumber.parseExpiry("7 / 2031")! == (7, 2031))
        XCTAssertTrue(CardNumber.parseExpiry("0730")! == (7, 2030))
        XCTAssertNil(CardNumber.parseExpiry("13/30"))
        XCTAssertNil(CardNumber.parseExpiry("07/3"))

        XCTAssertEqual(card.label, "Visa •••• 4242")
        for text in ["\(card)", String(reflecting: card), { var out = ""; dump(card, to: &out); return out }()] {
            XCTAssertFalse(text.contains("4242424242424242"), "a card printed its number: \(text)")
        }
    }

    func testCardsSealedAndOnlyValidOnesSaved() throws {
        let store = AutofillStore(folder: folder)
        XCTAssertTrue(store.save(card))
        XCTAssertFalse(store.save(SavedCard(profile: profile, number: "4242424242424241", name: "", expMonth: 1, expYear: 2030)))
        settle()
        let sealed = try Data(contentsOf: folder.appendingPathComponent(AutofillStore.fileName))
        XCTAssertNil(sealed.range(of: Data("4242424242424242".utf8)), "card numbers must not be on disk in the clear")
        let reopened = AutofillStore(folder: folder)
        XCTAssertEqual(reopened.cards(for: profile).map(\.number), ["4242424242424242"])
        XCTAssertTrue(reopened.cards(for: UUID()).isEmpty, "another profile's cards")
    }

    func testCardsOnlyGoToSecureFrames() {
        XCTAssertTrue(CardAutofill.isSecure(scheme: "https", host: "js.stripe.com"))
        XCTAssertFalse(CardAutofill.isSecure(scheme: "http", host: "shop.example"))
        XCTAssertFalse(CardAutofill.isSecure(scheme: "file", host: ""))
        XCTAssertFalse(CardAutofill.isSecure(scheme: "data", host: ""))
    }

    private func fillCard(_ body: String, focusedFrame: Bool = true) throws -> (filled: Int, values: [String: String]) {
        try runPage(body, call: "return window.__tuffContacts.fillCard(origin, card, inFocused)",
                    arguments: ["origin": "https://shop.example", "card": AutofillValues.card(card), "inFocused": focusedFrame])
    }

    func testCardFieldsByAutocompleteInEveryShapeButNeverTheSecurityCode() throws {
        let page = try fillCard("""
        <form>
          <input id="focus" autocomplete="cc-number">
          <input id="name" autocomplete="cc-name">
          <input id="exp" autocomplete="cc-exp" placeholder="MM / YY">
          <input id="csc" autocomplete="cc-csc">
          <input id="hidden" autocomplete="cc-family-name" style="opacity:0">
        </form>
        <form>
          <input id="elsewhere" autocomplete="cc-name">
        </form>
        """)
        XCTAssertEqual(page.values["focus"], "4242424242424242")
        XCTAssertEqual(page.values["name"], "Ada Lovelace")
        XCTAssertEqual(page.values["exp"], "07 / 30")
        XCTAssertEqual(page.values["csc"], "", "the security code is never filled")
        XCTAssertEqual(page.values["hidden"], "", "a field the user can't see")
        XCTAssertEqual(page.values["elsewhere"], "", "only the form the user is in")
        XCTAssertEqual(page.filled, 3)

        let shapes = try fillCard("""
        <form>
          <input id="focus" autocomplete="cc-number" maxlength="19">
          <select id="month" autocomplete="cc-exp-month"><option value="">Month</option><option value="1">01 - January</option><option value="7">07 - July</option></select>
          <select id="year" autocomplete="cc-exp-year"><option value="">Year</option><option value="2029">2029</option><option value="2030">2030</option></select>
          <input id="exp" autocomplete="cc-exp" maxlength="5">
        </form>
        """)
        XCTAssertEqual(shapes.values["month"], "7")
        XCTAssertEqual(shapes.values["year"], "2030")
        XCTAssertEqual(shapes.values["exp"], "07/30")

        let short = try fillCard("""
        <form>
          <input id="focus" autocomplete="cc-number">
          <input id="exp" autocomplete="cc-exp" maxlength="4">
          <input id="yy" autocomplete="cc-exp-year" maxlength="2">
          <input id="mm" autocomplete="cc-exp-month" placeholder="MM">
        </form>
        """)
        XCTAssertEqual(short.values["exp"], "0730")
        XCTAssertEqual(short.values["yy"], "30")
        XCTAssertEqual(short.values["mm"], "07")
    }

    /// Guesses by name only next to a card number; never a box too short for a number; and in
    /// a payment provider's other frames, only what autocomplete names.
    func testCardGuessesAreCautious() throws {
        let guessed = try fillCard("""
        <form>
          <input id="focus" name="cardNumber" maxlength="19">
          <input id="holder" name="cardholder">
          <select id="mon" name="exp-month"><option value="">MM</option><option>06</option><option>07</option></select>
          <input id="yr" name="exp-year" placeholder="YY">
          <input id="cvv" name="cvv">
          <input id="promo" name="promo-code">
        </form>
        """)
        XCTAssertEqual(guessed.values["focus"], "4242424242424242")
        XCTAssertEqual(guessed.values["holder"], "Ada Lovelace")
        XCTAssertEqual(guessed.values["mon"], "07")
        XCTAssertEqual(guessed.values["yr"], "30")
        XCTAssertEqual(guessed.values["cvv"], "")
        XCTAssertEqual(guessed.values["promo"], "")

        let alone = try fillCard("""
        <form><input id="focus" name="card-holder"><input id="other" name="exp-month"></form>
        """)
        XCTAssertEqual(alone.filled, 0, "no card number in the form: a guess isn't enough")

        let split = try fillCard("""
        <form><input id="focus" name="cardnumber" maxlength="4"><input maxlength="4"></form>
        """)
        XCTAssertEqual(split.filled, 0, "a number split over four boxes isn't filled")

        let otherFrame = try fillCard("""
        <input id="sure" autocomplete="cc-exp"><input id="guess" name="cardholder"><input id="num" name="cardnumber">
        """, focusedFrame: false)
        XCTAssertEqual(otherFrame.values["sure"], "07/30")
        XCTAssertEqual(otherFrame.values["guess"], "", "frames the user isn't in get autocomplete-named fields only")
        XCTAssertEqual(otherFrame.values["num"], "")
    }

    /// The page around a payment provider's frame wasn't the site the suggestion named.
    func testThePageAroundAProvidersFrameGetsTheNameAlone() throws {
        let nameOnly = AutofillValues.card(card, nameOnly: true)
        XCTAssertEqual(Set(nameOnly.keys), ["cc-name", "cc-given-name", "cc-family-name"])
        let page = try runPage("""
        <input id="num" autocomplete="cc-number"><input id="exp" autocomplete="cc-exp">
        <select id="mon" autocomplete="cc-exp-month"><option value="">MM</option><option>07</option></select>
        <input id="year" autocomplete="cc-exp-year"><input id="name" autocomplete="cc-name">
        """, call: "return window.__tuffContacts.fillCard(origin, card, false)",
             arguments: ["origin": "https://shop.example", "card": nameOnly])
        XCTAssertEqual(page.values["name"], "Ada Lovelace")
        for id in ["num", "exp", "mon", "year"] { XCTAssertEqual(page.values[id], "", id) }
        XCTAssertEqual(page.filled, 1)
    }

    func testACardWithoutANameLeavesTheTypedName() throws {
        let nameless = SavedCard(profile: profile, number: "4242424242424242", name: "", expMonth: 7, expYear: 2030)
        let page = try runPage("""
        <form><input id="focus" autocomplete="cc-name" value="Typed by me"><input id="num" autocomplete="cc-number"></form>
        """, call: "return window.__tuffContacts.fillCard(origin, card, true)",
             arguments: ["origin": "https://shop.example", "card": AutofillValues.card(nameless)])
        XCTAssertEqual(page.values["focus"], "Typed by me")
        XCTAssertEqual(page.values["num"], "4242424242424242")
    }
}
