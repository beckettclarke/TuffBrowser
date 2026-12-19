import AppKit
import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers

/// Settings → Passwords: the switch, every saved sign-in (searchable, editable), the sites
/// never to save for, CSV import / export, and the addresses and cards forms are filled with. Showing,
/// copying, editing or exporting a password asks for Touch ID or the Mac's password first, then
/// stays unlocked for five minutes.
struct PasswordsPage: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings
    @Environment(SettingsRouter.self) private var router: SettingsRouter?
    @State private var store = PasswordStore.shared
    @State private var autofill = AutofillStore.shared
    @State private var query = ""
    @State private var onlyIssues = false
    @State private var profileID: UUID?
    @State private var revealed: Set<UUID> = []
    @State private var catalog = LoginCatalog()

    /// Until when the passwords stay unlocked.
    private static var unlockedUntil: Date?

    var body: some View {
        @Bindable var settings = settings
        let profiles = state.profiles
        let preferred = profileID ?? router?.activeProfileID ?? state.bookmarksProfileID ?? profiles.first?.id
        let profile = preferred.flatMap { id in profiles.contains(where: { $0.id == id }) ? id : nil } ?? profiles.first?.id
        SettingsPage(title: "Passwords", subtitle: "Sign-ins Tuff saves and fills in for you.") {
            SettingsGroup(footer: "Turn this off if a password manager extension such as 1Password saves and fills your passwords.") {
                SwitchRow(
                    title: "Save and fill passwords",
                    detail: "Offer to save a password when you sign in, and suggest saved ones in sign-in forms.",
                    isOn: $settings.privacy.passwords
                )
                if profiles.count > 1, let profile {
                    SettingsRow(title: "Profile", detail: "Each profile keeps its own passwords.") {
                        TuffMenu(
                            selection: Binding(get: { profile }, set: { profileID = $0; router?.activeProfileID = $0; revealed = [] }),
                            options: profiles.map(\.id),
                            label: { id in profiles.first { $0.id == id }?.name ?? "Profile" }
                        )
                    }
                }
            }

            contactAutofillGroup(profile: profile)
            if let profile { cardsGroup(profile: profile) }

            if let profile {
                healthGroup(profile: profile)
                savedGroup(profile: profile)
                neverGroup(profile: profile)
                transferGroup(profile: profile)
            }
        }
        .onChange(of: router?.activeProfileID) { _, newValue in
            if let newValue, newValue != profileID {
                profileID = newValue
                revealed = []
            }
        }
    }

    // MARK: Contact autofill

    @ViewBuilder
    private func contactAutofillGroup(profile: UUID?) -> some View {
        let auth = ContactAutofill.shared.authorizationStatus
        let useMe = settings.privacy.contactsMeCard && auth == .authorized
        let me = settings.privacy.contactAutofill && useMe ? ContactAutofill.shared.meCards() : []
        let saved = profile.map { autofill.addresses(for: $0) } ?? []
        SettingsGroup(
            title: "Addresses",
            footer: "Addresses are encrypted on this Mac and never sent anywhere until you pick one in a form. Tuff fills only the fields you can see in the form you’re in."
        ) {
            SwitchRow(
                title: "Autofill contact details",
                detail: "Suggest your name, email, phone number and address in web forms.",
                symbol: "person.crop.circle",
                isOn: Binding(
                    get: { settings.privacy.contactAutofill },
                    set: { enabled in
                        settings.privacy.contactAutofill = enabled
                        if enabled, settings.privacy.contactsMeCard, auth == .notDetermined {
                            ContactAutofill.shared.requestAccess { granted in settings.privacy.contactsMeCard = granted }
                        }
                    }
                )
            )
            if settings.privacy.contactAutofill {
                SwitchRow(
                    title: "Use my Me card",
                    detail: me.isEmpty ? "Also suggest the details on your card in Contacts." : me.map(\.title).first.map { "\($0) · from Contacts" },
                    symbol: "person.text.rectangle",
                    isOn: Binding(
                        get: { useMe },
                        set: { enabled in
                            if enabled {
                                settings.privacy.contactsMeCard = true
                                ContactAutofill.shared.requestAccess { granted in settings.privacy.contactsMeCard = granted }
                            } else {
                                settings.privacy.contactsMeCard = false
                            }
                        }
                    )
                )
                if settings.privacy.contactsMeCard, auth == .denied || auth == .restricted {
                    SettingsRow(
                        title: "Contacts access is off",
                        detail: "Allow Tuff in System Settings → Privacy & Security → Contacts to fill your Me card.",
                        symbol: "exclamationmark.triangle"
                    ) {
                        Button("Open Contacts Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(TuffButtonStyle())
                    }
                } else if useMe, me.isEmpty {
                    SettingsRow(
                        title: "No Me card found",
                        detail: "Open Contacts, select your card, and choose Card → Make This My Card.",
                        symbol: "person.crop.circle.badge.questionmark"
                    )
                }
                ForEach(saved) { address in
                    SettingsRow(title: address.title, detail: address.summary.isEmpty ? nil : address.summary, symbol: "house") {
                        IconButton(symbol: "pencil", size: 11, side: 24, help: "Edit") { editAddress(address) }
                        IconButton(symbol: "trash", size: 11, side: 24, help: "Delete") { deleteAddress(address) }
                    }
                }
                if let profile {
                    SettingsRow(
                        title: saved.isEmpty ? "No saved addresses" : "Add another address",
                        detail: saved.isEmpty ? "Save one to fill forms without a Me card." : nil,
                        symbol: "plus.circle"
                    ) {
                        Button("Add…") { editAddress(SavedAddress(profile: profile)) }
                            .buttonStyle(TuffButtonStyle())
                            .disabled(!autofill.canWrite)
                    }
                }
            }
        }
    }

    private func editAddress(_ address: SavedAddress) {
        Task { @MainActor in await AddressEditor.edit(address, host: .settings) }
    }

    private func deleteAddress(_ address: SavedAddress) {
        Task { @MainActor in
            let confirmed = await PromptPresenter.present(Prompt(
                host: .settings, symbol: "trash.fill", symbolColor: .red,
                title: "Delete this address?",
                message: "\(address.title) won’t be suggested in forms any more. It can’t be brought back.",
                confirmTitle: "Delete", destructive: true
            ))
            guard confirmed else { return }
            withAnimation(Motion.snappy) { autofill.removeAddress(address.id) }
        }
    }

    // MARK: Cards

    private func cardsGroup(profile: UUID) -> some View {
        let cards = autofill.cards(for: profile)
        return SettingsGroup(
            title: "Payment cards",
            footer: "Card numbers are encrypted on this Mac. Tuff never keeps the security code. Filling a card or showing its number asks for Touch ID or your Mac’s password, and only secure (https) pages are offered a card."
        ) {
            ForEach(cards) { card in
                SettingsRow(
                    title: card.label,
                    detail: ([card.name, "Expires \(card.expiry)"].filter { !$0.isEmpty } + (card.isExpired ? ["Expired"] : [])).joined(separator: " · "),
                    symbol: card.isExpired ? "exclamationmark.circle" : "creditcard"
                ) {
                    IconButton(symbol: "pencil", size: 11, side: 24, help: "Edit") { unlock { editCard(card, profile: profile) } }
                    IconButton(symbol: "trash", size: 11, side: 24, help: "Delete") { deleteCard(card) }
                }
            }
            SettingsRow(
                title: cards.isEmpty ? "No saved cards" : "Add another card",
                detail: cards.isEmpty ? "Save one to fill it in at checkout." : nil,
                symbol: "plus.circle"
            ) {
                Button("Add…") { editCard(nil, profile: profile) }
                    .buttonStyle(TuffButtonStyle())
                    .disabled(!autofill.canWrite)
            }
        }
    }

    private func editCard(_ card: SavedCard?, profile: UUID) {
        Task { @MainActor in await CardEditor.edit(card, profile: profile, host: .settings) }
    }

    private func deleteCard(_ card: SavedCard) {
        Task { @MainActor in
            let confirmed = await PromptPresenter.present(Prompt(
                host: .settings, symbol: "trash.fill", symbolColor: .red,
                title: "Delete \(card.label)?",
                message: "Tuff won’t offer it at checkout any more. It can’t be brought back.",
                confirmTitle: "Delete", destructive: true
            ))
            guard confirmed else { return }
            withAnimation(Motion.snappy) { autofill.removeCard(card.id) }
        }
    }

    // MARK: Health

    @ViewBuilder
    private func healthGroup(profile: UUID) -> some View {
        let all = catalog.update(store.logins, profile: profile).sorted
        let health = catalog.health
        if !all.isEmpty {
            let summaryText: String = {
                if health.totalAtRisk == 0 { return "All \(all.count) saved passwords look strong and unique." }
                var parts: [String] = []
                if health.weakCount > 0 { parts.append("\(health.weakCount) weak") }
                if health.reusedCount > 0 { parts.append("\(health.reusedCount) reused") }
                if health.insecureCount > 0 { parts.append("\(health.insecureCount) on HTTP") }
                return parts.joined(separator: " · ")
            }()
            SettingsGroup(
                title: "Password health",
                footer: "Checked locally on your Mac. No passwords or hashes are sent to any server."
            ) {
                SettingsRow(
                    title: health.totalAtRisk == 0 ? "No issues found" : "\(health.totalAtRisk) \(health.totalAtRisk == 1 ? "login needs" : "logins need") attention",
                    detail: summaryText,
                    symbol: health.totalAtRisk == 0 ? "checkmark.shield.fill" : "exclamationmark.shield.fill"
                ) {
                    if health.totalAtRisk > 0 {
                        Button(onlyIssues ? "Show All" : "Show At-Risk") {
                            withAnimation(Motion.quick) { onlyIssues.toggle() }
                        }
                        .buttonStyle(TuffButtonStyle())
                    }
                }
            }
        }
    }

    // MARK: Saved

    private func savedGroup(profile: UUID) -> some View {
        let catalog = self.catalog.update(store.logins, profile: profile)
        let all = catalog.sorted
        let health = catalog.health
        let filteredByQuery = catalog.matching(query.trimmed.lowercased())
        let shown = onlyIssues ? filteredByQuery.filter { health.issuesByLogin[$0.id] != nil } : filteredByQuery
        return SettingsGroup(
            title: "Saved passwords",
            footer: "Passwords and 2FA secrets are encrypted on this Mac. Showing, copying, editing or exporting one asks for Touch ID or your Mac’s password."
        ) {
            HStack(spacing: 8) {
                TuffTextField(placeholder: all.count == 1 ? "Search 1 password" : "Search \(all.count) passwords", text: $query, width: nil)
                Button("Add…") { add(profile: profile) }
                    .buttonStyle(TuffButtonStyle())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            if shown.isEmpty {
                SettingsRow(title: all.isEmpty ? "No saved passwords yet" : "No passwords match")
            }
            ForEach(shown.prefix(300)) { login in
                row(login, issues: health.issuesByLogin[login.id] ?? [])
            }
            if shown.count > 300 {
                SettingsRow(title: "\(shown.count - 300) more — search to find them.")
            }
        }
    }

    private func row(_ login: SavedLogin, issues: [PasswordHealth.Issue]) -> some View {
        let isRevealed = revealed.contains(login.id)
        let otp = login.totpSecret.flatMap { TOTP.generate(from: $0) }
        return HStack(spacing: 10) {
            Image(systemName: !issues.isEmpty ? "exclamationmark.shield.fill" : (login.origin.hasPrefix("http://") ? "lock.open.fill" : "key.fill"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(!issues.isEmpty ? Color.orange : .primary.opacity(0.55))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(login.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if let otp {
                        Text(otp.formatted)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.primary.opacity(0.08)))
                    }
                }
                Text(issues.isEmpty
                    ? (login.username.isEmpty ? "No username" : login.username)
                    : ((login.username.isEmpty ? "No username" : login.username) + " · " + issues.map(\.label).joined(separator: ", ")))
                    .font(.system(size: 11.5))
                    .foregroundStyle(issues.isEmpty ? .primary.opacity(0.5) : Color.orange.opacity(0.9))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(isRevealed ? login.password : "••••••••")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 150, alignment: .trailing)
                .textSelection(.enabled)
            if let secret = login.totpSecret, TOTP.parse(secret) != nil {
                IconButton(symbol: "number.square", size: 11, side: 24, help: "Copy One-Time Code") {
                    unlock {
                        if let fresh = TOTP.generate(from: secret) { Self.copy(fresh.code) }
                    }
                }
            }
            IconButton(symbol: isRevealed ? "eye.slash" : "eye", size: 11, side: 24, help: isRevealed ? "Hide" : "Show Password") {
                if isRevealed {
                    revealed.remove(login.id)
                } else {
                    unlock { revealed.insert(login.id) }
                }
            }
            IconButton(symbol: "doc.on.doc", size: 11, side: 24, help: "Copy Password") {
                unlock { Self.copy(login.password) }
            }
            IconButton(symbol: "pencil", size: 11, side: 24, help: "Edit") {
                unlock { edit(login) }
            }
            IconButton(symbol: "trash", size: 11, side: 24, help: "Delete") {
                delete(login)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(minHeight: 44)
    }

    // MARK: Never

    @ViewBuilder
    private func neverGroup(profile: UUID) -> some View {
        let never = store.never(for: profile)
        if !never.isEmpty {
            SettingsGroup(title: "Never saved", footer: "Sites where you chose never to save passwords.") {
                ForEach(never, id: \.self) { entry in
                    SettingsRow(title: SitePermissions.displayName(entry.origin), symbol: "nosign") {
                        IconButton(symbol: "xmark", size: 10, side: 24, help: "Ask Again") {
                            withAnimation(Motion.snappy) { store.removeNever(entry) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Import and export

    private func transferGroup(profile: UUID) -> some View {
        SettingsGroup(title: "Import and export", footer: "CSV files from Chrome, Safari, Firefox, 1Password and Bitwarden can be imported.") {
            SettingsRow(title: "Import passwords", detail: "From a CSV file another browser or password manager exported.", symbol: "square.and.arrow.down") {
                Button("Import…") { importCSV(profile: profile) }
                    .buttonStyle(TuffButtonStyle())
            }
            SettingsRow(title: "Export passwords", detail: "To a CSV file. Anyone who can open the file can read them.", symbol: "square.and.arrow.up") {
                Button("Export…") { unlock { exportCSV(profile: profile) } }
                    .buttonStyle(TuffButtonStyle())
                    .disabled(!store.logins.contains { $0.profile == profile })
            }
        }
    }

    // MARK: Actions

    /// Asks for Touch ID or the Mac's password (the system's own sheet), unless that was done in
    /// the last five minutes. A Mac with no password set can't protect them, so it just goes ahead.
    private func unlock(then action: @escaping () -> Void) {
        if let until = Self.unlockedUntil, until > Date() {
            action()
            return
        }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            action()
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "use your saved passwords") { success, _ in
            DispatchQueue.main.async {
                guard success else { return }
                Self.unlockedUntil = Date().addingTimeInterval(5 * 60)
                action()
            }
        }
    }

    /// Copies a password, marked so clipboard history apps leave it out.
    static func copy(_ password: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.declareTypes([.string, NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")], owner: nil)
        board.setString(password, forType: .string)
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    private func add(profile: UUID) {
        Task { @MainActor in
            let result = await PromptPresenter.ask(Prompt(
                host: .settings, symbol: "key.fill",
                title: "Add a password",
                message: "Tuff suggests it when you sign in to this site.",
                confirmTitle: "Add",
                fields: [
                    Prompt.Field(placeholder: "Website (example.com)"),
                    Prompt.Field(placeholder: "Username"),
                    Prompt.Field(placeholder: "Password", secure: true),
                    Prompt.Field(placeholder: "2FA Secret or otpauth:// URI (optional)"),
                ]
            ))
            guard result.confirmed, result.fields.count >= 3 else { return }
            let address = result.fields[0].trimmed
            let url = URL(string: address.contains("://") ? address : "https://" + address)
            guard let origin = SitePermissions.origin(of: url), !result.fields[2].isEmpty else {
                await PromptPresenter.present(Prompt(
                    host: .settings, symbol: "exclamationmark.triangle.fill", symbolColor: .systemOrange,
                    title: "Couldn’t add that password",
                    message: "Enter the site’s address (such as example.com) and a password.",
                    confirmTitle: "OK", cancelTitle: nil
                ))
                return
            }
            let totp = result.fields.count >= 4 ? result.fields[3].trimmed : nil
            withAnimation(Motion.snappy) {
                _ = store.save(origin: origin, username: result.fields[1].trimmed, password: result.fields[2], profile: profile, totpSecret: totp)
            }
        }
    }

    private func edit(_ login: SavedLogin) {
        Task { @MainActor in
            let result = await PromptPresenter.ask(Prompt(
                host: .settings, symbol: "key.fill",
                title: "Edit password for \(login.displayName)",
                confirmTitle: "Save",
                fields: [
                    Prompt.Field(placeholder: "Username", text: login.username),
                    Prompt.Field(placeholder: "Password", text: login.password),
                    Prompt.Field(placeholder: "2FA Secret or otpauth:// URI (optional)", text: login.totpSecret ?? ""),
                ]
            ))
            guard result.confirmed, result.fields.count >= 2, !result.fields[1].isEmpty else { return }
            let totp = result.fields.count >= 3 ? result.fields[2] : ""
            store.update(login.id, username: result.fields[0].trimmed, password: result.fields[1], totpSecret: totp)
        }
    }

    private func delete(_ login: SavedLogin) {
        Task { @MainActor in
            let confirmed = await PromptPresenter.present(Prompt(
                host: .settings, symbol: "trash.fill", symbolColor: .red,
                title: "Delete the password for \(login.displayName)?",
                message: login.username.isEmpty ? "It can’t be brought back." : "The password for \(login.username) can’t be brought back.",
                confirmTitle: "Delete", destructive: true
            ))
            guard confirmed else { return }
            withAnimation(Motion.snappy) {
                revealed.remove(login.id)
                store.remove(login.id)
            }
        }
    }

    private func importCSV(profile: UUID) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.message = "Choose a CSV file of passwords"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let count = withAnimation(Motion.snappy) { store.importCSV(text, profile: profile) }
        Task { @MainActor in
            await PromptPresenter.present(Prompt(
                host: .settings, symbol: count > 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                symbolColor: count > 0 ? .systemGreen : .systemOrange,
                title: count > 0 ? "Imported \(count) password\(count == 1 ? "" : "s")" : "No passwords imported",
                message: count > 0
                    ? "You can delete the CSV file now: anyone who can open it can read the passwords."
                    : "The file had no new passwords, or its columns weren’t recognised (it needs url, username and password).",
                confirmTitle: "OK", cancelTitle: nil
            ))
        }
    }

    private func exportCSV(profile: UUID) {
        Task { @MainActor in
            let confirmed = await PromptPresenter.present(Prompt(
                host: .settings, symbol: "exclamationmark.lock.fill", symbolColor: .systemOrange,
                title: "Export passwords?",
                message: "The file isn’t encrypted: anyone or any app that can open it can read every password in it. Delete it once you’ve used it.",
                confirmTitle: "Export…"
            ))
            guard confirmed else { return }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.commaSeparatedText]
            panel.nameFieldStringValue = "Tuff Passwords.csv"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                try store.exportCSV(profile: profile).write(to: url, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                await PromptPresenter.present(Prompt(
                    host: .settings, symbol: "exclamationmark.triangle.fill", symbolColor: .systemOrange,
                    title: "Couldn’t export passwords", message: error.localizedDescription,
                    confirmTitle: "OK", cancelTitle: nil
                ))
            }
        }
    }
}

/// The Passwords page's list, sorted and checked once per change to the logins rather than on
/// every key typed in its search box (sorting compares each login's host, parsed from its origin).
private final class LoginCatalog {
    private var source: [SavedLogin]?
    private var profile: UUID?
    private(set) var sorted: [SavedLogin] = []
    private(set) var health = PasswordHealth.analyze([])
    /// Each sorted login's host and username, lowercased, for searching.
    private var searchKeys: [(host: String, username: String)] = []

    /// Brings the list up to date with `logins` (all profiles') for `profile`.
    @discardableResult
    func update(_ logins: [SavedLogin], profile: UUID) -> LoginCatalog {
        let mine = logins.filter { $0.profile == profile }
        guard mine != source || profile != self.profile else { return self }
        source = mine
        self.profile = profile
        let keyed = mine.map { (login: $0, host: $0.displayName) }
            .sorted { ($0.host, $0.login.username) < ($1.host, $1.login.username) }
        sorted = keyed.map(\.login)
        searchKeys = keyed.map { ($0.host.lowercased(), $0.login.username.lowercased()) }
        health = PasswordHealth.analyze(sorted)
        return self
    }

    /// The sorted logins whose host or username contains `query` (already lowercased).
    func matching(_ query: String) -> [SavedLogin] {
        guard !query.isEmpty else { return sorted }
        return sorted.indices.compactMap { i in
            searchKeys[i].host.contains(query) || searchKeys[i].username.contains(query) ? sorted[i] : nil
        }
    }
}

/// The card that adds or edits an address (Settings → Passwords). Each box keeps its name in
/// view once it has text.
@MainActor
enum AddressEditor {
    static func edit(_ address: SavedAddress, host: Prompt.Host) async {
        let store = AutofillStore.shared
        let isNew = !store.addresses.contains { $0.id == address.id }
        func field(_ name: String, _ text: String) -> Prompt.Field { Prompt.Field(placeholder: name, text: text, labelled: true) }
        let result = await PromptPresenter.ask(Prompt(
            host: host, symbol: "house.fill",
            title: isNew ? "Add an address" : "Edit address",
            message: "Tuff suggests it when you fill in a form.",
            confirmTitle: isNew ? "Add" : "Save",
            fields: [
                field("Full name", address.name),
                field("Company", address.organization),
                field("Address", address.line1),
                field("Address line 2", address.line2),
                field("City", address.city),
                field("State or province", address.state),
                field("Postal code", address.postalCode),
                field("Country", address.country),
                field("Phone", address.phone),
                field("Email", address.email),
            ]
        ))
        guard result.confirmed, result.fields.count == 10 else { return }
        var updated = address
        let f = result.fields.map(\.trimmed)
        (updated.name, updated.organization, updated.line1, updated.line2, updated.city) = (f[0], f[1], f[2], f[3], f[4])
        (updated.state, updated.postalCode, updated.country, updated.phone, updated.email) = (f[5], f[6], f[7], f[8], f[9])
        guard !updated.isEmpty else { return }
        withAnimation(Motion.snappy) { store.save(updated) }
    }
}

/// The card that adds a payment card, or edits one (after Settings' unlock: it shows the number).
/// There is no box for the security code: Tuff never keeps it.
@MainActor
enum CardEditor {
    static func edit(_ card: SavedCard?, profile: UUID, host: Prompt.Host) async {
        var number = card?.number ?? "", name = card?.name ?? "", expiry = card?.expiry ?? "", nickname = card?.nickname ?? ""
        var problem: String?
        while true {
            let result = await PromptPresenter.ask(Prompt(
                host: host, symbol: "creditcard.fill",
                title: card == nil ? "Add a card" : "Edit card",
                message: problem ?? "Tuff offers it in card fields at checkout. It never keeps the security code.",
                confirmTitle: card == nil ? "Add" : "Save",
                fields: [
                    Prompt.Field(placeholder: "Card number", text: number, labelled: true),
                    Prompt.Field(placeholder: "Name on card", text: name, labelled: true),
                    Prompt.Field(placeholder: "Expires (MM/YY)", text: expiry, labelled: true),
                    Prompt.Field(placeholder: "Nickname (optional)", text: nickname, labelled: true),
                ]
            ))
            guard result.confirmed, result.fields.count == 4 else { return }
            (number, name, expiry, nickname) = (result.fields[0], result.fields[1].trimmed, result.fields[2], result.fields[3].trimmed)
            guard CardNumber.isValid(number) else {
                problem = "That card number doesn’t look right. Check it and try again."
                continue
            }
            guard let date = CardNumber.parseExpiry(expiry) else {
                problem = "Enter the expiry date as on the card, such as 07/29."
                continue
            }
            var saved = SavedCard(profile: profile, number: number, name: name, expMonth: date.month, expYear: date.year, nickname: nickname)
            if let card { saved.id = card.id; saved.created = card.created; saved.lastUsed = card.lastUsed; saved.profile = card.profile }
            withAnimation(Motion.snappy) { _ = AutofillStore.shared.save(saved) }
            return
        }
    }
}
