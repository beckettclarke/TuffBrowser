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

                let hasPanel = SidePanelManager.shared.hasPanel(id)
                let usesBrowser = ((record.grantedPermissions ?? []) + (record.optionalPermissions ?? [])).contains("debugger")
                if hasPanel || usesBrowser {
                    SettingsGroup {
                        if hasPanel {
                            SwitchRow(
                                title: "Keep working when closed",
                                detail: "Its side panel goes on with what it’s doing after you close it.",
                                isOn: Binding(
                                    get: { SidePanelManager.shared.keepsWorking(id) },
                                    set: { SidePanelManager.shared.setKeepsWorking($0, id: id) }
                                )
                            )
                        }
                        if usesBrowser {
                            SwitchRow(
                                title: "Upload files without asking",
                                detail: "It can put any file on your Mac into a website. When off, it asks each time.",
                                isOn: Binding(
                                    get: { record.uploadsWithoutAsking == true },
                                    set: { extensions.setUploadsWithoutAsking($0, id: id) }
                                )
                            )
                        }
                    }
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
                                        if allowed {
                                            denied.remove(name)
                                        } else {
                                            denied.insert(name)
                                            ExtensionManager.removeOptionalPermissions([name], from: &$0)
                                        }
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

    private func pattern(_ text: String) -> String? { ExtensionManager.sitePattern(from: text) }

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
