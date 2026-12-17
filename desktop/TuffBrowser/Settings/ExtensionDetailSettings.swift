import SwiftUI
import WebKit

/// One extension's own page in Settings → Extensions: where it runs, what it may use, and the
/// actions that used to live in the row's menu (like chrome://extensions/?id=…).
struct ExtensionDetailPage: View {
    @Environment(ExtensionManager.self) private var extensions
    let id: String
    let back: () -> Void

    @State private var newSite = ""

    private var record: ExtensionRecord? { extensions.records.first { $0.id == id } }

    var body: some View {
        if let record {
            let _ = extensions.revision
            let declared = extensions.declaredAccess(for: record)
            SettingsPage(title: record.name, subtitle: subtitle(record), back: SettingsBack(title: "Extensions", action: back)) {
                SettingsGroup {
                    SwitchRow(title: "Enabled", detail: record.lastError, isOn: Binding(
                        get: { record.enabled },
                        set: { extensions.setEnabled($0, id: id) }
                    ))
                    SwitchRow(title: "Show in sidebar", detail: "Otherwise its button stays in the page menu.", isOn: Binding(
                        get: { record.isPinned },
                        set: { extensions.setPinned($0, id: id) }
                    ))
                    SwitchRow(
                        title: "Allow in Incognito",
                        detail: "Off by default so Incognito windows stay private. When enabled, this extension can run in Incognito tabs and windows with isolated private data and events.",
                        isOn: Binding(
                            get: { record.allowIncognito == true },
                            set: { value in extensions.changeAccess(id: id) { $0.allowIncognito = value } }
                        )
                    )
                    SwitchRow(title: "Allow access to file URLs", detail: "Let it read and change pages opened from your Mac.", isOn: Binding(
                        get: { record.fileAccess != false },
                        set: { value in extensions.changeAccess(id: id) { $0.fileAccess = value ? nil : false } }
                    ))
                }

                SettingsGroup(title: "Site access", footer: siteFooter(record, declared)) {
                    SettingsRow(title: "This extension can read and change", detail: declared.hosts.isEmpty ? "It asks for no sites in its manifest." : nil) {
                        TuffMenu(
                            selection: Binding(
                                get: { record.access },
                                set: { value in extensions.changeAccess(id: id) { $0.siteAccess = value == .all ? nil : value } }
                            ),
                            options: SiteAccess.allCases
                        ) { $0.title }
                    }
                    if record.access == .specific {
                        ForEach(record.allowedSites ?? [], id: \.self) { site in
                            SettingsRow(title: site) {
                                Button("Remove") {
                                    extensions.changeAccess(id: id) { $0.allowedSites?.removeAll { $0 == site } }
                                }
                                .buttonStyle(TuffButtonStyle())
                            }
                        }
                        HStack(spacing: 8) {
                            TuffTextField(placeholder: "https://example.com/* or *://*.example.com/*", text: $newSite, width: nil, monospaced: true, onSubmit: addSite)
                            Button("Add", action: addSite)
                                .buttonStyle(TuffButtonStyle(kind: .prominent))
                                .disabled(pattern(newSite) == nil)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                }

                if !declared.permissions.isEmpty || !declared.optionalPermissions.isEmpty {
                    SettingsGroup(
                        title: "Permissions",
                        footer: "Switching one off starts the extension again without it. Extensions can stop working when a permission they rely on is off."
                    ) {
                        ForEach(declared.permissions + declared.optionalPermissions, id: \.self) { name in
                            let info = ExtensionPermissionText.info(name)
                            SwitchRow(title: info.title, detail: info.detail, symbol: info.symbol, isOn: Binding(
                                get: { !(record.deniedPermissions ?? []).contains(name) },
                                set: { allowed in
                                    extensions.changeAccess(id: id) {
                                        var denied = Set($0.deniedPermissions ?? [])
                                        if allowed { denied.remove(name) } else { denied.insert(name) }
                                        $0.deniedPermissions = denied.isEmpty ? nil : denied.sorted()
                                    }
                                }
                            ))
                        }
                    }
                }

                SettingsGroup(title: "Manage") {
                    if extensions.hasOptions(id: id) {
                        SettingsRow(title: "Options", symbol: "slider.horizontal.3") {
                            Button("Open") { extensions.openOptions(id: id) }.buttonStyle(TuffButtonStyle())
                        }
                    }
                    SettingsRow(title: "Reload", detail: "Starts the extension again and refreshes its open pages.", symbol: "arrow.clockwise") {
                        Button("Reload") { extensions.reload(id: id) }
                            .buttonStyle(TuffButtonStyle())
                            .disabled(!record.enabled)
                    }
                    if record.source != .unpacked, record.storeID != nil {
                        SettingsRow(title: "Update", symbol: "arrow.down.circle") {
                            Button("Check for Update") { extensions.updateFromStore(id: id) }.buttonStyle(TuffButtonStyle())
                        }
                    }
                    SettingsRow(title: "Files", detail: extensions.directory(for: record).path, symbol: "folder") {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([extensions.directory(for: record)])
                        }
                        .buttonStyle(TuffButtonStyle())
                    }
                    SettingsRow(title: "ID", detail: record.id, symbol: "number") { EmptyView() }
                    SettingsRow(title: "Remove", detail: "Deletes the extension and its settings.", symbol: "trash") {
                        Button("Remove") {
                            Task { @MainActor in
                                let remove = await PromptPresenter.present(Prompt(
                                    host: .settings,
                                    symbol: "trash.fill", symbolColor: .systemRed,
                                    title: "Remove “\(record.name)”?",
                                    message: "The extension and its settings will be deleted.",
                                    confirmTitle: "Remove", destructive: true
                                ))
                                if remove { extensions.uninstall(id: id); back() }
                            }
                        }
                        .buttonStyle(TuffButtonStyle(kind: .destructive))
                    }
                }
            }
        } else {
            Color.clear.onAppear(perform: back)
        }
    }

    private func subtitle(_ record: ExtensionRecord) -> String {
        let source: String
        switch record.source {
        case .chrome: source = "Chrome Web Store"
        case .edge: source = "Edge Add-ons"
        case .firefox: source = "Firefox Add-ons"
        case .unpacked: source = "Unpacked"
        }
        return record.version.isEmpty ? source : "Version \(record.shownVersion) · \(source)"
    }

    private func siteFooter(_ record: ExtensionRecord, _ declared: ExtensionManager.DeclaredAccess) -> String {
        var text = ""
        if !declared.hosts.isEmpty {
            let shown = declared.hosts.prefix(4).joined(separator: ", ")
            text = "It asks for: \(shown)" + (declared.hosts.count > 4 ? " and \(declared.hosts.count - 4) more." : ".") + " "
        }
        if record.access == .specific {
            text += "Use match patterns such as https://*.example.com/*."
        } else if record.access == .onClick {
            text += "It runs on a site only after you click its button or press its shortcut there, until the tab goes to another site."
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private func pattern(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // A bare host or address becomes "any page on it".
        let full = trimmed.contains("://") || trimmed == "<all_urls>" ? trimmed : "*://\(trimmed)/*"
        return (try? WKWebExtension.MatchPattern(string: full)) == nil ? nil : full
    }

    private func addSite() {
        guard let site = pattern(newSite) else { return }
        newSite = ""
        extensions.changeAccess(id: id) {
            var sites = $0.allowedSites ?? []
            if !sites.contains(site) { sites.append(site) }
            $0.allowedSites = sites
        }
    }
}

/// Plain-language names for manifest permissions (as chrome://extensions words them).
enum ExtensionPermissionText {
    static func info(_ name: String) -> (title: String, detail: String?, symbol: String?) {
        switch name {
        case "activeTab": ("Active tab", "Work on the page you click it on.", "rectangle.dashed")
        case "tabs": ("Tabs", "See the addresses and titles of your open tabs.", "square.on.square")
        case "history": ("History", "Read and change your browsing history.", "clock")
        case "bookmarks": ("Bookmarks", "Read and change your bookmarks.", "star")
        case "cookies": ("Cookies", "Read and change cookies.", "circle.hexagongrid")
        case "storage", "unlimitedStorage": ("Storage", "Keep its own data.", "externaldrive")
        case "downloads": ("Downloads", "Start, see and manage downloads.", "arrow.down.circle")
        case "notifications": ("Notifications", "Show notifications.", "bell")
        case "clipboardRead": ("Read the clipboard", nil, "doc.on.clipboard")
        case "clipboardWrite": ("Write to the clipboard", nil, "doc.on.clipboard")
        case "contextMenus", "menus": ("Context menus", "Add items to the right-click menu.", "contextualmenu.and.cursorarrow")
        case "webRequest", "webRequestBlocking": ("Network requests", "See, and block or change, requests pages make.", "network")
        case "declarativeNetRequest", "declarativeNetRequestWithHostAccess", "declarativeNetRequestFeedback":
            ("Block content", "Block or change requests pages make.", "hand.raised")
        case "webNavigation": ("Page navigation", "See pages as they load.", "arrow.triangle.turn.up.right.diamond")
        case "scripting", "userScripts": ("Run scripts", "Add scripts to the pages it can access.", "curlybraces")
        case "alarms": ("Alarms", "Wake itself up on a schedule.", "alarm")
        case "idle": ("Idle state", "See when you are away.", "moon")
        case "management": ("Manage extensions", "See and change other extensions.", "puzzlepiece.extension")
        case "identity": ("Sign-in", "Sign you in to accounts.", "person.crop.circle")
        case "nativeMessaging": ("Native apps", "Talk to apps on your Mac.", "app.connected.to.app.below.fill")
        case "proxy": ("Proxy", "Change how Tuff connects.", "network.badge.shield.half.filled")
        case "privacy": ("Privacy settings", "Change Tuff’s privacy settings.", "lock.shield")
        case "contentSettings": ("Site settings", "Change per-site settings.", "gearshape")
        case "sidePanel": ("Side panel", "Show a panel beside pages.", "sidebar.right")
        case "offscreen": ("Background pages", "Run hidden pages.", "rectangle.dashed")
        case "tts", "ttsEngine": ("Speech", "Read text aloud.", "speaker.wave.2")
        case "topSites": ("Top sites", "See your most visited sites.", "chart.bar")
        case "sessions": ("Recently closed", "See recently closed tabs.", "arrow.uturn.backward")
        case "search": ("Search", "Search using your search engines.", "magnifyingglass")
        case "tabGroups": ("Tab groups", "See and change tab groups.", "square.stack")
        case "webAuthenticationProxy": ("Passkeys", "Handle passkey requests.", "key")
        case "debugger": ("Debugger", "Inspect and control pages.", "ladybug")
        case "geolocation": ("Location", "Know where you are.", "location")
        default: (name, nil, "checkmark.shield")
        }
    }
}
