import XCTest
@testable import Tuff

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
        let autofill = AutofillStore(folder: folder)
        for id in [profile, other] {
            autofill.save(SavedAddress(profile: id, name: "Test", line1: "1 Example Road"))
            XCTAssertTrue(autofill.save(SavedCard(profile: id, number: "4242424242424242", name: "Test", expMonth: 1, expYear: 2030)))
        }
        autofill.removeAll(for: profile)
        autofill.flush()
        let reopened = AutofillStore(folder: folder)
        XCTAssertEqual(reopened.cards.map(\.profile), [other])
        XCTAssertEqual(reopened.addresses.map(\.profile), [other])
    }

    func testAddressesSealedPerProfileAndReadBack() throws {
        let store = AutofillStore(folder: folder, keychain: nil)
        store.save(sample)
        store.save(SavedAddress(profile: UUID(), name: "Someone Else", line1: "1 Other Road"))
        settle()
        let sealed = try Data(contentsOf: folder.appendingPathComponent(AutofillStore.fileName))
        XCTAssertNil(sealed.range(of: Data("Example Street".utf8)), "addresses must not be on disk in the clear")
        #if !os(Windows)
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(AutofillStore.keyName).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        #endif

        let reopened = AutofillStore(folder: folder, keychain: nil)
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
        let store = AutofillStore(folder: folder, keychain: nil)
        store.save(sample)
        settle()
        // Lose the key: the file can't be opened, so it goes aside with nothing written over it.
        try FileManager.default.removeItem(at: folder.appendingPathComponent(AutofillStore.keyName))
        let reopened = AutofillStore(folder: folder, keychain: nil)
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

}
