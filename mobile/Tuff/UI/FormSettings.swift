import SwiftUI

/// Settings → Addresses and Cards: what Tuff can fill into forms.
struct FormSettings: View {
    @Bindable var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var unlocked = false

    private var store: AutofillStore { .shared }

    var body: some View {
        List {
            if unlocked {
                Section {
                    Toggle("Fill In Addresses and Cards", isOn: $settings.fillForms)
                } footer: {
                    Text("Tuff asks for \(OwnerCheck.method) each time it fills in a card, and never keeps its security code.")
                }
                Section("Addresses") {
                    ForEach(store.addresses(for: PageForms.profile)) { address in
                        NavigationLink(value: SettingsPage.address(address.id)) { row(address.title, address.summary, symbol: "mappin.and.ellipse") }
                    }
                    NavigationLink("Add Address", value: SettingsPage.address(nil))
                }
                Section("Cards") {
                    ForEach(store.cards(for: PageForms.profile)) { card in
                        NavigationLink(value: SettingsPage.card(card.id)) {
                            row(card.label, card.isExpired ? "Expired \(card.expiry)" : "Expires \(card.expiry)", symbol: "creditcard.fill")
                        }
                    }
                    NavigationLink("Add Card", value: SettingsPage.card(nil))
                }
                if store.unavailable { Text("The saved addresses and cards can’t be read right now.").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Addresses and Cards")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !unlocked { if await OwnerCheck.pass("See your saved addresses and cards") { unlocked = true } else { dismiss() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            // Also what the app switcher shows.
            if unlocked { dismiss() }
        }
    }

    private func row(_ title: String, _ detail: String, symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 16, weight: .medium)).lineLimit(1)
                if !detail.isEmpty { Text(detail).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
    }
}

/// An address to add or change. It's saved with Save, not as it's typed.
struct AddressEditor: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    let id: UUID?
    @State private var address = SavedAddress(profile: PageForms.profile)

    var body: some View {
        Form {
            Section {
                field("Name", \.name, .name)
                field("Company", \.organization, .organizationName)
            }
            Section {
                field("Street Address", \.line1, .streetAddressLine1)
                field("Apartment, Suite", \.line2, .streetAddressLine2)
                field("City", \.city, .addressCity)
                field("State or Province", \.state, .addressState)
                field("Postal Code", \.postalCode, .postalCode)
                field("Country", \.country, .countryName)
            }
            Section {
                field("Phone", \.phone, .telephoneNumber, keyboard: .phonePad)
                field("Email", \.email, .emailAddress, keyboard: .emailAddress)
            }
            if let id {
                Button("Delete Address", role: .destructive) {
                    Task {
                        guard await PromptPresenter.present(Prompt(symbol: "trash.fill", title: "Delete this address?", message: address.title,
                                                                   confirmTitle: "Delete", destructive: true)) else { return }
                        AutofillStore.shared.removeAddress(id)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle(id == nil ? "New Address" : "Address")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button("Save") {
                    Haptics.success()
                    AutofillStore.shared.save(address)
                    dismiss()
                }
                .disabled(address.isEmpty)
            }
        }
        .onAppear { if let saved = AutofillStore.shared.addresses.first(where: { $0.id == id }) { address = saved } }
        .leavesInBackground(browser)
    }

    private func field(_ title: String, _ key: WritableKeyPath<SavedAddress, String>, _ type: UITextContentType,
                       keyboard: UIKeyboardType = .default) -> some View {
        TextField(title, text: Binding { address[keyPath: key] } set: { address[keyPath: key] = $0 })
            .textContentType(type)
            .keyboardType(keyboard)
            .textInputAutocapitalization(keyboard == .emailAddress ? .never : .words)
            .autocorrectionDisabled()
    }
}

/// A card to add, or to change. A saved one's number shows only its last four digits.
struct CardEditor: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    let id: UUID?
    @State private var number = ""
    @State private var name = ""
    @State private var expiry = ""
    @State private var nickname = ""

    private var saved: SavedCard? { AutofillStore.shared.cards.first { $0.id == id } }

    var body: some View {
        let isNumberWrong = saved == nil && CardNumber.digits(number).count >= 15 && !CardNumber.isValid(number)
        Form {
            Section {
                if let saved {
                    LabeledContent("Number", value: "•••• \(saved.last4)")
                } else {
                    TextField("Card Number", text: $number)
                        .textContentType(.creditCardNumber)
                        .keyboardType(.numberPad)
                }
                TextField("Expires (MM/YY)", text: $expiry)
                    .textContentType(.creditCardExpiration)
                    .keyboardType(.numbersAndPunctuation)
                TextField("Name on Card", text: $name)
                    .textContentType(.creditCardName)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                TextField("Nickname", text: $nickname)
            } footer: {
                if isNumberWrong {
                    Text("That isn’t a card number. Check it for a slip.").foregroundStyle(.red)
                } else {
                    Text("The card is encrypted on this \(UIDevice.current.localizedModel). Tuff doesn’t ask for the security code: sites do each time.")
                }
            }
            if let saved {
                Button("Delete Card", role: .destructive) {
                    Task {
                        guard await PromptPresenter.present(Prompt(symbol: "trash.fill", title: "Delete this card?", message: saved.label,
                                                                   confirmTitle: "Delete", destructive: true)) else { return }
                        AutofillStore.shared.removeCard(saved.id)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle(id == nil ? "New Card" : "Card")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .bottomBar) { Button("Save", action: save).disabled(card == nil) }
        }
        .onAppear {
            guard let saved else { return }
            (name, expiry, nickname) = (saved.name, saved.expiry, saved.nickname)
        }
        .leavesInBackground(browser)
    }

    /// What's been typed, once it's a card.
    private var card: SavedCard? {
        guard let (month, year) = CardNumber.parseExpiry(expiry) else { return nil }
        if var card = saved {
            (card.expMonth, card.expYear, card.name, card.nickname) = (month, year, name.trimmed, nickname.trimmed)
            return card
        }
        guard CardNumber.isValid(number) else { return nil }
        return SavedCard(profile: PageForms.profile, number: number, name: name.trimmed, expMonth: month, expYear: year, nickname: nickname.trimmed)
    }

    private func save() {
        guard let card, AutofillStore.shared.save(card) else { return }
        Haptics.success()
        dismiss()
    }
}

private extension View {
    /// Back to the start of Settings when Tuff is left, as the list it's opened from does.
    func leavesInBackground(_ browser: Browser) -> some View {
        onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in browser.settingsPath = [] }
    }
}
