import CryptoKit
import Foundation
import Observation

/// An address the user saved in Settings → Passwords, or (not saved) one read from their
/// Contacts Me card. Everything `ContactAutofill` fills comes from one of these.
struct SavedAddress: Codable, Identifiable, Equatable {
    var id = UUID()
    var profile: UUID
    var name = ""
    var organization = ""
    var line1 = ""
    var line2 = ""
    var city = ""
    var state = ""
    var postalCode = ""
    var country = ""
    var phone = ""
    var email = ""
    var created = Date()
    var lastUsed: Date?
    /// Read from the Contacts Me card (never stored): "Home", "Work", or "" for the only one.
    var contactsLabel: String?

    init(profile: UUID, name: String = "", organization: String = "", line1: String = "", line2: String = "",
         city: String = "", state: String = "", postalCode: String = "", country: String = "",
         phone: String = "", email: String = "") {
        self.profile = profile
        self.name = name
        self.organization = organization
        self.line1 = line1
        self.line2 = line2
        self.city = city
        self.state = state
        self.postalCode = postalCode
        self.country = country
        self.phone = phone
        self.email = email
    }

    private enum CodingKeys: String, CodingKey {
        case id, profile, name, organization, line1, line2, city, state, postalCode, country, phone, email, created, lastUsed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        profile = try c.decode(UUID.self, forKey: .profile)
        func text(_ key: CodingKeys) -> String { (try? c.decodeIfPresent(String.self, forKey: key)) ?? "" }
        name = text(.name)
        organization = text(.organization)
        line1 = text(.line1)
        line2 = text(.line2)
        city = text(.city)
        state = text(.state)
        postalCode = text(.postalCode)
        country = text(.country)
        phone = text(.phone)
        email = text(.email)
        created = (try? c.decodeIfPresent(Date.self, forKey: .created)) ?? Date()
        lastUsed = try? c.decodeIfPresent(Date.self, forKey: .lastUsed)
    }

    var isEmpty: Bool {
        [name, organization, line1, line2, city, state, postalCode, country, phone, email].allSatisfy { $0.trimmed.isEmpty }
    }

    /// The name, else the first line, for lists.
    var title: String {
        if !name.isEmpty { return name }
        if !line1.isEmpty { return line1 }
        if !email.isEmpty { return email }
        return "Address"
    }

    /// One line of what else it holds.
    var summary: String {
        let place = [line1, [city, state].filter { !$0.isEmpty }.joined(separator: ", ")].filter { !$0.isEmpty && $0 != title }
        return (place + [email, phone].filter { !$0.isEmpty && $0 != title }).joined(separator: " · ")
    }

    /// Shorter, for the suggestion list: the street and town, else the email.
    var shortSummary: String {
        let place = [line1, city].filter { !$0.isEmpty && $0 != title }.joined(separator: ", ")
        return place.isEmpty ? [email, phone].first { !$0.isEmpty && $0 != title } ?? "" : place
    }

    var nameParts: (given: String, family: String) {
        let trimmed = name.trimmed
        guard !trimmed.isEmpty else { return ("", "") }
        if let parts = PersonNameComponentsFormatter().personNameComponents(from: trimmed),
           let given = parts.givenName, !given.isEmpty {
            let family = [parts.middleName, parts.familyName].compactMap { $0 }.joined(separator: " ")
            return (given, family)
        }
        let words = trimmed.split(separator: " ").map(String.init)
        return (words.first ?? "", words.dropFirst().joined(separator: " "))
    }
}

/// A payment card saved in Settings → Passwords. There is deliberately no security code: Tuff
/// never asks for one, keeps one or fills one.
struct SavedCard: Codable, Identifiable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var id = UUID()
    var profile: UUID
    /// Digits only.
    var number: String
    var name = ""
    var expMonth: Int
    /// Four digits.
    var expYear: Int
    var nickname = ""
    var created = Date()
    var lastUsed: Date?

    init(profile: UUID, number: String, name: String, expMonth: Int, expYear: Int, nickname: String = "") {
        self.profile = profile
        self.number = CardNumber.digits(number)
        self.name = name
        self.expMonth = expMonth
        self.expYear = expYear
        self.nickname = nickname
    }

    var brand: CardBrand { CardBrand(number: number) }
    var last4: String { String(number.suffix(4)) }
    /// "Visa •••• 4242" (or the nickname): all of the number anything outside the editor shows.
    var label: String { nickname.isEmpty ? "\(brand.title) •••• \(last4)" : "\(nickname) •••• \(last4)" }
    var expiry: String { String(format: "%02d/%02d", expMonth, expYear % 100) }
    var isExpired: Bool {
        let now = Calendar.current.dateComponents([.year, .month], from: Date())
        return (expYear, expMonth) < (now.year ?? 0, now.month ?? 0)
    }

    // Printing a card (a log line, the debugger, a test failure) never shows its number.
    var description: String { "SavedCard(\(brand.title) •••• \(last4), \(expiry))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["label": label, "expiry": expiry], displayStyle: .struct) }
}

enum CardBrand: String {
    case visa, mastercard, amex, discover, diners, jcb, unionpay, maestro, other

    init(number: String) {
        let d = CardNumber.digits(number)
        func prefix(_ n: Int) -> Int { Int(d.prefix(n)) ?? -1 }
        if d.hasPrefix("4") { self = .visa }
        else if (51...55).contains(prefix(2)) || (2221...2720).contains(prefix(4)) { self = .mastercard }
        else if [34, 37].contains(prefix(2)) { self = .amex }
        else if prefix(4) == 6011 || prefix(2) == 65 || (644...649).contains(prefix(3)) { self = .discover }
        else if (3528...3589).contains(prefix(4)) { self = .jcb }
        else if prefix(2) == 36 || (300...305).contains(prefix(3)) || [38, 39].contains(prefix(2)) { self = .diners }
        else if prefix(2) == 62 { self = .unionpay }
        else if [50, 56, 57, 58].contains(prefix(2)) || d.hasPrefix("6") { self = .maestro }
        else { self = .other }
    }

    var title: String {
        switch self {
        case .visa: "Visa"
        case .mastercard: "Mastercard"
        case .amex: "American Express"
        case .discover: "Discover"
        case .diners: "Diners Club"
        case .jcb: "JCB"
        case .unionpay: "UnionPay"
        case .maestro: "Maestro"
        case .other: "Card"
        }
    }
}

enum CardNumber {
    static func digits(_ text: String) -> String { String(text.filter(\.isASCII).filter(\.isNumber)) }

    /// The Luhn check every card number passes.
    static func passesLuhn(_ number: String) -> Bool {
        let d = digits(number)
        guard !d.isEmpty else { return false }
        var sum = 0
        for (i, ch) in d.reversed().enumerated() {
            var n = Int(String(ch)) ?? 0
            if i % 2 == 1 { n *= 2; if n > 9 { n -= 9 } }
            sum += n
        }
        return sum % 10 == 0
    }

    /// 12 to 19 digits that pass Luhn, with nothing but spaces and dashes between them.
    static func isValid(_ text: String) -> Bool {
        let allowed = text.allSatisfy { $0.isASCII && ($0.isNumber || $0 == " " || $0 == "-") }
        let d = digits(text)
        return allowed && (12...19).contains(d.count) && passesLuhn(d)
    }

    /// "12/34", "12 / 2034", "1234", "12-34" → (12, 2034).
    static func parseExpiry(_ text: String) -> (month: Int, year: Int)? {
        let parts = text.split(whereSeparator: { !$0.isNumber }).map(String.init)
        let month: Int?, yearText: String?
        if parts.count == 2 {
            month = Int(parts[0]); yearText = parts[1]
        } else if parts.count == 1, [4, 6].contains(parts[0].count) {
            month = Int(parts[0].prefix(2)); yearText = String(parts[0].dropFirst(2))
        } else {
            return nil
        }
        guard let month, (1...12).contains(month), let yearText, let raw = Int(yearText) else { return nil }
        let year: Int
        switch yearText.count {
        case 2: year = 2000 + raw
        case 4: year = raw
        default: return nil
        }
        guard (2000...2099).contains(year) else { return nil }
        return (month, year)
    }
}

// MARK: - What goes in each kind of field

/// The values a form field of each kind gets, best first: a text box takes the first that fits
/// its `maxlength`, a `<select>` the first that matches one of its options (by value or text).
enum AutofillValues {
    static func contact(_ a: SavedAddress) -> [String: [String]] {
        var out: [String: [String]] = [:]
        func put(_ kind: String, _ values: [String]) {
            let clean = values.map(\.trimmed).filter { !$0.isEmpty }
            var seen = Set<String>()
            let unique = clean.filter { seen.insert($0).inserted }
            if !unique.isEmpty { out[kind] = unique }
        }
        let name = a.nameParts
        put("name", [a.name])
        put("given-name", [name.given])
        put("family-name", [name.family])
        put("organization", [a.organization])
        put("email", [a.email])
        let region = regionCode(for: a.country)
        let phone = PhoneNumber(a.phone, region: region)
        put("tel", [a.phone, phone.international, phone.national])
        put("tel-country-code", [phone.countryCode.map { "+" + $0 } ?? ""])
        put("tel-national", [phone.national])
        put("tel-area-code", [phone.areaCode ?? ""])
        put("tel-local", [phone.local ?? ""])
        put("tel-local-prefix", [phone.localPrefix ?? ""])
        put("tel-local-suffix", [phone.localSuffix ?? ""])
        put("street-address", [[a.line1, a.line2].filter { !$0.trimmed.isEmpty }.joined(separator: "\n")])
        put("address-line1", [a.line1])
        put("address-line2", [a.line2])
        put("address-level2", [a.city])
        put("address-level1", stateNames(a.state, region: region))
        put("postal-code", [a.postalCode])
        let countries = countryNames(a.country)
        put("country", countries)
        put("country-name", countries)
        return out
    }

    /// The card's values by field kind. The expiry is sent as numbers; the page script writes it
    /// in whatever shape the field asks for (MM/YY, MM / YYYY, a month select…). `nameOnly` leaves
    /// out the number and expiry, for a site the user wasn't told gets the card.
    static func card(_ c: SavedCard, nameOnly: Bool = false) -> [String: Any] {
        let parts = SavedAddress(profile: c.profile, name: c.name).nameParts
        var values: [String: Any] = ["cc-name": c.name, "cc-given-name": parts.given, "cc-family-name": parts.family]
        if !nameOnly {
            values["cc-number"] = c.number
            values["month"] = c.expMonth
            values["year"] = c.expYear
        }
        return values
    }

    // MARK: Countries

    /// The ISO code of a country written as a code or a name (in English or this Mac's language).
    static func regionCode(for country: String) -> String? {
        let text = country.trimmed
        guard !text.isEmpty else { return nil }
        let regions = Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 }
        if text.count == 2, regions.contains(text.uppercased()) { return text.uppercased() }
        let key = normalized(text)
        if let alias = countryAliases[key] { return alias }
        let english = Locale(identifier: "en_US"), here = Locale.current
        return regions.first { code in
            [english, here].contains { normalized($0.localizedString(forRegionCode: code) ?? "") == key }
        }
    }

    /// What a country field might want: the name as saved, the ISO code, the English name, the
    /// name in this Mac's language, and the common short forms.
    static func countryNames(_ country: String) -> [String] {
        let text = country.trimmed
        guard !text.isEmpty else { return [] }
        guard let code = regionCode(for: text) else { return [text] }
        var names = [text.count == 2 ? (Locale(identifier: "en_US").localizedString(forRegionCode: code) ?? text) : text, code]
        names += [Locale(identifier: "en_US"), Locale.current].compactMap { $0.localizedString(forRegionCode: code) }
        names += extraCountryNames[code] ?? []
        return names
    }

    private static let countryAliases: [String: String] = [
        "usa": "US", "unitedstatesofamerica": "US", "us": "US", "america": "US",
        "uk": "GB", "greatbritain": "GB", "england": "GB", "unitedkingdom": "GB",
    ]
    private static let extraCountryNames: [String: [String]] = [
        "US": ["USA", "United States of America"],
        "GB": ["UK", "Great Britain"],
    ]

    // MARK: States and provinces

    /// The state as saved, and its other form (code ↔ name) where Tuff knows it: US states,
    /// Canadian provinces and Australian states.
    static func stateNames(_ state: String, region: String?) -> [String] {
        let text = state.trimmed
        guard !text.isEmpty else { return [] }
        let key = normalized(text)
        let tables = region.flatMap { regionStates[$0].map { [$0] } } ?? Array(regionStates.values)
        for table in tables {
            if let match = table.first(where: { normalized($0.code) == key || normalized($0.name) == key }) {
                return [text, match.code, match.name]
            }
        }
        return [text]
    }

    private static let regionStates: [String: [(code: String, name: String)]] = {
        func parse(_ list: String) -> [(code: String, name: String)] {
            list.split(separator: "|").map { entry in
                let code = entry.prefix(2)
                return (String(code), String(entry.dropFirst(3)))
            }
        }
        return [
            "US": parse("AL Alabama|AK Alaska|AZ Arizona|AR Arkansas|CA California|CO Colorado|CT Connecticut|DE Delaware|FL Florida|GA Georgia|HI Hawaii|ID Idaho|IL Illinois|IN Indiana|IA Iowa|KS Kansas|KY Kentucky|LA Louisiana|ME Maine|MD Maryland|MA Massachusetts|MI Michigan|MN Minnesota|MS Mississippi|MO Missouri|MT Montana|NE Nebraska|NV Nevada|NH New Hampshire|NJ New Jersey|NM New Mexico|NY New York|NC North Carolina|ND North Dakota|OH Ohio|OK Oklahoma|OR Oregon|PA Pennsylvania|RI Rhode Island|SC South Carolina|SD South Dakota|TN Tennessee|TX Texas|UT Utah|VT Vermont|VA Virginia|WA Washington|WV West Virginia|WI Wisconsin|WY Wyoming|DC District of Columbia|PR Puerto Rico"),
            "CA": parse("AB Alberta|BC British Columbia|MB Manitoba|NB New Brunswick|NL Newfoundland and Labrador|NS Nova Scotia|NT Northwest Territories|NU Nunavut|ON Ontario|PE Prince Edward Island|QC Quebec|SK Saskatchewan|YT Yukon"),
            "AU": [("NSW", "New South Wales"), ("VIC", "Victoria"), ("QLD", "Queensland"), ("WA", "Western Australia"),
                   ("SA", "South Australia"), ("TAS", "Tasmania"), ("ACT", "Australian Capital Territory"), ("NT", "Northern Territory")],
        ]
    }()

    /// Lowercased, without accents, spaces or punctuation: how names are compared.
    static func normalized(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US"))
            .lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

/// A phone number taken apart as far as can be done without a phone-number library: the
/// country calling code (written with + or 00, or implied by a North American 10 / 11 digits),
/// the national number, and for North American numbers the area code and local parts.
struct PhoneNumber {
    var countryCode: String?
    var national: String
    var areaCode: String?
    var localPrefix: String?
    var localSuffix: String?

    var local: String? { localPrefix.flatMap { p in localSuffix.map { p + $0 } } }
    var international: String { countryCode.map { "+" + $0 + national } ?? national }

    init(_ text: String, region: String?) {
        let trimmed = text.trimmed
        var digits = CardNumber.digits(trimmed)
        var explicit = trimmed.hasPrefix("+")
        if !explicit, trimmed.hasPrefix("00") { explicit = true; digits.removeFirst(2) }
        if explicit, let code = Self.callingCode(prefixOf: digits) {
            countryCode = code
            national = String(digits.dropFirst(code.count))
        } else if !explicit, digits.count == 11, digits.hasPrefix("1"), region == nil || ["US", "CA"].contains(region!) {
            countryCode = "1"
            national = String(digits.dropFirst())
        } else if !explicit, digits.count == 10, region == nil || ["US", "CA"].contains(region!) {
            countryCode = region == nil ? nil : "1"
            national = digits
        } else {
            national = digits
        }
        let northAmerican = countryCode == "1" || (countryCode == nil && region == nil && national.count == 10)
        if northAmerican, national.count == 10 {
            areaCode = String(national.prefix(3))
            localPrefix = String(national.dropFirst(3).prefix(3))
            localSuffix = String(national.suffix(4))
        }
    }

    /// Country calling codes are a prefix code: at most one of them starts any number.
    private static let callingCodes: Set<String> = Set("""
    1 7 20 27 30 31 32 33 34 36 39 40 41 43 44 45 46 47 48 49 51 52 53 54 55 56 57 58 60 61 62 63 64 65 66 81 82 84 86 90 91 92 93 94 95 98 \
    211 212 213 216 218 220 221 222 223 224 225 226 227 228 229 230 231 232 233 234 235 236 237 238 239 240 241 242 243 244 245 246 248 249 \
    250 251 252 253 254 255 256 257 258 260 261 262 263 264 265 266 267 268 269 290 291 297 298 299 350 351 352 353 354 355 356 357 358 359 \
    370 371 372 373 374 375 376 377 378 380 381 382 383 385 386 387 389 420 421 423 500 501 502 503 504 505 506 507 508 509 590 591 592 593 \
    594 595 596 597 598 599 670 672 673 674 675 676 677 678 679 680 681 682 683 685 686 687 688 689 690 691 692 850 852 853 855 856 880 886 \
    960 961 962 963 964 965 966 967 968 970 971 972 973 974 975 976 977 992 993 994 995 996 998
    """.split(separator: " ").map(String.init))

    private static func callingCode(prefixOf digits: String) -> String? {
        (1...3).lazy.map { String(digits.prefix($0)) }.first { $0.count < digits.count && callingCodes.contains($0) }
    }
}

// MARK: - Store

/// Addresses and payment cards, per profile (Incognito windows use the main window's, as for
/// Saved addresses and payment cards, per profile (Incognito windows use the main window's, as for
/// passwords). Sealed as passwords are (`PasswordStore`): AES-GCM in `autofill.sealed`, with the
/// key stored in the macOS login Keychain on Developer ID-signed builds (`VaultKeyStorage`) or in
/// `autofill.key` (0600) beside it on ad-hoc builds. Nothing here syncs.
///
/// In a web app the store reads Tuff's file read-only (refreshed when Tuff writes it) and never
/// writes it: an app fills from the addresses and cards saved in Tuff and saves nothing.
@Observable
final class AutofillStore {
    static let shared: AutofillStore = WebAppMode.current.map { AutofillStore(webApp: $0) } ?? AutofillStore()

    static let fileName = "autofill.sealed"
    static let keyName = "autofill.key"

    private(set) var addresses: [SavedAddress] = []
    private(set) var cards: [SavedCard] = []

    @ObservationIgnored private let file: URL
    @ObservationIgnored private let keyFile: URL
    @ObservationIgnored private let keychain: VaultKeyBackend?
    @ObservationIgnored private var key: SymmetricKey?
    @ObservationIgnored private let queue = DispatchQueue(label: "tuff.autofill-save")
    @ObservationIgnored private let readOnly: Bool
    /// Set in a web app: whose addresses and cards it shows, and where its snapshot of them is.
    @ObservationIgnored private var webApp: WebAppConfig?
    @ObservationIgnored private var stamp: Date?
    /// The file is there but couldn't be read just now: nothing is written over it.
    @ObservationIgnored private(set) var unavailable = false

    struct Vault: Codable {
        var addresses: [SavedAddress] = []
        var cards: [SavedCard] = []

        init(addresses: [SavedAddress], cards: [SavedCard]) {
            self.addresses = addresses
            self.cards = cards
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            addresses = try c.decodeLossyList(SavedAddress.self, forKey: .addresses) ?? []
            cards = try c.decodeLossyList(SavedCard.self, forKey: .cards) ?? []
        }
    }

    convenience init(folder: URL = Paths.appSupport) {
        self.init(folder: folder, keychain: VaultKeyStorage.defaultBackend(for: folder))
    }

    init(folder: URL, keychain: VaultKeyBackend?) {
        file = folder.appendingPathComponent(Self.fileName)
        keyFile = folder.appendingPathComponent(Self.keyName)
        self.keychain = keychain
        readOnly = false
        load()
    }

    /// A web app's view of Tuff's file: read-only.
    init(webApp app: WebAppConfig) {
        let host = URL(fileURLWithPath: app.hostDataDir, isDirectory: true)
        file = host.appendingPathComponent(Self.fileName)
        keyFile = host.appendingPathComponent(Self.keyName)
        keychain = nil
        readOnly = true
        webApp = app
        load()
    }

    /// The file a web app reads: Tuff's own while its key is on disk beside it (ad-hoc builds),
    /// else the snapshot Tuff writes for the app (`WebAppPasswords.syncAutofillSnapshots`).
    private var readSource: (file: URL, keyFile: URL) {
        guard let webApp, !FileManager.default.fileExists(atPath: keyFile.path) else { return (file, keyFile) }
        return (WebAppPasswords.hostAutofillFile(for: webApp), WebAppPasswords.hostAutofillKeyFile(for: webApp))
    }

    private func load() {
        let (file, keyFile) = readSource
        stamp = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        switch PasswordStore.openSealed(file: file, keyFile: keyFile, keychain: keychain, kind: .autofill, as: Vault.self) {
        case .missing:
            if readOnly { addresses = []; cards = [] }
        case let .opened(vault, key, dropped):
            if let webApp {
                let profile = WebAppPasswords.hostProfile(of: webApp)
                addresses = vault.addresses.filter { $0.profile == profile }
                cards = vault.cards.filter { $0.profile == profile }
                return
            }
            self.key = key
            addresses = vault.addresses
            cards = vault.cards
            if dropped > 0, !readOnly { setAside(keepingOriginal: true) }
        case .unavailable:
            unavailable = true
        case .unreadable:
            if readOnly { addresses = []; cards = [] } else { setAside(keepingOriginal: false) }
        }
    }

    /// In a web app, reads Tuff's file again if Tuff has written it since (one look at its date).
    private func refreshIfReadOnly() {
        guard readOnly else { return }
        let now = (try? readSource.file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if now != stamp { load() }
    }

    private func setAside(keepingOriginal: Bool) {
        let stamp = DataFile.stamp()
        DataFile.setAside(file, keepingOriginal: keepingOriginal, stamp: stamp)
        if FileManager.default.fileExists(atPath: keyFile.path) {
            DataFile.setAside(keyFile, keepingOriginal: keepingOriginal, stamp: stamp)
        } else if let keychain, case .found(let data) = keychain.read(kind: .autofill) {
            let asideKey = keyFile.deletingLastPathComponent().appendingPathComponent("autofill-unreadable-\(stamp).key")
            try? data.write(to: asideKey, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: asideKey.path)
        }
        if !keepingOriginal { keychain?.delete(kind: .autofill) }
        NSLog("Tuff: autofill.sealed couldn’t be read in full; set aside")
    }

    var canWrite: Bool { !readOnly && !unavailable }

    // MARK: Lookup

    private static func recent(_ a: Date?, _ ac: Date, _ b: Date?, _ bc: Date) -> Bool { (a ?? ac) > (b ?? bc) }

    func addresses(for profile: UUID) -> [SavedAddress] {
        refreshIfReadOnly()
        return addresses.filter { $0.profile == profile }.sorted { Self.recent($0.lastUsed, $0.created, $1.lastUsed, $1.created) }
    }

    func cards(for profile: UUID) -> [SavedCard] {
        refreshIfReadOnly()
        return cards.filter { $0.profile == profile }.sorted { Self.recent($0.lastUsed, $0.created, $1.lastUsed, $1.created) }
    }

    // MARK: Changes

    /// Adds the address, or replaces the one with its ID.
    func save(_ address: SavedAddress) {
        guard canWrite else { return }
        var address = address
        address.contactsLabel = nil
        if let index = addresses.firstIndex(where: { $0.id == address.id }) { addresses[index] = address } else { addresses.append(address) }
        persist()
    }

    /// Adds the card, or replaces the one with its ID. The number must pass `CardNumber.isValid`.
    @discardableResult
    func save(_ card: SavedCard) -> Bool {
        guard canWrite, CardNumber.isValid(card.number), (1...12).contains(card.expMonth) else { return false }
        if let index = cards.firstIndex(where: { $0.id == card.id }) { cards[index] = card } else { cards.append(card) }
        persist()
        return true
    }

    func removeCard(_ id: UUID) {
        guard canWrite else { return }
        cards.removeAll { $0.id == id }
        persist()
    }

    func markCardUsed(_ id: UUID) {
        guard canWrite, let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].lastUsed = Date()
        persist()
    }

    func removeAddress(_ id: UUID) {
        guard canWrite else { return }
        addresses.removeAll { $0.id == id }
        persist()
    }

    func markAddressUsed(_ id: UUID) {
        guard canWrite, let index = addresses.firstIndex(where: { $0.id == id }) else { return }
        addresses[index].lastUsed = Date()
        persist()
    }

    // MARK: Import

    /// Adds addresses brought over from another browser to `profile`, skipping ones it already
    /// has (the same name and street, or the same contact details for an address with no street).
    /// Returns how many were added.
    @discardableResult
    func importAddresses(_ imported: [SavedAddress], profile: UUID) -> Int {
        guard canWrite else { return 0 }
        func key(_ a: SavedAddress) -> String {
            let parts = a.line1.trimmed.isEmpty ? [a.name, a.email, a.phone] : [a.name, a.line1, a.postalCode]
            return parts.map { AutofillValues.normalized($0) }.joined(separator: "|")
        }
        var seen = Set(addresses.filter { $0.profile == profile }.map(key))
        var added = 0
        for var address in imported where !address.isEmpty {
            guard seen.insert(key(address)).inserted else { continue }
            address.id = UUID()
            address.profile = profile
            address.created = Date()
            address.contactsLabel = nil
            addresses.append(address)
            added += 1
        }
        if added > 0 { persist() }
        return added
    }

    /// Adds cards brought over from another browser to `profile`. A card it already has (the
    /// same number) only takes a later expiry date. Returns how many were added or renewed.
    @discardableResult
    func importCards(_ imported: [SavedCard], profile: UUID) -> Int {
        guard canWrite else { return 0 }
        var changed = 0
        for var card in imported where CardNumber.isValid(card.number) && (1...12).contains(card.expMonth) {
            if let index = cards.firstIndex(where: { $0.profile == profile && $0.number == card.number }) {
                let old = cards[index]
                guard (card.expYear, card.expMonth) > (old.expYear, old.expMonth) else { continue }
                cards[index].expYear = card.expYear
                cards[index].expMonth = card.expMonth
                changed += 1
                continue
            }
            card.id = UUID()
            card.profile = profile
            card.created = Date()
            cards.append(card)
            changed += 1
        }
        if changed > 0 { persist() }
        return changed
    }

    func removeAll(for profile: UUID) {
        guard canWrite, addresses.contains(where: { $0.profile == profile }) || cards.contains(where: { $0.profile == profile }) else { return }
        addresses.removeAll { $0.profile == profile }
        cards.removeAll { $0.profile == profile }
        persist()
    }

    /// Transfer only when the user explicitly chooses the destination.
    func moveAll(from old: UUID, to new: UUID) {
        guard canWrite, addresses.contains(where: { $0.profile == old }) || cards.contains(where: { $0.profile == old }) else { return }
        for i in addresses.indices where addresses[i].profile == old { addresses[i].profile = new }
        for i in cards.indices where cards[i].profile == old { cards[i].profile = new }
        persist()
    }

    // MARK: Disk

    private func persist() {
        guard !readOnly, !unavailable else { return }
        if key == nil { key = makeKey() }
        let (addresses, cards) = (addresses, cards)
        guard let key, let data = try? JSONEncoder().encode(Vault(addresses: addresses, cards: cards)),
              let sealed = try? AES.GCM.seal(data, using: key).combined else { return }
        let file = file
        let syncWebApps = keychain != nil
        queue.async { [weak self] in
            DataFile.write(sealed, to: file, item: .passwords, permissions: 0o600, retry: { [weak self] in self?.persist() })
            // Web apps can't read the Keychain's key: they read a copy of their profile's.
            if syncWebApps {
                WebAppPasswords.syncAutofillSnapshots(addresses: addresses, cards: cards, hostDataDir: file.deletingLastPathComponent())
            }
        }
    }

    var usesKeychain: Bool { keychain != nil }

    /// The raw 32-byte encryption key for backups, if the vault has one.
    func exportKeyData() -> Data? {
        if let key { return key.withUnsafeBytes { Data($0) } }
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        if let keychain, case .found(let data) = keychain.read(kind: .autofill), data.count == 32 { return data }
        if let data = try? Data(contentsOf: keyFile), data.count == 32 { return data }
        return nil
    }

    /// Waits for writes already queued (quitting, making a backup).
    func flush() { queue.sync {} }

    private func makeKey() -> SymmetricKey? {
        var keychainLocked = false
        if let keychain {
            switch keychain.read(kind: .autofill) {
            case .found(let data) where data.count == 32:
                return SymmetricKey(data: data)
            case .unavailable:
                keychainLocked = true
            case .found, .missing:
                break
            }
        }
        if let data = try? Data(contentsOf: keyFile), data.count == 32 {
            if let keychain, !keychainLocked, keychain.save(data, kind: .autofill) {
                try? FileManager.default.removeItem(at: keyFile)
            }
            return SymmetricKey(data: data)
        }
        // A sealed file without its key can't be read again; never replace that key.
        if FileManager.default.fileExists(atPath: file.path) {
            if keychainLocked {
                DataFile.reportSaveFailure(.passwords, file: file.lastPathComponent, error: VaultKeyError.keychainUnavailable,
                                           retry: { [weak self] in self?.persist() })
            }
            return nil
        }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        // With the Keychain locked, the first key waits beside the vault; opening the vault once
        // the Keychain can be read moves it in (`openSealed`).
        if let keychain, !keychainLocked, keychain.save(data, kind: .autofill) {
            return key
        }
        do {
            try FileManager.default.createDirectory(at: keyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: keyFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        } catch {
            NSLog("Tuff: couldn't save the autofill key: \(error.localizedDescription)")
            DataFile.reportSaveFailure(.passwords, file: file.lastPathComponent, error: error, retry: { [weak self] in self?.persist() })
            return nil
        }
        return key
    }
}
