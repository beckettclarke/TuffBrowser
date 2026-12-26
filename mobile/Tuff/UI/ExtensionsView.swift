import SwiftUI
import UniformTypeIdentifiers

/// The extensions there are, in the order of their buttons, and the ways to get more.
struct ExtensionsView: View {
    @Environment(Browser.self) private var browser
    /// Closes the sheet this is in, once a page is picked.
    let done: () -> Void
    @State private var picksFile = false
    @State private var checking = false

    private static let stores = [("Chrome Web Store", "Store-chrome", "https://chromewebstore.google.com/category/extensions"),
                                 ("Firefox Add-ons", "Store-firefox", "https://addons.mozilla.org/firefox/extensions/"),
                                 ("Edge Add-ons", "Store-edge", "https://microsoftedge.microsoft.com/addons/Microsoft-Edge-Extensions-Home")]

    var body: some View {
        let extensions = ExtensionManager.shared, _ = extensions.revision
        @Bindable var settings = AppSettings.shared
        List {
            if !extensions.records.isEmpty {
                Section {
                    ForEach(extensions.records) { record in
                        NavigationLink(value: SettingsPage.extensionDetail(record.id)) { ExtensionLabel(record: record) }
                    }
                    .onMove { extensions.move(from: $0, to: $1) }
                    .onDelete { offsets in
                        let ids = offsets.map { extensions.records[$0].id }
                        Task { for id in ids { _ = await extensions.confirmUninstall(id: id) } }
                    }
                } footer: {
                    Text("Their buttons are in the page menu, in this order.")
                }
            }
            if !extensions.records.isEmpty {
                Section {
                    Toggle("Keep Working When Closed", isOn: $settings.panelsKeepWorking)
                } footer: {
                    Text("An extension’s side panel carries on after you close it, so one that browses for you can finish while you watch. Its button brings the panel back.")
                }
            }
            Section {
                ForEach(Self.stores, id: \.0) { name, icon, address in
                    Button {
                        Haptics.tap()
                        done()
                        if let url = URL(string: address) { browser.showPage(url) }
                    } label: {
                        Label { Text(name) } icon: { Image(icon).resizable().scaledToFit().frame(width: 22, height: 22) }
                    }
                }
            } header: { Text("Get Extensions") } footer: {
                Text("Open an extension’s page in one of these and tap Add to Tuff. Most work here; some rely on things only a computer has.")
            }
            Section {
                Button("Add from a Link…", systemImage: "link") { Task { await addLink() } }
                Button("Add from a File…", systemImage: "doc") { picksFile = true }
            }
            .disabled(extensions.status != nil)
            if extensions.records.contains(where: { $0.storeID != nil }) {
                Section {
                    Button("Check for Updates", systemImage: "arrow.clockwise") { Task { await update() } }.disabled(checking)
                } footer: {
                    Text("Tuff also checks once a day.")
                }
            }
        }
        .foregroundStyle(.primary)
        .overlay(alignment: .bottom) { InstallStatus(text: extensions.status ?? (checking ? "Checking for updates…" : nil)) }
        .fileImporter(isPresented: $picksFile, allowedContentTypes: Self.fileTypes) { result in
            guard case .success(let file) = result else { return }
            Task { await extensions.installNow(.archive(file)) }
        }
        .navigationTitle("Extensions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if extensions.records.count > 1 {
                ToolbarItemGroup(placement: .bottomBar) {
                    Spacer()
                    EditButton()
                }
            }
        }
    }

    private static let fileTypes = [UTType.zip] + ["crx", "xpi"].compactMap { UTType(filenameExtension: $0) }

    private func addLink() async {
        let result = await PromptPresenter.ask(Prompt(
            symbol: "link", title: "Add from a link", message: "The address of an extension’s page in the Chrome Web Store, Edge Add-ons or Firefox Add-ons.",
            confirmTitle: "Add", fields: [Prompt.Field(placeholder: "https://chromewebstore.google.com/detail/…")]))
        guard result.confirmed, let text = result.fields.first, !text.trimmed.isEmpty else { return }
        guard let source = ExtensionManager.source(from: text) else {
            await PromptPresenter.present(Prompt(
                symbol: "link", title: "That’s not an extension’s page", message: "Copy the address of the page that describes the extension and try again.",
                confirmTitle: "OK", cancelTitle: nil))
            return
        }
        if await ExtensionManager.shared.installNow(source) { Haptics.success() }
    }

    private func update() async {
        checking = true
        var updated = 0, unknown: [String] = []
        for record in ExtensionManager.shared.records where record.storeID != nil {
            switch await ExtensionManager.shared.updateIfNewer(record) {
            case .updated: updated += 1
            case .unknown: unknown.append(record.name)
            case .current, .failed: break
            }
        }
        checking = false
        let title = updated == 1 ? "1 extension was updated" : updated > 1 ? "\(updated) extensions were updated"
            : unknown.isEmpty ? "Everything is up to date" : "Nothing was updated"
        await PromptPresenter.present(Prompt(
            symbol: "puzzlepiece.extension.fill", title: title,
            message: unknown.isEmpty ? nil : "The store couldn’t say whether there’s a newer \(unknown.formatted(.list(type: .or))).",
            confirmTitle: "OK", cancelTitle: nil))
    }
}

/// What an install is doing, over the list.
private struct InstallStatus: View {
    let text: String?

    var body: some View {
        ZStack {
            if let text {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(text).font(.system(size: 15, weight: .medium))
                }
                .padding(.horizontal, 18)
                .frame(height: 46)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 12)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: text)
    }
}

private struct ExtensionLabel: View {
    let record: ExtensionRecord

    var body: some View {
        HStack(spacing: 12) {
            ExtensionIcon(record: record, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name).lineLimit(1)
                if let problem = record.lastError {
                    Text(problem).font(.footnote).foregroundStyle(.red).lineLimit(2)
                } else {
                    Text(record.enabled ? "Version \(record.shownVersion)" : "Off").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .opacity(record.enabled ? 1 : 0.6)
    }
}

struct ExtensionIcon: View {
    let record: ExtensionRecord
    let size: CGFloat

    var body: some View {
        Group {
            if let icon = ExtensionManager.shared.icon(for: record) {
                Image(uiImage: icon).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "puzzlepiece.extension.fill").font(.system(size: size * 0.7)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// One extension: whether it's on, where it runs and what it may use.
struct ExtensionDetail: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    let id: String
    let done: () -> Void
    @State private var updating = false

    private var extensions: ExtensionManager { .shared }

    var body: some View {
        let _ = extensions.revision
        if let record = extensions.record(id) {
            let declared = ExtensionManager.declaredAccess(in: extensions.directory(for: record))
            List {
                Section {
                    HStack(spacing: 14) {
                        ExtensionIcon(record: record, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.name).font(.headline)
                            Text(subtitle(record)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Enabled", isOn: Binding { record.enabled } set: { extensions.setEnabled($0, id: id) })
                } footer: {
                    if let problem = record.lastError { Text("It couldn’t be started: \(problem)").foregroundStyle(.red) }
                }
                if record.enabled, extensions.optionsPage(id: id) != nil {
                    Section {
                        Button("Options", systemImage: "slider.horizontal.3") {
                            Haptics.tap()
                            done()
                            extensions.openOptions(id: id)
                        }
                    }
                }
                sites(record, declared)
                Section {
                    Toggle("Allow in Incognito", isOn: Binding { record.allowIncognito == true } set: { on in
                        extensions.changeAccess(id: id) { $0.allowIncognito = on ? true : nil }
                    })
                } footer: {
                    Text("It could keep a record of the pages you open there.")
                }
                permissions(record, declared)
                Section {
                    if record.storeID != nil {
                        Button("Check for Update", systemImage: "arrow.clockwise") { Task { await update(record) } }.disabled(updating)
                    }
                    Button("Restart", systemImage: "restart") {
                        Haptics.tap()
                        extensions.reload(id: id)
                    }
                    .disabled(!record.enabled)
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        Task { if await extensions.confirmUninstall(id: id) { dismiss() } }
                    }
                    .foregroundStyle(.red)
                }
            }
            .foregroundStyle(.primary)
            .navigationTitle(record.name)
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func subtitle(_ record: ExtensionRecord) -> String {
        let source = switch record.source {
        case .chrome: record.storeID == nil ? "From a file" : "Chrome Web Store"
        case .edge: "Edge Add-ons"
        case .firefox: record.storeID == nil ? "From a file" : "Firefox Add-ons"
        case .unpacked: "Unpacked"
        }
        return record.version.isEmpty ? source : "Version \(record.shownVersion) · \(source)"
    }

    private func sites(_ record: ExtensionRecord, _ declared: ExtensionManager.DeclaredAccess) -> some View {
        Section {
            Picker("Runs On", selection: Binding { record.access } set: { access in
                extensions.changeAccess(id: id) { $0.siteAccess = access == .all ? nil : access }
            }) {
                ForEach(SiteAccess.allCases, id: \.self) { Text(Self.title(of: $0)).tag($0) }
            }
            if record.access == .specific {
                let sites = record.allowedSites ?? []
                ForEach(sites, id: \.self) { Text($0).font(.callout.monospaced()).lineLimit(1) }
                    .onDelete { offsets in
                        extensions.changeAccess(id: id) { $0.allowedSites?.remove(atOffsets: offsets) }
                    }
                Button("Add a Site…", systemImage: "plus") { Task { await addSite() } }
            }
        } header: { Text("Websites") } footer: {
            switch record.access {
            case .all: Text(asksFor(declared.hosts))
            case .specific: Text("It can read and change pages on these sites only.")
            case .onClick: Text("It gets to a page once you tap its button there, until the tab goes to another site.")
            case .none: Text("It can’t read or change any page.")
            }
        }
    }

    private static func title(of access: SiteAccess) -> String {
        switch access {
        case .all: "All Sites"
        case .specific: "Some Sites"
        case .onClick: "When Tapped"
        case .none: "No Sites"
        }
    }

    private func asksFor(_ hosts: [String]) -> String {
        guard !hosts.isEmpty else { return "It asks for no sites of its own." }
        if hosts.contains(where: { ["<all_urls>", "*://*/*", "https://*/*"].contains($0) }) { return "It can read and change every page you open." }
        return "It asks for " + hosts.prefix(4).joined(separator: ", ") + (hosts.count > 4 ? " and \(hosts.count - 4) more." : ".")
    }

    @ViewBuilder
    private func permissions(_ record: ExtensionRecord, _ declared: ExtensionManager.DeclaredAccess) -> some View {
        let names = declared.permissions + declared.optionalPermissions
        if !names.isEmpty {
            Section {
                ForEach(names, id: \.self) { name in
                    let info = ExtensionPermissionText.info(name)
                    Toggle(isOn: Binding { record.deniedPermissions?.contains(name) != true } set: { allowed in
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
                    }) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(info.title)
                            if let detail = info.detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                        }
                    }
                }
            } header: { Text("Permissions") } footer: {
                Text("It may stop working without one it relies on. A change starts it again.")
            }
        }
    }

    private func addSite() async {
        let host = browser.selectedTab?.url.flatMap { $0.scheme?.hasPrefix("http") == true ? $0.host() : nil }
        let result = await PromptPresenter.ask(Prompt(
            symbol: "globe", title: "Add a site", message: "A site such as example.com, or a pattern such as *://*.example.com/*.", confirmTitle: "Add",
            fields: [Prompt.Field(placeholder: "example.com", text: host ?? "")]))
        guard result.confirmed, let site = result.fields.first.flatMap(ExtensionManager.sitePattern(from:)) else { return }
        extensions.changeAccess(id: id) {
            var sites = $0.allowedSites ?? []
            if !sites.contains(site) { sites.append(site) }
            $0.allowedSites = sites
        }
    }

    private func update(_ record: ExtensionRecord) async {
        updating = true
        let result = await extensions.updateIfNewer(record)
        updating = false
        let title: String
        switch result {
        case .updated: title = "\(record.name) was updated"
        case .current: title = "\(record.name) is up to date"
        case .unknown: title = "The store couldn’t say whether there’s a newer version"
        case .failed: return
        }
        await PromptPresenter.present(Prompt(symbol: "puzzlepiece.extension.fill", title: title, confirmTitle: "OK", cancelTitle: nil))
    }
}
