import Foundation

// Saved addresses and cards (`AutofillStore`). A card's number leaves the core only in `cards.fill` and `cards.reveal`,
// which the app asks for after Windows Hello, and never in a list or a log.

extension CoreHandlers {
    static let autofill: [String: CoreServer.Handler] = [
        "contacts.list": { p in AutofillStore.shared.addresses(for: try p.uuid("profile")).map(whole) },
        "contacts.matches": { p in
            let field = try p.string("field")
            guard let label = ContactField.labels[field] else { return nil }
            let found = AutofillStore.shared.addresses(for: try p.uuid("profile")).prefix(8).filter { AutofillValues.contact($0)[field] != nil }
            guard !found.isEmpty else { return nil }
            var answer: [String: Any] = ["addresses": found.map { ["id": $0.id.uuidString, "title": $0.title, "detail": $0.shortSummary] }]
            // With one address, the field's own value can be filled alone.
            if found.count == 1, let value = AutofillValues.contact(found[0])[field]?.first {
                answer["only"] = ["label": label, "symbol": ContactField.symbol(for: field), "value": value]
            }
            return answer
        },
        "contacts.fill": { p in
            let id = try p.uuid("id")
            guard let address = AutofillStore.shared.addresses.first(where: { $0.id == id }) else { return nil }
            if !p.bool("private") { AutofillStore.shared.markAddressUsed(id) }
            let values = AutofillValues.contact(address)
            guard let field = p["field"] as? String else { return values }
            return values[field].map { [field: $0] }
        },
        "contacts.save": { p in
            let profile = try p.uuid("profile"), id = p.optionalUUID("id")
            var address = AutofillStore.shared.addresses.first { $0.id == id } ?? SavedAddress(profile: profile)
            address.name = p.text("name"); address.organization = p.text("organization"); address.line1 = p.text("line1"); address.line2 = p.text("line2")
            address.city = p.text("city"); address.state = p.text("state"); address.postalCode = p.text("postalCode"); address.country = p.text("country")
            address.phone = p.text("phone"); address.email = p.text("email")
            guard !address.isEmpty else { throw CoreError("The address is empty") }
            AutofillStore.shared.save(address)
            return nil
        },
        "contacts.remove": { p in AutofillStore.shared.removeAddress(try p.uuid("id")); return nil },

        "cards.list": { p in AutofillStore.shared.cards(for: try p.uuid("profile")).map(masked) },
        /// The cards to offer in a frame, if it and its page are secure, and which site would get one.
        "cards.matches": { p in
            let origin = try p.url("origin"), page = try p.url("page"), field = try p.string("field")
            guard field.hasPrefix("cc-"), isSecure(origin), isSecure(page) else { return nil }
            let cards = AutofillStore.shared.cards(for: try p.uuid("profile")).filter { !$0.isExpired }
            guard !cards.isEmpty else { return nil }
            let isOther = !PublicSuffix.sameSite(origin.host(percentEncoded: false) ?? "", page.host(percentEncoded: false) ?? " ")
            return ["cards": cards.map(masked), "site": origin.displayHost, "page": page.displayHost, "isOtherSite": isOther]
        },
        /// The card for the site the user was told gets it (`whole`), and its name alone for the page around a payment frame.
        "cards.fill": { p in
            let id = try p.uuid("id")
            guard isSecure(try p.url("origin")), let card = AutofillStore.shared.cards.first(where: { $0.id == id }) else { return nil }
            if !p.bool("private") { AutofillStore.shared.markCardUsed(id) }
            return ["whole": AutofillValues.card(card), "name": AutofillValues.card(card, nameOnly: true)]
        },
        "cards.reveal": { p in
            let id = try p.uuid("id")
            guard let card = AutofillStore.shared.cards.first(where: { $0.id == id }) else { return nil }
            return ["number": card.number]
        },
        "cards.save": { p in
            let profile = try p.uuid("profile"), id = p.optionalUUID("id"), number = CardNumber.digits(p.text("number"))
            guard CardNumber.isValid(number) else { throw CoreError("That card number isn’t right. Check it and try again.") }
            guard let expiry = CardNumber.parseExpiry(p.text("expiry")) else { throw CoreError("Write the expiry date as month and year, like 08/29.") }
            var card = AutofillStore.shared.cards.first { $0.id == id } ?? SavedCard(profile: profile, number: number, name: "", expMonth: expiry.month, expYear: expiry.year)
            (card.number, card.expMonth, card.expYear) = (number, expiry.month, expiry.year)
            card.name = p.text("name").trimmed
            card.nickname = p.text("nickname").trimmed
            guard AutofillStore.shared.save(card) else { throw CoreError("The card couldn’t be saved.") }
            return nil
        },
        "cards.remove": { p in AutofillStore.shared.removeCard(try p.uuid("id")); return nil },
    ]

    private static func isSecure(_ url: URL) -> Bool { AutofillForms.isSecure(scheme: url.scheme ?? "", host: url.host(percentEncoded: false) ?? "") }

    private static func whole(_ a: SavedAddress) -> [String: Any] {
        ["id": a.id.uuidString, "title": a.title, "detail": a.summary, "name": a.name, "organization": a.organization, "line1": a.line1, "line2": a.line2,
         "city": a.city, "state": a.state, "postalCode": a.postalCode, "country": a.country, "phone": a.phone, "email": a.email]
    }

    private static func masked(_ c: SavedCard) -> [String: Any] {
        ["id": c.id.uuidString, "label": c.label, "expiry": c.expiry, "name": c.name, "nickname": c.nickname, "isExpired": c.isExpired]
    }
}
