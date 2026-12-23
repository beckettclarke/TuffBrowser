import SwiftUI
import WebKit

/// The pages of Settings.
enum SettingsPage: Hashable {
    case appearance, loading, search, tabs, blocking, websites, connections, browsingData, history, sync, downloads
    /// A folder of bookmarks, or those not in one.
    case bookmarks(UUID?)
    /// A bookmark or folder, to change.
    case bookmark(UUID)
    case passwords, passwordProblems
    case password(UUID)
    case forms
    /// One to change, or nil for a new one.
    case address(UUID?), card(UUID?)
    /// The open tabs of another device.
    case device(String)
}

/// Tuff's settings: a short list of pages, as iOS's own are. The switches themselves are on the pages, never here.
struct SettingsView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let settings = browser.settings
        NavigationStack(path: Bindable(browser).settingsPath) {
            List {
                Section {
                    link(.sync, "Sync", "arrow.triangle.2.circlepath", .blue, value: Sync.isSignedIn ? "On" : "Off")
                }
                Section("Saved in Tuff") {
                    link(.bookmarks(nil), "Bookmarks", "bookmark.fill", .orange)
                    link(.history, "History", "clock.fill", .indigo)
                    link(.downloads, "Downloads", "arrow.down", .blue)
                    link(.passwords, "Passwords", "key.fill", .gray)
                    link(.forms, "Addresses and Cards", "creditcard.fill", .green)
                }
                Section("Browsing") {
                    link(.appearance, "Appearance", "paintbrush.fill", .pink)
                    link(.search, "Search", "magnifyingglass", .gray, value: settings.searchEngine == .custom ? "Custom" : settings.searchEngine.label)
                    link(.tabs, "Tabs and Pages", "square.on.square", .teal)
                }
                Section {
                    link(.blocking, "Ads and Trackers", "shield.lefthalf.filled", .red,
                         value: settings.blockAds && settings.blockTrackers ? "Blocked" : settings.blockAds || settings.blockTrackers ? "Partly Blocked" : "Allowed")
                    link(.connections, "Connections and Links", "lock.fill", .blue)
                    link(.websites, "Websites", "globe", .indigo)
                    link(.browsingData, "Browsing Data", "trash.fill", .gray)
                } header: { Text("Privacy") } footer: {
                    Text("Tuff \(Self.version)").frame(maxWidth: .infinity).padding(.top, 20)
                }
            }
            .navigationDestination(for: SettingsPage.self) { destination in
                page(destination).environment(browser).toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done", role: .confirm) { dismiss() } }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", role: .confirm) { dismiss() } }
            }
        }
    }

    private func link(_ page: SettingsPage, _ title: String, _ symbol: String, _ color: Color, value: String? = nil) -> some View {
        NavigationLink(value: page) {
            LabeledContent {
                if let value { Text(value) }
            } label: {
                Label { Text(title) } icon: { SettingsIcon(symbol: symbol, color: color) }
            }
        }
    }

    @ViewBuilder
    private func page(_ page: SettingsPage) -> some View {
        let settings = browser.settings
        switch page {
        case .appearance: AppearanceSettings(settings: settings)
        case .loading: LoadingSettings(settings: settings)
        case .search: SearchSettings(settings: settings)
        case .tabs: TabSettings(settings: settings)
        case .blocking: BlockingSettings(settings: settings)
        case .websites: WebsiteSettings()
        case .connections: ConnectionSettings(settings: settings)
        case .history: HistoryView(done: { dismiss() })
        case .browsingData: BrowsingDataSettings(settings: settings)
        case .sync: SyncSettings()
        case .downloads: DownloadsView(settings: settings)
        case .bookmarks(let folder): BookmarksView(folder: folder, done: { dismiss() })
        case .bookmark(let id): BookmarkEditor(id: id)
        case .passwords: PasswordsView()
        case .passwordProblems: PasswordProblems()
        case .password(let id): PasswordDetail(id: id, done: { dismiss() })
        case .forms: FormSettings(settings: settings)
        case .address(let id): AddressEditor(id: id).id(id)
        case .card(let id): CardEditor(id: id).id(id)
        case .device(let id): DeviceTabs(id: id, done: { dismiss() })
        }
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] ?? "") (\(info?["CFBundleVersion"] ?? ""))"
    }
}

/// A white symbol on a coloured tile, beside a page's name.
private struct SettingsIcon: View {
    let symbol: String
    let color: Color
    @ScaledMetric(relativeTo: .body) private var side = 29.0

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.52, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: side, height: side)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: side * 0.25, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct AppearanceSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        List {
            Section {
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                }
                Picker("Bars", selection: $settings.barStyle) {
                    ForEach(BarStyle.allCases) { Text($0.title).tag($0) }
                }
            } footer: { Text(settings.barStyle.summary) }
            // Where a window can be wide enough.
            if UIDevice.current.userInterfaceIdiom == .pad {
                Section {
                    Picker("Tabs", selection: $settings.tabLayout) {
                        ForEach(TabLayout.allCases) { Text($0.title).tag($0) }
                    }
                    if settings.tabLayout == .horizontal { Toggle("Bookmarks Bar", isOn: $settings.showsBookmarksBar) }
                }
            }
            Section {
                NavigationLink(value: SettingsPage.loading) {
                    LabeledContent("While Pages Load", value: settings.loadingBackdrop.title)
                }
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// What happens to tabs left alone, and what Tuff does with the pages in them.
private struct TabSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        List {
            Section("Tabs") {
                Picker("Archive Tabs After", selection: $settings.archiveAfterHours) {
                    ForEach(AppSettings.archiveChoices, id: \.self) { Text(ArchiveView.label($0)).tag($0) }
                }
            }
            Section {
                Toggle("Picture in Picture", isOn: $settings.autoPictureInPicture)
            } header: { Text("Video") } footer: {
                Text("A video playing with sound keeps playing in a floating window when you go to another tab or the Home Screen, and goes back when you return.")
            }
            Section {
                Picker("New Languages", selection: $settings.translationFallback) {
                    ForEach(TranslationFallback.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            } header: { Text("Translation") } footer: {
                Text("Pages are translated on your device once a language has been downloaded. Google Translate needs no download, but is sent the page’s text.")
            }
        }
        .navigationTitle("Tabs and Pages")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension LoadingBackdrop {
    /// What `clear` lets through on a phone is the space's colour.
    var title: String { self == .clear ? "Space’s Colour" : label }
}

/// What a page shows until it has drawn something, each as it looks.
private struct LoadingSettings: View {
    @Environment(Browser.self) private var browser
    @Bindable var settings: AppSettings

    var body: some View {
        List {
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 14)], spacing: 16) {
                    ForEach(LoadingBackdrop.allCases) { sample($0) }
                }
                .padding(.vertical, 8)
            }
            if settings.loadingBackdrop == .color {
                ColorPicker("Colour", selection: Binding {
                    Color(PageColor.color(hex: settings.loadingColor) ?? .black)
                } set: { settings.loadingColor = "#" + PageColor.hex(UIColor($0)) }, supportsOpacity: false)
            }
        }
        .navigationTitle("While Pages Load")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func sample(_ backdrop: LoadingBackdrop) -> some View {
        let selected = settings.loadingBackdrop == backdrop, shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Button {
            Haptics.select()
            settings.loadingBackdrop = backdrop
        } label: {
            VStack(spacing: 7) {
                LoadingBackdropView(backdrop: backdrop, logoWidth: 44, preview: true)
                    .frame(height: 120)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(selected ? Color.accentColor : .primary.opacity(0.15), lineWidth: selected ? 2.5 : 1))
                Text(backdrop.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SearchSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        List {
            Section("Search Engine") {
                ForEach(SearchEngine.allCases) { engine in
                    Button {
                        Haptics.select()
                        settings.searchEngine = engine
                    } label: {
                        HStack {
                            Text(engine == .custom ? "Custom" : engine.label).foregroundStyle(.primary)
                            Spacer()
                            if settings.searchEngine == engine {
                                Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(settings.searchEngine == engine ? .isSelected : [])
                }
            }
            if settings.searchEngine == .custom {
                Section {
                    TextField("https://example.com/search?q=%s", text: $settings.customSearchTemplate)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    let valid = SearchEngine.isValidTemplate(settings.customSearchTemplate)
                    Text(valid ? "%s is where what you search for goes."
                         : "Enter the address of a search with %s where what you search for goes. Until then, Google is used.")
                }
            }
            Section {
                Toggle("Search Suggestions", isOn: $settings.searchSuggestions)
                Toggle("Bangs", isOn: $settings.bangs)
            } footer: {
                Text("Bangs search a site directly: “!yt cats” goes to YouTube.")
            }
        }
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct BlockingSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        List {
            Section {
                Toggle("Block Ads", isOn: $settings.blockAds)
                Toggle("Block Trackers", isOn: $settings.blockTrackers)
            }
            Section {
                Toggle("Hide Cookie Notices", isOn: $settings.hideCookieBanners)
            } footer: {
                Text("Hides them without answering. The few sites that wait for an answer may not work.")
            }
            .disabled(!settings.blockAds)
            Section {
                ForEach(regional, id: \.id) { list in
                    Toggle(isOn: Binding {
                        settings.regionalLists.contains(list.id)
                    } set: { on in
                        settings.regionalLists.removeAll { $0 == list.id }
                        if on { settings.regionalLists.append(list.id) }
                    }) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(list.name)
                            Text(list.source).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text("Sites in Other Languages") } footer: {
                Text("Extra filters for sites in these languages. Each takes a little time to set up.")
            }
            .disabled(!settings.blockAds)
        }
        .navigationTitle("Ads and Trackers")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The phone's own languages first.
    private var regional: [ContentBlocker.FilterList] {
        let suggested = ContentBlocker.suggestedRegionalLists()
        return suggested + ContentBlocker.regionalLists.filter { list in !suggested.contains { $0.id == list.id } }
    }
}

private struct ConnectionSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        List {
            Section {
                Toggle("Use Secure Connections", isOn: $settings.upgradeToHTTPS)
                Toggle("Ask Before Opening Insecure Sites", isOn: $settings.httpsOnly)
            } footer: {
                Text("Tuff tries HTTPS first on every site. Asking warns you before a site without it opens.")
            }
            Section {
                Toggle("Remove Tracking from Links", isOn: $settings.stripTrackingParameters)
            } footer: {
                Text("Takes the parts out of addresses that only tell sites where you came from, such as utm_source and fbclid.")
            }
        }
        .navigationTitle("Connections and Links")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The sites the user made choices for in the page menu or its site information.
private struct WebsiteSettings: View {
    private let options = SiteOptions.shared

    var body: some View {
        let sites = options.entries.sorted { $0.key < $1.key }
        List {
            Section {
                ForEach(sites, id: \.key) { host, entry in
                    HStack(spacing: 12) {
                        if let url = URL(string: "https://\(host)") { SiteIcon(url: url, size: 24) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(host)
                            Text(entry.summary).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    Haptics.thud()
                    options.forget(offsets.map { sites[$0].key })
                }
            } footer: {
                if !sites.isEmpty { Text("Swipe a site to the left to put it back to how other sites are.") }
            }
        }
        .overlay {
            if sites.isEmpty {
                Text("Sites you change something for in the page menu are listed here.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(40)
            }
        }
        .navigationTitle("Websites")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension SiteOptions.Entry {
    /// What's different about the site, in a line.
    var summary: String {
        var parts: [String] = []
        if let zoom { parts.append("Zoom \(zoom.formatted(.percent.precision(.fractionLength(0))))") }
        if desktop == true { parts.append("Desktop site") }
        if ads == false { parts.append("Ads allowed") }
        if trackers == false { parts.append("Trackers allowed") }
        if let camera { parts.append(camera ? "Camera allowed" : "Camera blocked") }
        if let microphone { parts.append(microphone ? "Microphone allowed" : "Microphone blocked") }
        return parts.joined(separator: ", ")
    }
}

/// Whether history is kept, and deleting it, cookies and stored files, from as far back as the user says.
private struct BrowsingDataSettings: View {
    @Bindable var settings: AppSettings
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var span = Span.hour
    @State private var history = true
    @State private var cookies = true
    @State private var cache = true
    @State private var working = false

    private enum Span: String, CaseIterable, Identifiable {
        case hour = "Last Hour", day = "Last 24 Hours", week = "Last 7 Days", all = "All Time"
        var id: String { rawValue }
        var start: Date {
            switch self {
            case .hour: Date(timeIntervalSinceNow: -3600)
            case .day: Date(timeIntervalSinceNow: -24 * 3600)
            case .week: Date(timeIntervalSinceNow: -7 * 24 * 3600)
            case .all: .distantPast
            }
        }
    }

    var body: some View {
        List {
            Section { Toggle("Save History", isOn: $settings.saveHistory) }
            Section("Clear Browsing Data") {
                Picker("From", selection: $span) { ForEach(Span.allCases) { Text($0.rawValue).tag($0) } }
            }
            Section {
                Toggle("History", isOn: $history)
                Toggle("Cookies and Site Data", isOn: $cookies)
                Toggle("Cached Files", isOn: $cache)
            } footer: {
                Text("From every space and profile. Deleting cookies signs you out of most sites.")
            }
            Section {
                Button("Clear Data", role: .destructive) { Task { await clear() } }
                    .disabled(working || !(history || cookies || cache))
            }
        }
        .navigationTitle("Browsing Data")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func clear() async {
        let what = [history ? "history" : nil, cookies ? "cookies and site data" : nil, cache ? "cached files" : nil].compactMap { $0 }
        guard await PromptPresenter.present(Prompt(
            symbol: "trash.fill", title: "Clear browsing data?",
            message: "Your \(what.formatted(.list(type: .and))) from \(span == .all ? "all time" : "the " + span.rawValue.lowercased()) will be deleted. This can’t be undone.",
            confirmTitle: "Clear", destructive: true)) else { return }
        working = true
        await browser.clearData(history: history, cookies: cookies, cache: cache, since: span.start)
        Haptics.success()
        dismiss()
    }
}
