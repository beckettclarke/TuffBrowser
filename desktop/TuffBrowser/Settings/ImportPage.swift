import SwiftUI
import UniformTypeIdentifiers

/// Settings › Import: bring history, bookmarks, cookies, passwords and spaces over from another browser.
struct ImportPage: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings
    @Environment(SettingsRouter.self) private var router: SettingsRouter?
    @Environment(\.accent) private var accent

    @State private var sources: [BrowserSource] = []
    @State private var selected: BrowserSource?
    @State private var profiles: [BrowserProfile] = []
    @State private var chosenProfiles: Set<BrowserProfile> = []
    /// Which of several profiles is being imported now.
    @State private var progress: String?
    @State private var targetProfileID: UUID?
    @State private var kinds: Set<ImportKind> = Set(ImportKind.allCases)
    @State private var phase: Phase = .idle
    @State private var fileImportStatus: String?
    @State private var fileOutcome: ImportOutcome?
    @State private var importingFile = false
    @State private var bookmarksStatus: String?

    private var targetWindow: BrowserState {
        router?.preferredWindow ?? state
    }

    private var targetProfile: Profile {
        let window = targetWindow
        let preferred = targetProfileID ?? router?.activeProfileID ?? window.currentProfile.id
        return window.profiles.first(where: { $0.id == preferred })
            ?? state.profiles.first(where: { $0.id == preferred })
            ?? window.currentProfile
    }

    private var targetSpace: Space {
        let window = targetWindow
        let profile = targetProfile
        if window.currentSpace.profileID == profile.id { return window.currentSpace }
        return window.spaces.first(where: { $0.profileID == profile.id }) ?? window.currentSpace
    }

    private enum Phase: Equatable {
        case idle
        case importing
        case finished(ImportOutcome)
    }

    private let columns = [GridItem(.adaptive(minimum: 104, maximum: 140), spacing: 10)]

    var body: some View {
        let destinationProfile = targetProfile
        SettingsPage(title: "Import", subtitle: "Bring your history, bookmarks, passwords and spaces over from another browser.") {
            if state.profiles.count > 1 {
                SettingsGroup {
                    SettingsRow(title: "Destination profile", detail: "Imported history, bookmarks, cookies, cards, addresses and spaces go into this profile. Passwords are shared across all profiles.", symbol: "person.crop.circle") {
                        TuffMenu(
                            selection: Binding(
                                get: { destinationProfile.id },
                                set: { targetProfileID = $0; router?.activeProfileID = $0; phase = .idle }
                            ),
                            options: state.profiles.map(\.id),
                            label: { id in state.profiles.first { $0.id == id }?.name ?? "Profile" }
                        )
                    }
                }
            }

            SettingsGroup(title: "Browser") {
                if sources.isEmpty {
                    SettingsRow(title: "No other browsers found", detail: "Tuff looks for Safari, Chrome, Arc, Zen, Firefox, Edge, Brave, Dia, Vivaldi, Opera, Comet, Helium, Waterfox, LibreWolf and more. You can still import a file below.", symbol: "magnifyingglass")
                } else {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(sources) { source in
                            BrowserTile(source: source, selected: source == selected) { pick(source) }
                        }
                    }
                    .padding(12)
                }
            }

            if let source = selected {
                SettingsGroup(title: "From \(source.name)", footer: footer(for: source)) {
                    if profiles.count > 1 {
                        ImportProfilePicker(
                            profiles: profiles,
                            chosen: Binding(get: { chosenProfiles }, set: { chosenProfiles = $0; phase = .idle }),
                            destination: targetProfile.name
                        )
                        .disabled(phase == .importing)
                    }
                    ForEach(ImportKind.allCases.filter { source.kinds.contains($0) }) { kind in
                        SwitchRow(
                            title: kind.title(for: source),
                            detail: detail(for: kind, source: source),
                            symbol: kind.symbol,
                            isOn: Binding(
                                get: { kinds.contains(kind) },
                                set: { on in
                                    if on { kinds.insert(kind) } else { kinds.remove(kind) }
                                    if phase != .importing { phase = .idle }
                                }
                            )
                        )
                    }
                    importRow(source)
                    if source.engine == .safari { safariExportRow(source) }
                }
            }

            SettingsGroup(
                title: "Bookmarks from File",
                footer: "Every browser can export its bookmarks as an HTML file, and import one."
            ) {
                SettingsRow(
                    title: "Import bookmarks from HTML",
                    detail: "From Chrome, Firefox, Safari, Edge and others, folders and all. Pages you’ve already bookmarked aren’t added twice.",
                    symbol: "bookmark"
                ) {
                    Button("Choose File…") {
                        let profileID = destinationProfile.id
                        let window = targetWindow
                        Task { @MainActor in
                            if let done = await window.importBookmarksFile(host: .settings, profileID: profileID) { bookmarksStatus = done }
                        }
                    }
                    .buttonStyle(TuffButtonStyle())
                }
                SettingsRow(
                    title: "Export bookmarks as HTML",
                    detail: "Saves the “\(destinationProfile.name)” profile’s bookmarks for another browser.",
                    symbol: "square.and.arrow.up"
                ) {
                    Button("Export…") {
                        let profileID = destinationProfile.id
                        let window = targetWindow
                        Task { @MainActor in
                            if let done = await window.exportBookmarksFile(profileID: profileID) { bookmarksStatus = done }
                        }
                    }
                    .buttonStyle(TuffButtonStyle())
                }
                if let bookmarksStatus {
                    SettingsRow(title: bookmarksStatus, symbol: "checkmark.circle.fill")
                }
            }

            SettingsGroup(
                title: "From a File",
                footer: "Safari’s File › Export Browsing Data… saves a ZIP with its passwords, cards, history and bookmarks. Other browsers and password managers export passwords as a CSV file."
            ) {
                SettingsRow(
                    title: "Import an exported file",
                    detail: "Safari’s export (ZIP), passwords (CSV) from any browser, 1Password or Bitwarden, or history and cards (JSON).",
                    symbol: "square.and.arrow.down"
                ) {
                    if importingFile {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Choose File…") { importExport() }
                            .buttonStyle(TuffButtonStyle())
                    }
                }
                SettingsRow(
                    title: "Import cookies from file",
                    detail: "Imports a Netscape cookies.txt file into the “\(destinationProfile.name)” profile.",
                    symbol: "lock.open"
                ) {
                    Button("Choose File…") { importCookiesFile() }
                        .buttonStyle(TuffButtonStyle())
                }
                switch fileOutcome {
                case .done(let text)?:
                    SettingsRow(title: text, symbol: "checkmark.circle.fill")
                case .failed(let text, _)?:
                    SettingsRow(title: "Couldn’t import", detail: text, symbol: "exclamationmark.triangle.fill")
                case nil:
                    if let fileImportStatus {
                        SettingsRow(title: fileImportStatus, symbol: "checkmark.circle.fill")
                    }
                }
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: router?.activeProfileID) { _, newValue in
            if let newValue, newValue != targetProfileID {
                targetProfileID = newValue
            }
        }
    }

    // MARK: Rows

    @ViewBuilder
    private func importRow(_ source: BrowserSource) -> some View {
        let chosen = kinds.intersection(source.kinds)
        switch phase {
        case .idle:
            SettingsRow(title: "Ready to import", detail: chosenProfiles.isEmpty ? "Choose a profile to import." : chosen.isEmpty ? "Turn on something to import." : nil) {
                Button("Import") { run(source) }
                    .buttonStyle(TuffButtonStyle(kind: .prominent))
                    .disabled(chosen.isEmpty || chosenProfiles.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        case .importing:
            SettingsRow(title: "Importing \(progress ?? "from \(source.name)")…", detail: "Copying and reading its data. Large histories take a few seconds.") {
                ProgressView().controlSize(.small)
            }
        case .finished(.done(let text)):
            SettingsRow(title: "Done", detail: text, symbol: "checkmark.circle.fill") {
                Button("Show History") { AppDelegate.shared?.showHistory(nil) }
                    .buttonStyle(TuffButtonStyle())
            }
        case .finished(.failed(let text, let needsAccess)):
            SettingsRow(title: needsAccess ? "Tuff needs access" : "Couldn’t import", detail: text, symbol: "exclamationmark.triangle.fill") {
                if needsAccess {
                    Button("Open Privacy Settings") { BrowserImporter.openFullDiskAccess() }
                        .buttonStyle(TuffButtonStyle())
                }
                Button("Try Again") { run(source) }
                    .buttonStyle(TuffButtonStyle(kind: .prominent))
            }
        }
    }

    /// Safari's passwords and cards only leave through its own export.
    private func safariExportRow(_ source: BrowserSource) -> some View {
        SettingsRow(
            title: "Passwords & cards",
            detail: "Safari keeps these in iCloud Keychain, out of other apps’ reach. In Safari, choose File › Export Browsing Data…, then choose the ZIP it saves.",
            symbol: "key"
        ) {
            if let app = source.appURL {
                Button("Open Safari") { NSWorkspace.shared.open(app) }
                    .buttonStyle(TuffButtonStyle())
            }
            Button("Choose Export…") { importExport() }
                .buttonStyle(TuffButtonStyle())
                .disabled(importingFile)
        }
    }

    private func detail(for kind: ImportKind, source: BrowserSource) -> String {
        switch kind {
        case .history:
            let limit = BrowserImporter.historyLimit.formatted()
            return "Up to the \(limit) most recent pages, for the History page\(MenuShortcuts.keys(#selector(AppDelegate.showHistory(_:))).map { " (\($0))" } ?? "") and command bar suggestions."
        case .bookmarks:
            return "Added to your bookmarks, folders and all: the bookmarks bar on Tuff’s bar, other bookmarks in folders at its end. Pages you’ve already bookmarked aren’t added twice."
        case .passwords:
            return source.engine == .firefox
                ? "Saved sign-ins, decrypted on this Mac. If \(source.name) has a Primary Password, Tuff asks for it."
                : "Saved sign-ins. macOS asks for your Mac’s login password once, to let Tuff unlock them."
        case .cookies:
            return "Cookies, so you stay signed in to sites, added to \(separate ? "each one’s own profile" : "“\(targetProfile.name)”")."
                + (source.engine == .safari ? " Needs Full Disk Access, like the rest of Safari’s data." : "")
        case .autofill:
            return source.engine == .firefox
                ? "Saved addresses. \(source.name) locks its cards to itself, so add those in Settings › Passwords."
                : "Saved addresses and payment cards. Cards come without their security code: Tuff never keeps one."
        case .tabs:
            return "The tabs open in \(source.name) now, or when it last closed, in \(separate ? "each profile’s space" : "the “\(targetSpace.name)” space"): each tab group becomes a folder, pinned tabs stay pinned, and the rest join your tabs. Pages already open aren’t added twice."
        case .spaces:
            return source.id == "arc"
                ? "Each Arc space becomes a space with its pinned tabs and folders. Favorites join your favorites grid."
                : "Each workspace becomes a space with its pinned tabs and folders. Essentials join your favorites grid."
        }
    }

    /// Several profiles are chosen, so each goes into one of its own.
    private var separate: Bool { chosenProfiles.count > 1 }

    private func footer(for source: BrowserSource) -> String {
        var lines: [String] = []
        if source.engine == .safari {
            lines.append("Safari keeps its data private: Tuff needs Full Disk Access (System Settings › Privacy & Security) to read it.")
        }
        if source.engine == .chromium, source.kinds.contains(where: \.needsChromiumKey) {
            lines.append("\(source.name) encrypts passwords, cookies and cards with a key in your Keychain. When macOS asks for your login password, choose Allow.")
        }
        lines.append("Tuff reads copies and never changes \(source.name)’s data. "
            + (separate ? "Passwords are shared across all profiles; everything else stays with its own." : "Everything goes into the “\(targetProfile.name)” profile."))
        if settings.privacy.clearHistoryOnQuit {
            lines.append("“Clear history when Tuff quits” is on, so imported history is removed when you quit.")
        }
        return lines.joined(separator: " ")
    }

    // MARK: Actions

    private func refresh() {
        let found = BrowserImporter.detect()
        sources = found
        if let selected, let same = found.first(where: { $0 == selected }) {
            pick(same, resetPhase: false)
        } else if let first = found.first {
            pick(first)
        }
    }

    private func pick(_ source: BrowserSource, resetPhase: Bool = true) {
        let changed = source != selected
        withAnimation(Motion.snappy) { selected = source }
        if changed || profiles.isEmpty {
            profiles = BrowserImporter.profiles(for: source)
            chosenProfiles = Set(profiles.prefix(1))
        }
        if resetPhase, phase != .importing { phase = .idle }
    }

    private func run(_ source: BrowserSource) {
        let from = profiles.filter(chosenProfiles.contains)
        guard let profile = from.first, phase != .importing else { return }
        let chosen = kinds.intersection(source.kinds)
        guard !chosen.isEmpty else { return }
        let window = targetWindow
        let importTarget = BrowserImporter.Target(window, profile: targetProfile)
        withAnimation(Motion.snappy) { phase = .importing }
        let all = profiles
        progress = nil
        Task { @MainActor in
            let outcome = from.count == 1
                ? await BrowserImporter.run(source, profile: profile, kinds: chosen, into: window, target: importTarget, host: .settings)
                : await BrowserImporter.run(source, profiles: from, of: all, kinds: chosen, into: window, host: .settings) { name, number in
                    progress = "“\(name)” (\(number) of \(from.count))"
                }
            withAnimation(Motion.snappy) { phase = .finished(outcome) }
        }
    }

    /// Asks for an exported file (Safari's ZIP, a CSV, JSON or HTML) and imports what it holds.
    private func importExport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip, .commaSeparatedText, .json, .html, .folder]
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose Safari’s export (a ZIP), or a passwords CSV from another browser or password manager."
        guard panel.runModal() == .OK, let url = panel.url, !importingFile else { return }
        let window = targetWindow
        let importTarget = BrowserImporter.Target(window, profile: targetProfile)
        withAnimation(Motion.snappy) {
            importingFile = true
            fileOutcome = nil
        }
        Task { @MainActor in
            let outcome = await BrowserImporter.runExport(url, into: window, target: importTarget)
            withAnimation(Motion.snappy) {
                fileOutcome = outcome
                importingFile = false
            }
        }
    }

    /// Asks for a CSV export of passwords and adds them to the global vault. Says what it
    /// did, or nil when no file was picked. (Settings › Import and the welcome screen.)
    static func importPasswordsCSV(into state: BrowserState) -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let added = PasswordStore.shared.importCSV(text)
        return added == 0
            ? "No new passwords found in \(url.lastPathComponent)."
            : "Imported \(added) \(added == 1 ? "password" : "passwords")."
    }

    private func importCookiesFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let parsed = BrowserImporter.parseNetscapeCookies(text)
        guard !parsed.isEmpty else {
            fileOutcome = nil
            fileImportStatus = "No active cookies found in \(url.lastPathComponent)."
            return
        }
        let window = targetWindow
        let destination = BrowserImporter.Target(window, profile: targetProfile)
        Task { @MainActor in
            fileOutcome = nil
            guard let added = await BrowserImporter.applyCookies(parsed, to: destination, in: window) else {
                fileImportStatus = BrowserImporter.destinationGone
                return
            }
            fileImportStatus = "Imported \(added) \(added == 1 ? "cookie" : "cookies") into “\(destination.profile.name)”."
        }
    }
}

/// A browser's app icon and name, picked like a tile.
private struct BrowserTile: View {
    @Environment(\.accent) private var accent
    let source: BrowserSource
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(nsImage: source.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 38, height: 38)
                Text(source.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(selected ? AnyShapeStyle(accent.opacity(0.2)) : AnyShapeStyle(.primary.opacity(hovering ? 0.07 : 0.035)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(selected ? accent.opacity(0.85) : .primary.opacity(0.06), lineWidth: selected ? 1.5 : 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.snappy, value: selected)
    }
}
