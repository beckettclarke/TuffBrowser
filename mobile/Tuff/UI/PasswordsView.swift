import AuthenticationServices
import SwiftUI
import UniformTypeIdentifiers

/// Settings → Passwords: the saved sign-ins, behind Face ID.
struct PasswordsView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var unlocked = false
    @State private var query = ""
    @State private var importing = false
    @State private var exported: ExportedPasswords?

    private var store: PasswordStore { .shared }

    var body: some View {
        ZStack {
            if unlocked { list } else { Color(.systemGroupedBackground).ignoresSafeArea() }
        }
        .navigationTitle("Passwords")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !unlocked { if await OwnerCheck.pass("See your saved passwords") { unlocked = true } else { dismiss() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            // Also what the app switcher shows.
            if unlocked { dismiss() }
        }
    }

    private var list: some View {
        let settings = Bindable(browser.settings)
        let logins = found, health = PasswordHealth.analyze(store.logins)
        return List {
            if query.isEmpty {
                Section {
                    Toggle("Fill In and Save Passwords", isOn: settings.fillPasswords)
                    Toggle("Ask for \(OwnerCheck.method) to Fill In", isOn: settings.lockPasswords)
                        .disabled(!browser.settings.fillPasswords)
                    Button("Use in Other Apps…") { ASSettingsHelper.openCredentialProviderAppSettings { _ in } }
                } footer: {
                    Text("To use them in other apps, turn on Tuff in iOS’s AutoFill & Passwords settings.")
                }
                if health.totalAtRisk > 0 {
                    Section {
                        NavigationLink(value: SettingsPage.passwordProblems) {
                            Label("\(health.totalAtRisk) to Look At", systemImage: "exclamationmark.shield.fill").foregroundStyle(.primary, .orange)
                        }
                    }
                }
            }
            Section {
                ForEach(logins) { LoginRow(login: $0) }
                    .onDelete { offsets in
                        Haptics.thud()
                        for login in offsets.map({ logins[$0] }) { store.remove(login.id) }
                    }
            } footer: {
                if store.unavailable { Text("The saved passwords can’t be read right now.") }
            }
            if query.isEmpty, !store.never.isEmpty {
                Section("Never Saved") {
                    ForEach(store.never, id: \.self) { Text(URL(string: $0)?.displayHost ?? $0) }
                        .onDelete { offsets in offsets.map { store.never[$0] }.forEach(store.removeNever) }
                }
            }
        }
        .overlay {
            if !query.isEmpty, logins.isEmpty { Text("Nothing found").foregroundStyle(.secondary) }
        }
        .searchable(text: $query)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Menu("More", systemImage: "ellipsis") {
                    Button("Import from a File…", systemImage: "square.and.arrow.down") { importing = true }
                    Button("Export…", systemImage: "square.and.arrow.up") { Task { await export() } }
                        .disabled(store.logins.isEmpty)
                }
                Spacer()
                Button("Add Password", systemImage: "plus") { Task { await add() } }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.commaSeparatedText, .plainText]) { result in
            if case .success(let url) = result { Task { await take(url) } }
        }
        .fileExporter(isPresented: Binding { exported != nil } set: { if !$0 { exported = nil } }, document: exported,
                      contentType: .commaSeparatedText, defaultFilename: "Tuff Passwords") { _ in exported = nil }
    }

    private var found: [SavedLogin] {
        let words = query.trimmed.lowercased()
        return store.logins.map { ($0, $0.displayName.lowercased(), $0.username.lowercased()) }
            .filter { words.isEmpty || $0.1.contains(words) || $0.2.contains(words) }
            .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
            .map(\.0)
    }

    private func add() async {
        let result = await PromptPresenter.ask(Prompt(
            symbol: "key.fill", title: "Add a password", confirmTitle: "Add",
            fields: [.init(placeholder: "Website"), .init(placeholder: "Username"), .init(placeholder: "Password", secure: true)]))
        guard result.confirmed, !result.fields[2].isEmpty,
              let origin = AddressResolver.resolve(result.fields[0], searchURL: { _ in URL(string: "about:blank")! }).webOrigin else { return }
        store.save(origin: origin, username: result.fields[1].trimmed, password: result.fields[2])
        Haptics.success()
    }

    private func take(_ url: URL) async {
        let allowed = url.startAccessingSecurityScopedResource()
        defer { if allowed { url.stopAccessingSecurityScopedResource() } }
        let count = (try? String(contentsOf: url, encoding: .utf8)).map(store.importCSV) ?? 0
        await PromptPresenter.present(Prompt(
            symbol: count > 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            title: count > 0 ? "Imported \(count) password\(count == 1 ? "" : "s")" : "No passwords imported",
            message: count > 0 ? "You can delete the file now: anyone who can open it can read the passwords."
                : "The file had no new passwords, or its columns weren’t recognised (it needs url, username and password).",
            confirmTitle: "OK", cancelTitle: nil))
    }

    private func export() async {
        guard await PromptPresenter.present(Prompt(
            symbol: "exclamationmark.lock.fill", title: "Export passwords?",
            message: "The file isn’t encrypted: anyone who can open it can read every password in it. Delete it once you’ve used it.",
            confirmTitle: "Export")) else { return }
        exported = ExportedPasswords(text: store.exportCSV())
    }
}

private struct ExportedPasswords: FileDocument {
    static let readableContentTypes: [UTType] = [.commaSeparatedText]
    var text: String

    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws { text = "" }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}

private struct LoginRow: View {
    let login: SavedLogin
    var note: String?

    var body: some View {
        NavigationLink(value: SettingsPage.password(login.id)) {
            HStack(spacing: 12) {
                if let url = URL(string: login.origin) { SiteIcon(url: url, size: 24) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(login.displayName).font(.system(size: 16, weight: .medium)).lineLimit(1)
                    Text(note ?? (login.username.isEmpty ? "No username" : login.username))
                        .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

/// Weak, reused and insecure ones.
struct PasswordProblems: View {
    private var store: PasswordStore { .shared }

    var body: some View {
        let health = PasswordHealth.analyze(store.logins)
        List {
            Section {
                ForEach(store.logins.filter { health.issuesByLogin[$0.id] != nil }) { login in
                    LoginRow(login: login, note: health.issuesByLogin[login.id]?.map(\.label).joined(separator: ", "))
                }
            } footer: { Text("Checked on this \(UIDevice.current.localizedModel); your passwords aren’t sent anywhere for it.") }
        }
        .navigationTitle("To Look At")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One saved sign-in: to copy from, change or delete.
struct PasswordDetail: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    /// Closes the sheet this is in, once the site is opened.
    let done: () -> Void
    @State private var shown = false

    private var store: PasswordStore { .shared }

    var body: some View {
        List {
            if let login = store.login(withID: id) {
                Section {
                    CopyRow(title: "Username", text: login.username)
                    CopyRow(title: "Password", text: login.password, shown: shown ? nil : "••••••••", secret: true)
                    Toggle("Show Password", isOn: $shown)
                }
                if let secret = login.totpSecret, TOTP.parse(secret) != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if let code = TOTP.generate(from: secret, at: context.date) {
                            CopyRow(title: "One-Time Code", text: code.code, shown: "\(code.formatted)  ·  \(code.secondsRemaining) s", secret: true)
                        }
                    }
                }
                Section {
                    if let url = URL(string: login.origin) {
                        Button("Open \(login.displayName)") {
                            done()
                            browser.showPage(url)
                        }
                    }
                    Button("Edit…") { Task { await edit(login) } }
                    Button(login.totpSecret == nil ? "Add One-Time Codes…" : "Change One-Time Codes…") { Task { await editCodes(login) } }
                    Button("Delete Password", role: .destructive) { Task { await delete(login) } }
                } footer: {
                    Text(dates(login))
                }
            }
        }
        .navigationTitle(store.login(withID: id)?.displayName ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            browser.settingsPath = []
        }
    }

    private func dates(_ login: SavedLogin) -> String {
        let saved = login.created.formatted(date: .long, time: .omitted)
        guard let used = login.lastUsed?.formatted(date: .long, time: .omitted) else { return "Saved \(saved)." }
        return "Saved \(saved), last used \(used)."
    }

    private func edit(_ login: SavedLogin) async {
        let result = await PromptPresenter.ask(Prompt(
            symbol: "key.fill", title: "Edit password", message: login.displayName, confirmTitle: "Save",
            fields: [.init(placeholder: "Username", text: login.username), .init(placeholder: "Password", text: login.password, secure: !shown)]))
        guard result.confirmed, !result.fields[1].isEmpty else { return }
        store.update(id, username: result.fields[0].trimmed, password: result.fields[1], totpSecret: login.totpSecret)
    }

    private func editCodes(_ login: SavedLogin) async {
        var problem: String?
        while true {
            let result = await PromptPresenter.ask(Prompt(
                symbol: "number.square.fill", title: "One-time codes",
                message: problem ?? "Paste the setup key the site gives you for an authenticator app. Leave it empty to stop making codes.",
                confirmTitle: "Save", fields: [.init(placeholder: "Setup key", text: login.totpSecret ?? "")]))
            guard result.confirmed else { return }
            let key = result.fields[0].trimmed
            guard key.isEmpty || TOTP.parse(key) != nil else {
                problem = "That isn’t a setup key. It’s letters and numbers, or starts with “otpauth://”."
                continue
            }
            return store.update(id, username: login.username, password: login.password, totpSecret: key.isEmpty ? nil : key)
        }
    }

    private func delete(_ login: SavedLogin) async {
        guard await PromptPresenter.present(Prompt(
            symbol: "trash.fill", title: "Delete the password for \(login.displayName)?",
            message: login.username.isEmpty ? nil : "You won’t be able to sign in as \(login.username) with Tuff filling it in.",
            confirmTitle: "Delete", destructive: true)) else { return }
        dismiss()
        store.remove(id)
    }
}

/// Copied with a tap. Secrets leave the clipboard again after a minute, and don't go to other devices.
private struct CopyRow: View {
    let title: String
    let text: String
    var shown: String?
    var secret = false
    @State private var copied = false

    var body: some View {
        Button {
            Haptics.success()
            UIPasteboard.general.setItems([[UTType.plainText.identifier: text]],
                                          options: secret ? [.localOnly: true, .expirationDate: Date(timeIntervalSinceNow: 60)] : [:])
            copied = true
        } label: {
            LabeledContent(title) {
                HStack(spacing: 8) {
                    Text(shown ?? text).monospaced(secret).lineLimit(1).minimumScaleFactor(0.7).truncationMode(.middle)
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 13)).contentTransition(.symbolEffect(.replace))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(text.isEmpty)
        .accessibilityHint("Copies it")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
