import Flint
import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, sync, importData, backup, appearance, layout, animations, tabs, spaces, search, downloads, privacy, passwords, websites, extensions, mods, shortcuts, advanced, about
    var id: String { rawValue }

    var label: String {
        switch self {
        case .general: "General"
        case .sync: "Sync"
        case .importData: "Import"
        case .backup: "Backup & Restore"
        case .appearance: "Theme"
        case .layout: "Layout"
        case .animations: "Animations"
        case .tabs: "Tabs"
        case .spaces: "Spaces & Profiles"
        case .search: "Search"
        case .privacy: "Privacy & Security"
        case .passwords: "Passwords"
        case .websites: "Websites"
        case .downloads: "Downloads"
        case .extensions: "Extensions"
        case .mods: "Mods"
        case .shortcuts: "Shortcuts & Gestures"
        case .advanced: "Advanced"
        case .about: "About Tuff"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .sync: "arrow.triangle.2.circlepath"
        case .importData: "square.and.arrow.down.fill"
        case .backup: "externaldrive.fill"
        case .appearance: "paintpalette.fill"
        case .layout: "rectangle.split.3x1.fill"
        case .animations: "sparkles"
        case .tabs: "square.on.square"
        case .spaces: "square.stack.3d.up.fill"
        case .search: "magnifyingglass"
        case .privacy: "hand.raised.fill"
        case .passwords: "key.fill"
        case .websites: "globe"
        case .downloads: "arrow.down.circle.fill"
        case .extensions: "puzzlepiece.extension.fill"
        case .mods: "wrench.and.screwdriver.fill"
        case .shortcuts: "command"
        case .advanced: "slider.horizontal.3"
        case .about: "info.circle.fill"
        }
    }

    /// A few other names for the page itself. Individual settings are found through
    /// `SettingsSearch.entries`, not these.
    var keywords: String {
        switch self {
        case .general: "startup quit default browser"
        case .sync: "cloud mozilla firefox zen account sign in google chrome devices"
        case .importData: "migrate switch from another browser"
        case .backup: "export import save everything file restore"
        case .appearance: "appearance look colour"
        case .layout: "sidebar tab position"
        case .animations: "motion loading"
        case .tabs: ""
        case .spaces: "workspaces"
        case .search: "search engine"
        case .privacy: "security"
        case .passwords: "logins sign in autofill keychain"
        case .websites: "sites permissions content"
        case .downloads: "files"
        case .extensions: "add-ons plugins"
        case .mods: "extras tweaks"
        case .shortcuts: "keyboard keys hotkeys trackpad"
        case .advanced: "developer"
        case .about: "version"
        }
    }

    /// Sidebar groups, separated by a little space; a group with a title gets a heading.
    static let groups: [(title: String?, tabs: [SettingsTab])] = [
        (nil, [.general, .sync, .importData, .backup]),
        ("Appearance", [.appearance, .layout, .animations]),
        ("Browsing", [.tabs, .spaces, .search, .downloads]),
        ("Privacy", [.privacy, .passwords, .websites]),
        ("Add-ons", [.extensions, .mods]),
        (nil, [.shortcuts, .advanced, .about]),
    ]
}

// MARK: - Window

/// The Settings window wears the same tinted glass as the browser window.
final class SettingsWindowController: NSObject, @unchecked Sendable {
    /// The Settings window, once it has been opened (there is only ever one).
    private(set) static weak var current: SettingsWindowController?

    let window: NSWindow
    private let router = SettingsRouter()
    private let state: BrowserState
    private let settings = AppSettings.shared
    private var hostingView: NSHostingView<AnyView>!
    private let surface = WindowSurface()

    init(state: BrowserState) {
        self.state = state
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init()
        window.title = "Tuff Settings"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 720, height: 460)
        // An empty unified toolbar makes the title bar tall enough to centre the traffic lights
        // beside the sidebar's search field.
        window.toolbar = NSToolbar(identifier: "TuffSettings")
        window.toolbarStyle = .unified

        let root = SettingsView(router: router)
            .environment(router)
            .environment(state)
            .environment(settings)
            .environment(ExtensionManager.shared)
            .environment(DownloadManager.shared)
        hostingView = NSHostingView(rootView: AnyView(root))
        hostingView.sizingOptions = []
        hostingView.safeAreaRegions = []
        window.contentView = hostingView
        window.center()
        window.setFrameAutosaveName("TuffSettingsWindow")
        Self.current = self
        observe()
    }

    #if DEBUG
    /// Debug scripts: type `query` into the sidebar's search field, and with `open`, press Return.
    func debugSearch(_ query: String, open: Bool) {
        router.query = query
        if open, let best = SettingsSearch.best(for: query) { router.go(best.tab, anchor: best.anchor, mod: best.mod) }
    }
    #endif

    /// Shows `tab`, or with nil, the page that was showing last (⌘, works like Safari's).
    /// With `site`, Websites opens on that site's settings; with `mod`, Mods opens on that mod.
    func show(
        _ tab: SettingsTab?, anchor: String? = nil, site: String? = nil,
        profileID: UUID? = nil, sourceWindow: BrowserState? = nil, mod: ModSection? = nil
    ) {
        if let sourceWindow { router.sourceWindow = sourceWindow }
        if let profileID {
            router.activeProfileID = profileID
            if site != nil || router.siteProfileID == nil { router.siteProfileID = profileID }
        }
        if let tab { router.go(tab, anchor: anchor, site: site, profileID: profileID, mod: mod) }
        let wasVisible = window.isVisible
        if TestCopy.isHidden { TestCopy.place(window) } else { window.makeKeyAndOrderFront(nil) }
        applyTheme()
        // SwiftUI focuses the search field on open; leave it unfocused until clicked.
        if !wasVisible { DispatchQueue.main.async { self.window.makeFirstResponder(nil) } }
    }

    private func observe() {
        withObservationTracking {
            _ = settings.theme
            _ = state.currentSpaceIndex
            _ = state.spaces.map(\.colorHex)
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.applyTheme()
                self?.observe()
            }
        }
    }

    private func applyTheme() {
        let theme = settings.theme
        // Settings isn't a browser window: it keeps the space / theme tint even when Seamless
        // has the browser wearing the page's colour.
        surface.apply(theme, tint: state.baseTint, to: window)
        let dark = settings.chromeScheme(for: state.baseTint) == .dark
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if hostingView.appearance?.name != appearance?.name { hostingView.appearance = appearance }
        window.appearance = appearance
        if !window.isOpaque { window.invalidateShadow() }
    }
}

// MARK: - Root

struct SettingsView: View {
    @Bindable var router: SettingsRouter
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let tint = state.baseTint
        let theme = settings.theme
        let inset = CGFloat(max(6, theme.cardInset))
        let shape = RoundedRectangle(cornerRadius: CGFloat(theme.cardRadius), style: .continuous)

        HStack(spacing: 0) {
            SettingsSidebar(router: router)
                .frame(width: 228)

            ZStack {
                page(router.tab)
                    .id("\(router.tab.rawValue)|\(router.site ?? "")|\(router.mod?.rawValue ?? "")")
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                ZStack {
                    Color(nsColor: tint).opacity(theme.style.isOpaqueFill ? 0 : 0.5)
                    Rectangle().fill(.primary.opacity(0.035))
                }
            )
            .clipShape(shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5).allowsHitTesting(false))
            .modifier(CardShadow(cornerRadius: CGFloat(theme.cardRadius), opacity: 0.18, radius: 7, y: 2, hollow: true))
            .padding([.top, .bottom, .trailing], inset)
            .animation(settings.animationsEnabled ? Motion.quick : nil, value: router.tab)
            .animation(settings.animationsEnabled ? Motion.quick : nil, value: router.site)
            .animation(settings.animationsEnabled ? Motion.quick : nil, value: router.mod)
        }
        .background(WindowBackground(tint: Color(nsColor: tint)))
        .overlay {
            if let prompt = state.prompt, prompt.host == .settings {
                PromptOverlay(prompt: prompt)
                    .id(prompt.id)
                    .transition(.opacity)
            }
        }
        .environment(\.accent, Color(nsColor: tint.derivedAccent))
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func page(_ tab: SettingsTab) -> some View {
        switch tab {
        case .general: GeneralPage()
        case .sync: SyncPage()
        case .importData: ImportPage()
        case .backup: BackupPage()
        case .appearance: AppearancePage()
        case .layout: LayoutPage()
        case .animations: AnimationsPage()
        case .tabs: TabsPage()
        case .spaces: SpacesPage()
        case .search: SearchPage()
        case .privacy: PrivacyPage()
        case .passwords: PasswordsPage()
        case .websites:
            if let site = router.site { SiteDetailPage(origin: site) } else { WebsitesPage() }
        case .downloads: DownloadsPage()
        case .extensions: ExtensionsPage()
        case .mods:
            if let mod = router.mod { ModDetailPage(mod: mod) } else { ModsPage() }
        case .shortcuts: ShortcutsPage()
        case .advanced: AdvancedPage()
        case .about: AboutPage()
        }
    }
}

// MARK: - Sidebar

struct SettingsSidebar: View {
    @Bindable var router: SettingsRouter
    @FocusState private var searchFocused: Bool

    private var query: String { router.query }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 52)

            searchField
                .padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if query.trimmed.isEmpty {
                        ForEach(Array(SettingsTab.groups.enumerated()), id: \.offset) { index, group in
                            // A heading already sets a group apart, so it needs less space above.
                            if index > 0 { Color.clear.frame(height: group.title == nil ? 10 : 5) }
                            if let title = group.title {
                                Text(title.uppercased())
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .tracking(0.4)
                                    .foregroundStyle(.primary.opacity(0.4))
                                    .padding(.leading, 10)
                                    .padding(.bottom, 3)
                            }
                            ForEach(group.tabs) { row($0) }
                        }
                    } else {
                        let pages = SettingsSearch.pages(for: query)
                        let settings = SettingsSearch.results(for: query)
                        if pages.isEmpty && settings.isEmpty {
                            Text("No results")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.primary.opacity(0.45))
                                .padding(.horizontal, 10)
                                .padding(.top, 6)
                        }
                        ForEach(pages) { row($0) }
                        if !pages.isEmpty && !settings.isEmpty { Color.clear.frame(height: 8) }
                        ForEach(settings.prefix(40)) { entry in
                            SettingsResultRow(entry: entry) { open(entry) }
                        }
                    }
                }
                // Room to scroll the last row clear of the fade below.
                .padding(.bottom, 18)
            }
            .scrollIndicators(.never)
            // Fade the bottom edge so a list that runs past the window reads as one that scrolls.
            .mask(
                LinearGradient(
                    stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.92), .init(color: .clear, location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
            )

            Text(AboutPage.versionString)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary.opacity(0.32))
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
        }
        .padding(.horizontal, 10)
        .background(WindowDragArea())
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.45))
            TextField("Search settings", text: $router.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .focused($searchFocused)
                .onSubmit(openFirstResult)
            if !query.isEmpty {
                Button {
                    router.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary.opacity(0.4))
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.primary.opacity(searchFocused ? 0.12 : 0.08)))
        .animation(Motion.quick, value: query.isEmpty)
        .animation(Motion.quick, value: searchFocused)
    }

    private func row(_ tab: SettingsTab) -> some View {
        SidebarRow(tab: tab, selected: router.tab == tab) {
            router.go(tab)
        }
    }

    private func open(_ entry: SettingsSearchEntry) {
        router.go(entry.tab, anchor: entry.anchor, mod: entry.mod)
    }

    private func openFirstResult() {
        if let best = SettingsSearch.best(for: query) { router.go(best.tab, anchor: best.anchor, mod: best.mod) }
    }
}

private struct SidebarRow: View {
    @Environment(ExtensionManager.self) private var extensions
    let tab: SettingsTab
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary.opacity(selected ? 0.95 : 0.55))
                    .frame(width: 20)
                Text(tab.label)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(selected ? 0.96 : 0.78))
                Spacer(minLength: 0)
                if tab == .extensions, !extensions.records.isEmpty {
                    Text("\(extensions.records.count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.5))
                        .padding(.horizontal, 6)
                        .frame(height: 17)
                        .background(Capsule().fill(.primary.opacity(0.08)))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.primary.opacity(selected ? 0.15 : (hovering ? 0.07 : 0)))
                    .shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 3, y: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle(scale: 0.98))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: selected)
    }
}

// MARK: - General

struct GeneralPage: View {
    @Environment(AppSettings.self) private var settings
    @State private var isDefault = GeneralPage.checkDefault()

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "General", subtitle: "How Tuff starts, quits and moves.") {
            SettingsGroup(title: "Default browser") {
                SettingsRow(
                    title: isDefault ? "Tuff is your default browser" : "Tuff isn’t your default browser",
                    detail: isDefault ? "Links from other apps open here." : "Links from other apps open somewhere else.",
                    symbol: isDefault ? "checkmark.seal.fill" : "globe"
                ) {
                    if !isDefault {
                        Button("Make Default") { makeDefault() }
                            .buttonStyle(TuffButtonStyle(kind: .prominent))
                    }
                }
            }

            SettingsGroup(title: "Startup & quitting") {
                SwitchRow(title: "Reopen tabs", detail: "Pick up where you left off when Tuff opens. Spaces, pinned tabs and favourites are always kept.", isOn: $settings.general.restoreSession)
                SwitchRow(title: "Ask before quitting", detail: "Confirm ⌘Q so a stray keystroke doesn’t close everything.", isOn: $settings.behavior.confirmQuit)
            }

            SettingsGroup(title: "Menus") {
                SwitchRow(title: "Native right-click menu", detail: "Use the standard macOS menu instead of Tuff’s when you right-click a page, tab or sidebar item.", isOn: $settings.behavior.nativeContextMenu)
            }

        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            isDefault = Self.checkDefault()
        }
    }

    static func checkDefault() -> Bool {
        guard let probe = URL(string: "https://example.com"),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return false }
        return handler.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }

    private func makeDefault() {
        Self.makeDefaultBrowser { isDefault = Self.checkDefault() }
    }

    /// Asks macOS to open web links in Tuff; `done` runs on the main queue once it has answered.
    static func makeDefaultBrowser(_ done: @escaping () -> Void) {
        let app = Bundle.main.bundleURL
        NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "http") { _ in
            NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "https") { _ in
                DispatchQueue.main.async(execute: done)
            }
        }
    }
}

// MARK: - Appearance

struct AppearancePage: View {
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserState.self) private var state

    private let styleColumns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Theme", subtitle: "The window’s background and colour.") {
            SettingsGroup(title: "Background", footer: settings.theme.style.summary) {
                LazyVGrid(columns: styleColumns, spacing: 6) {
                    ForEach(BackgroundStyle.allCases) { style in
                        StyleTile(style: style)
                    }
                }
                .padding(8)
            }

            if settings.theme.style != .seamless {
                SettingsGroup(title: "Window") {
                    if !settings.theme.style.isOpaqueFill {
                        SliderRow(title: "Transparency", value: Binding(
                            get: { 1 - settings.theme.tintOpacity },
                            set: { settings.theme.tintOpacity = 1 - $0 }
                        ), range: 0...1)
                    }
                    if settings.theme.style == .glass {
                        SliderRow(
                            title: "Blur",
                            detail: (GlassBackdrop.isAvailable || WindowBlur.isAvailable) ? nil : "Not available on this version of macOS. Try Vibrancy.",
                            value: $settings.theme.blurRadius, range: 0...80, format: { "\(Int($0)) pt" }
                        )
                    }
                    SliderRow(title: "Grain", value: $settings.theme.grain, range: 0...1)
                    SliderRow(title: "Sheen", value: $settings.theme.sheen, range: 0...1)
                    SwitchRow(
                        title: "Seamless in Incognito windows",
                        detail: "Incognito windows take on the colour of the page’s header; other windows keep the background above.",
                        isOn: $settings.theme.incognitoSeamless
                    )
                }
            }

            SettingsGroup(title: "Colour") {
                SwitchRow(title: "Each space has its own colour", isOn: $settings.theme.useSpaceColors)
                if settings.theme.useSpaceColors {
                    SettingsRow(title: "“\(state.currentSpace.name)” colour") {
                        SwatchPicker(selected: state.currentSpace.colorHex) { hex in
                            withAnimation(Motion.smooth) { state.currentSpace.colorHex = hex }
                            state.scheduleSave()
                        }
                    }
                } else {
                    SettingsRow(title: "Tint") {
                        SwatchPicker(selected: settings.theme.tintHex) { hex in
                            withAnimation(Motion.smooth) { settings.theme.tintHex = hex }
                        }
                    }
                }
                SettingsRow(title: "Sidebar text", detail: "Match Tint picks light or dark text to suit the colour.") {
                    TuffMenu(selection: $settings.theme.appearance, options: AppearanceMode.allCases) { $0.label }
                }
            }

            SettingsGroup(title: "Page", footer: "The rounded card the page sits in, and the gap between it and the window’s edge.") {
                SliderRow(title: "Corner radius", value: $settings.theme.cardRadius, range: 0...24, step: 1, format: { "\(Int($0)) pt" })
                SliderRow(title: "Border gap", value: $settings.theme.cardInset, range: 0...20, step: 1, format: { "\(Int($0)) pt" })
            }

            HStack {
                Spacer()
                Button("Reset Theme") { withAnimation(Motion.smooth) { settings.resetTheme() } }
                    .buttonStyle(TuffButtonStyle())
                    .settingsAnchor("Reset Theme", radius: 10, inset: -4)
            }
        }
    }
}

/// How Tuff moves, and what a page shows while it loads.
private struct AnimationsPage: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Animations", subtitle: "What moves while you browse.") {
            SettingsGroup(title: "Motion", footer: "Tuff also follows Reduce Motion in System Settings › Accessibility.") {
                SwitchRow(title: "Reduce animations", detail: "Switch tabs and spaces without springs and fades.", isOn: $settings.general.reduceMotion)
                if !settings.general.reduceMotion {
                    SettingsRow(title: "Speed", detail: "How quickly panels, tabs and cards move.") {
                        TuffSegmented(selection: $settings.general.animationSpeed, options: AnimationSpeed.allCases) { $0.label }
                    }
                    SettingsRow(title: "Bounce", detail: "How much things spring past where they land before settling.") {
                        TuffSegmented(selection: $settings.general.animationBounce, options: AnimationBounce.allCases) { $0.label }
                    }
                }
            }

            SettingsGroup(title: "While a page loads", footer: "What a new or reopened page shows before it has drawn anything.") {
                HStack(spacing: 4) {
                    ForEach(LoadingBackdrop.allCases) { backdrop in
                        LoadingBackdropTile(backdrop: backdrop)
                    }
                }
                .padding(8)
                if settings.theme.loadingBackdrop == .color {
                    SettingsRow(title: "Loading colour") {
                        SwatchPicker(selected: settings.theme.loadingColorHex) { hex in
                            settings.theme.loadingColorHex = hex
                        }
                    }
                }
            }

            SettingsGroup(title: "While a page you’re on loads", footer: "Following a link keeps the old page up until the new one draws. The tab’s spinner always shows; these add to it.") {
                HStack(spacing: 4) {
                    ForEach(LoadingIndicator.allCases) { indicator in
                        LoadingIndicatorTile(indicator: indicator)
                    }
                }
                .padding(8)
            }
        }
    }
}

/// One loading indicator, drawn on a small page card; a click picks it.
private struct LoadingIndicatorTile: View {
    @Environment(AppSettings.self) private var settings
    let indicator: LoadingIndicator
    @State private var hovering = false

    var body: some View {
        let selected = settings.theme.loadingIndicator == indicator
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button {
            withAnimation(Motion.quick) { settings.theme.loadingIndicator = indicator }
        } label: {
            VStack(spacing: 7) {
                ZStack {
                    shape.fill(.primary.opacity(0.05))
                    // A page sketched in a few lines, so the bar and edge read as being on a page.
                    VStack(alignment: .leading, spacing: 5) {
                        Capsule().frame(width: 46, height: 5)
                        Capsule().frame(width: 80, height: 4)
                        Capsule().frame(width: 64, height: 4)
                    }
                    .foregroundStyle(.primary.opacity(0.12))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(12)
                    if indicator == .spinner {
                        LoadingSpinner(size: 18)
                    } else {
                        PageLoadIndicator(style: indicator, webView: nil, radius: 9, preview: true)
                    }
                }
                .frame(height: 64)
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        selected ? AnyShapeStyle(.primary.opacity(0.85)) : AnyShapeStyle(.primary.opacity(0.12)),
                        lineWidth: selected ? 2 : 0.5
                    )
                )
                Text(indicator.label)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.primary.opacity(selected ? 0.95 : 0.7))
            }
            .padding(5)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.primary.opacity(hovering ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle(scale: 0.97))
        .frame(maxWidth: .infinity)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: selected)
        .accessibilityLabel(indicator.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One loading backdrop, drawn as it looks (animating) in a small square; a click picks it.
private struct LoadingBackdropTile: View {
    @Environment(AppSettings.self) private var settings
    let backdrop: LoadingBackdrop
    @State private var hovering = false

    var body: some View {
        let selected = settings.theme.loadingBackdrop == backdrop
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button {
            withAnimation(Motion.quick) { settings.theme.loadingBackdrop = backdrop }
        } label: {
            VStack(spacing: 7) {
                LoadingBackdropView(
                    backdrop: backdrop, colorHex: settings.theme.loadingColorHex, radius: 9,
                    animated: settings.animationsEnabled, webView: nil, logoWidth: 30, preview: true
                )
                .aspectRatio(1, contentMode: .fit)
                .overlay(
                    shape.strokeBorder(
                        selected ? AnyShapeStyle(.primary.opacity(0.85)) : AnyShapeStyle(.primary.opacity(0.12)),
                        lineWidth: selected ? 2 : 0.5
                    )
                )
                Text(backdrop.label)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.primary.opacity(selected ? 0.95 : 0.7))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(5)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.primary.opacity(hovering ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle(scale: 0.97))
        .frame(maxWidth: .infinity)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: selected)
        .accessibilityLabel(backdrop.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One background style, drawn as a small window so the four look as different as they are:
/// Glass shows a colourful desktop blurred through the tint, Vibrancy the system's milky frosted
/// material, Solid a flat opaque tint, and Seamless chrome painted the colour of the page's header.
struct StyleTile: View {
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserState.self) private var state
    let style: BackgroundStyle
    @State private var hovering = false

    var body: some View {
        let selected = settings.theme.style == style
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button {
            withAnimation(Motion.smooth) { settings.theme.style = style }
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                StylePreview(
                    style: style,
                    tint: Color(nsColor: state.baseTint),
                    theme: settings.theme,
                    horizontal: state.tabLayout == .horizontal
                )
                .frame(height: 74)
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        selected ? AnyShapeStyle(.primary.opacity(0.85)) : AnyShapeStyle(.primary.opacity(0.12)),
                        lineWidth: selected ? 2 : 0.5
                    )
                )
                Text(style.label)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.primary.opacity(selected ? 0.95 : 0.7))
                    .padding(.leading, 2)
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.primary.opacity(hovering ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle(scale: 0.97))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.quick, value: selected)
        .help(style.summary)
    }
}

private struct StylePreview: View {
    let style: BackgroundStyle
    let tint: Color
    let theme: Theme
    let horizontal: Bool

    /// The page's header colour in the Seamless sample.
    private static let header = Color(red: 0.93, green: 0.42, blue: 0.27)

    var body: some View {
        ZStack {
            backdrop
            MiniWindow(
                horizontal: horizontal,
                seamless: style == .seamless,
                chromeInk: style == .vibrancy ? Color.primary.opacity(0.28) : Color.white.opacity(0.42),
                header: style == .seamless ? Self.header : nil
            )
        }
    }

    @ViewBuilder private var backdrop: some View {
        switch style {
        case .glass:
            // The desktop, blurred through a see-through tint.
            ZStack {
                Wallpaper().blur(radius: 5)
                tint.opacity(min(theme.tintOpacity, 0.6))
                Image(nsImage: Grain.image).resizable(resizingMode: .tile).opacity(theme.grain * 0.5).blendMode(.overlay)
            }
        case .vibrancy:
            // The system's frosted material: neutral and milky, the colour behind washed out.
            ZStack {
                Wallpaper().saturation(0.35).blur(radius: 12)
                Color(nsColor: .windowBackgroundColor).opacity(0.72)
            }
        case .solid:
            // One flat, opaque colour; nothing shows through.
            ZStack {
                tint
                Image(nsImage: Grain.image).resizable(resizingMode: .tile).opacity(theme.grain * 0.5).blendMode(.overlay)
            }
        case .seamless:
            Self.header
        }
    }
}

/// A colourful desktop for the see-through samples to show.
private struct Wallpaper: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                LinearGradient(colors: [Color(red: 0.16, green: 0.20, blue: 0.55), Color(red: 0.42, green: 0.16, blue: 0.52)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle().fill(Color(red: 1.0, green: 0.58, blue: 0.22)).frame(width: w * 0.55).position(x: w * 0.18, y: h * 0.2)
                Circle().fill(Color(red: 0.98, green: 0.36, blue: 0.62)).frame(width: w * 0.5).position(x: w * 0.9, y: h * 0.95)
                Circle().fill(Color(red: 0.22, green: 0.82, blue: 0.78)).frame(width: w * 0.38).position(x: w * 0.62, y: h * 0.05)
            }
        }
    }
}

/// The browser in miniature: its sidebar (or tab row and toolbar) and the page.
private struct MiniWindow: View {
    let horizontal: Bool
    let seamless: Bool
    let chromeInk: Color
    /// Seamless: the page's header colour, which the chrome around it shares.
    let header: Color?

    var body: some View {
        let inset: CGFloat = seamless ? 0 : 4
        if horizontal {
            VStack(spacing: 0) {
                HStack(spacing: 2.5) {
                    lights
                    ForEach(0..<3) { i in
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(chromeInk.opacity(i == 0 ? 1.6 : 0.8))
                            .frame(width: 16, height: 7)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 5)
                .frame(height: 13)
                Capsule().fill(chromeInk.opacity(0.9)).frame(height: 5).padding(.horizontal, 6).padding(.vertical, 2.5)
                page(inset: inset).padding([.leading, .trailing, .bottom], inset)
            }
        } else {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    lights.padding(.top, 4)
                    Capsule().fill(chromeInk.opacity(0.9)).frame(height: 6)
                    ForEach(0..<3) { i in
                        Capsule().fill(chromeInk.opacity(i == 0 ? 1.5 : 0.75)).frame(width: i == 0 ? 22 : 18, height: 3.5)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 5)
                .frame(width: 34)
                page(inset: inset).padding([.top, .trailing, .bottom], inset)
            }
        }
    }

    private var lights: some View {
        HStack(spacing: 2) {
            Circle().fill(Color(red: 1, green: 0.37, blue: 0.34))
            Circle().fill(Color(red: 1, green: 0.74, blue: 0.18))
            Circle().fill(Color(red: 0.16, green: 0.79, blue: 0.25))
        }
        .frame(width: 17, height: 4.5)
    }

    /// A page: a header bar and some lines of text. In Seamless its header is the chrome's colour
    /// and it sits flush against it, so the two read as one.
    private func page(inset: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: seamless ? 0 : 4, style: .continuous)
        return VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .leading) {
                (header ?? Color(white: 0.86))
                HStack(spacing: 3) {
                    Circle().fill(header == nil ? Color(white: 0.6) : .white.opacity(0.9)).frame(width: 5, height: 5)
                    ForEach(0..<3) { _ in
                        Capsule().fill(header == nil ? Color(white: 0.7) : .white.opacity(0.7)).frame(width: 8, height: 2)
                    }
                }
                .padding(.leading, 5)
            }
            .frame(height: 11)
            VStack(alignment: .leading, spacing: 3) {
                Capsule().fill(Color(white: 0.55)).frame(width: 30, height: 3)
                ForEach(0..<3) { i in
                    Capsule().fill(Color(white: 0.78)).frame(width: i == 2 ? 28 : 46, height: 2.5)
                }
            }
            .padding(.leading, 5)
            Spacer(minLength: 0)
        }
        .background(Color(white: 0.97))
        .clipShape(shape)
    }
}

// MARK: - Layout

struct LayoutPage: View {
    @Environment(AppSettings.self) private var settings
    @Environment(SettingsRouter.self) private var router: SettingsRouter?

    /// Rows that only matter in one layout, so a search for one still finds it when neither window uses that layout.
    private static let sidebarAnchors: Set<String> = ["group:Sidebar", "Side", "Width", "Compact rows", "Show at the edge"]
    private static let stripAnchors: Set<String> = ["group:Tab strip", "Folders open", "When tabs fill the bar", "Bookmarks bar"]

    private func uses(_ layout: TabLayout) -> Bool {
        settings.tabs.layout == layout || settings.tabs.incognitoLayout == layout
    }

    private func searched(_ anchors: Set<String>) -> Bool {
        guard let target = router?.target, target.tab == .layout else { return false }
        return anchors.contains(target.anchor)
    }

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Layout", subtitle: "Where your tabs go.") {
            HStack(spacing: 12) {
                ForEach(TabLayout.allCases) { layout in
                    let selected = settings.tabs.layout == layout
                    ChoiceTile(title: layout.label, symbol: layout.symbol, selected: selected) {
                        withAnimation(Motion.snappy) { settings.tabs.layout = layout }
                    } preview: {
                        LayoutPreview(layout: layout, running: selected)
                            .frame(height: 112)
                    }
                }
            }
            .settingsAnchor("Tab layout", radius: 14, inset: 0)

            TabAreaPicker()
                .settingsAnchor("Tab area", radius: 14, inset: 0)

            SettingsGroup {
                SettingsRow(title: "Incognito windows", symbol: "eyeglasses") {
                    TuffSegmented(selection: $settings.tabs.incognitoLayout, options: TabLayout.allCases) { $0.label }
                }
                SwitchRow(
                    title: "Always show close buttons",
                    detail: "Otherwise they appear on hover.",
                    symbol: "xmark.square",
                    isOn: $settings.tabs.alwaysShowCloseButton
                )
            }

            if uses(.vertical) || searched(Self.sidebarAnchors) {
                SettingsGroup(title: "Sidebar") {
                    SettingsRow(title: "Side", symbol: settings.tabs.sidebarSide.symbol) {
                        TuffSegmented(selection: $settings.tabs.sidebarSide, options: SidebarSide.allCases) { $0.label }
                    }
                    SliderRow(title: "Width", symbol: "arrow.left.and.right.square", value: $settings.general.sidebarWidth, range: 200...420, step: 1, format: { "\(Int($0)) pt" })
                    SwitchRow(title: "Compact rows", detail: "Fit more tabs.", symbol: "list.bullet", isOn: $settings.tabs.compactRows)
                    SwitchRow(
                        title: "Show at the edge",
                        detail: "When hidden" + (MenuShortcuts.keys(#selector(AppDelegate.toggleSidebar(_:))).map { " (\($0))" } ?? "")
                            + ", point at the window’s \(settings.tabs.sidebarSide == .right ? "right" : "left") edge to bring it back.",
                        symbol: "cursorarrow.motionlines",
                        isOn: $settings.behavior.peekSidebarOnEdge
                    )
                }
                .transition(.opacity)
            }

            if uses(.horizontal) || searched(Self.stripAnchors) {
                SettingsGroup(title: "Tab strip") {
                    SettingsRow(title: "Folders open", detail: "Sideways works like Chrome’s tab groups.", symbol: settings.tabs.horizontalFolderStyle.symbol) {
                        TuffSegmented(selection: $settings.tabs.horizontalFolderStyle, options: HorizontalFolderStyle.allCases) { $0.label }
                    }
                    SettingsRow(title: "When tabs fill the bar", detail: "Shrink keeps every tab in view.", symbol: "arrow.left.and.right") {
                        TuffSegmented(selection: $settings.tabs.horizontalTabOverflow, options: HorizontalTabOverflow.allCases) { $0.label }
                    }
                    SwitchRow(
                        title: "Bookmarks bar",
                        detail: MenuShortcuts.keys(#selector(AppDelegate.toggleBookmarksBar(_:))).map { "Under the address bar. \($0) shows or hides it." } ?? "Under the address bar.",
                        symbol: "bookmark",
                        isOn: $settings.tabs.showBookmarksBar
                    )
                }
                .transition(.opacity)
            }
        }
        .animation(Motion.snappy, value: uses(.vertical))
        .animation(Motion.snappy, value: uses(.horizontal))
    }
}

// MARK: - Tabs

struct TabsPage: View {
    @Environment(AppSettings.self) private var settings

    static let idleOptions = [0, 12, 24, 168, 720]
    static func idleLabel(_ hours: Int) -> String {
        switch hours {
        case 0: "Never"
        case 12: "12 hours"
        case 24: "1 day"
        case 168: "1 week"
        case 720: "30 days"
        default: "\(hours) hours"
        }
    }

    private static let sleepOptions = [10, 30, 60, 180, 0]
    private static func sleepLabel(_ minutes: Int) -> String {
        switch minutes {
        case 0: "Never"
        case 60: "1 hour"
        case 180: "3 hours"
        default: "\(minutes) minutes"
        }
    }

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Tabs", subtitle: "Opening, closing and tidying up.") {
            SettingsGroup {
                SettingsRow(
                    title: "Tab position",
                    detail: settings.tabs.layout == .vertical ? "Vertical, in the sidebar." : "Horizontal, across the top of the window.",
                    symbol: settings.tabs.layout.symbol
                ) {
                    SettingsLink(title: "Layout", tab: .layout, anchor: "Tab layout")
                }
            }

            SettingsGroup(title: "Opening") {
                SettingsRow(title: "New tabs go at the", detail: "Links opened from a page go right after it.") {
                    TuffSegmented(selection: $settings.tabs.newTabPosition, options: NewTabPosition.allCases) { $0.label }
                }
                SwitchRow(
                    title: "Switch to tabs opened with ⌘-click",
                    detail: "Hold ⇧ while clicking to do the opposite.",
                    isOn: $settings.tabs.foregroundLinks
                )
                SwitchRow(
                    title: "Open a New Tab page",
                    detail: (MenuShortcuts.keys(#selector(AppDelegate.newTab(_:))).map { "\($0) opens" } ?? "New Tab opens") + " an empty tab, then you type where to go. Set separately for each layout; this is the \(settings.tabs.layout.label.lowercased()) one.",
                    isOn: settings.tabs.layout == .horizontal ? $settings.tabs.newTabPageHorizontal : $settings.tabs.newTabPageVertical
                )
            }

            SettingsGroup(title: "Closing", footer: "Pinned tabs and favourites are never closed automatically." + (MenuShortcuts.keys(#selector(AppDelegate.reopenClosedTab(_:))).map { " \($0) brings a closed tab back." } ?? "")) {
                SettingsRow(title: "After closing a tab, show") {
                    TuffMenu(selection: $settings.tabs.afterClose, options: AfterCloseSelection.allCases) { $0.label }
                }
                SettingsRow(title: "Close tabs I haven’t viewed in", detail: "Keeps the sidebar tidy. Closed tabs stay in History › Archived Tabs for 30 days.") {
                    TuffMenu(selection: $settings.tabs.closeIdleAfterHours, options: Self.idleOptions, label: Self.idleLabel)
                    Button("Show Archive") {
                        BrowserState.shared.open(url: URL(string: InternalPage.history.url.absoluteString + "#archived")!, mode: .newTab)
                        AppDelegate.shared?.showMainWindow()
                    }
                    .buttonStyle(TuffButtonStyle())
                }
            }

            SettingsGroup(title: "Video", footer: (MenuShortcuts.keys(#selector(AppDelegate.togglePictureInPicture(_:))) ?? "View › Picture in Picture") + " puts the current tab’s video in Picture in Picture, or brings it back.") {
                SwitchRow(
                    title: "Picture in Picture when switching tabs",
                    detail: "A video playing with sound keeps playing in a floating window when you leave its tab, and goes back when you return.",
                    isOn: $settings.tabs.autoPictureInPicture
                )
            }

            SettingsGroup(title: "Memory", footer: "Unloaded tabs stay in the sidebar and reload where you left off when you click them. Tabs playing audio or a video in Picture in Picture are never unloaded.") {
                SettingsRow(title: "Unload background tabs after") {
                    TuffMenu(selection: $settings.general.sleepAfterMinutes, options: Self.sleepOptions, label: Self.sleepLabel)
                }
                let keptSites = SiteSettings.shared.neverSleepSites
                SettingsRow(
                    title: "Sites never unloaded",
                    detail: keptSites.isEmpty
                        ? "None. To keep a site’s tabs loaded, set Unloading to Never in its site settings (the page menu)."
                        : "Their tabs stay loaded, even when the Mac runs low on memory. You can still unload one yourself.",
                    symbol: "moon.zzz"
                )
                ForEach(keptSites, id: \.self) { site in
                    SettingsRow(title: site, symbol: "globe") {
                        Button("Remove") {
                            SiteSettings.shared.update(key: site, incognito: false) { $0.neverSleep = nil }
                        }
                        .buttonStyle(TuffButtonStyle())
                    }
                }
            }
        }
    }
}

// MARK: - Spaces

struct SpacesPage: View {
    @Environment(BrowserState.self) private var state
    @Environment(SettingsRouter.self) private var router: SettingsRouter?

    /// Shares bookmarks between profiles, or gives each its own again. When more than one
    /// profile has bookmarks, asks first: they're put together, which turning it off doesn't undo.
    @MainActor
    private func setSharedBookmarks(_ on: Bool) async {
        let main = BrowserState.shared
        // The main window's profile first, so its bookmarks keep their order at the top.
        let profiles = [main.currentProfile.id] + main.profiles.map(\.id).filter { $0 != main.currentProfile.id }
        let store = BookmarkStore.shared
        if on, store.profilesWithBookmarks(among: profiles) > 1 {
            let confirmed = await PromptPresenter.present(Prompt(
                host: .settings,
                symbol: "star.fill",
                symbolColor: .systemYellow,
                title: "Use the same bookmarks in every profile?",
                message: "Every profile’s bookmarks are put together into one set. A page bookmarked in more than one profile is kept once, and folders with the same name are joined. Turning this off later gives each profile a copy of the combined set.",
                confirmTitle: "Combine Bookmarks"
            ))
            guard confirmed else { return }
        }
        withAnimation(Motion.snappy) { store.setShared(on, profiles: profiles) }
    }

    private var normalWindows: [BrowserState] {
        let windows = BrowserState.normalWindows
        return windows.isEmpty ? [state] : windows
    }

    var body: some View {
        let windows = normalWindows
        let targetWindow = router?.preferredWindow ?? state
        SettingsPage(title: "Spaces & Profiles", subtitle: "Separate sets of tabs, each with its own colour, and who they’re signed in as.") {
            if windows.count == 1 {
                SettingsGroup(title: "Spaces", footer: MenuShortcuts.numberedText(#selector(AppDelegate.selectSpaceByNumber(_:))).isEmpty ? "Switch spaces by swiping sideways with two fingers on the sidebar." : "Switch spaces with \(MenuShortcuts.numberedText(#selector(AppDelegate.selectSpaceByNumber(_:)))), or swipe sideways with two fingers on the sidebar.") {
                    ForEach(Array(windows[0].spaces.enumerated()), id: \.element.id) { index, space in
                        SpaceSettingsRow(owner: windows[0], space: space, index: index)
                    }
                }
            } else {
                ForEach(Array(windows.enumerated()), id: \.element.sessionWindowID) { winIndex, window in
                    SettingsGroup(
                        title: "Spaces · Window \(winIndex + 1)",
                        footer: winIndex == windows.count - 1
                            ? (MenuShortcuts.numberedText(#selector(AppDelegate.selectSpaceByNumber(_:))).isEmpty ? "Switch spaces by swiping sideways with two fingers on the sidebar." : "Switch spaces with \(MenuShortcuts.numberedText(#selector(AppDelegate.selectSpaceByNumber(_:)))), or swipe sideways with two fingers on the sidebar.")
                            : nil
                    ) {
                        ForEach(Array(window.spaces.enumerated()), id: \.element.id) { index, space in
                            SpaceSettingsRow(owner: window, space: space, index: index)
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button {
                    targetWindow.addSpace(select: false)
                } label: {
                    Label("New Space", systemImage: "plus")
                }
                .buttonStyle(TuffButtonStyle(kind: .prominent))
            }
            SettingsGroup(
                title: "Profiles",
                footer: "Every space belongs to a profile. Spaces on the same profile share cookies, sign-ins, bookmarks and the favourites at the top of the sidebar; each profile signs in to sites separately. Extensions can be limited to a profile in Extensions."
            ) {
                ForEach(state.profiles) { profile in
                    ProfileSettingsRow(profile: profile)
                }
                SwitchRow(
                    title: "Same bookmarks in every profile",
                    detail: "Every profile shows and changes one set of bookmarks. Turned off, each profile keeps its own copy.",
                    isOn: Binding(get: { BookmarkStore.shared.isShared }, set: { on in Task { await setSharedBookmarks(on) } })
                )
            }
            HStack {
                Spacer()
                Button {
                    state.addProfile()
                } label: {
                    Label("New Profile", systemImage: "plus")
                }
                .buttonStyle(TuffButtonStyle(kind: .prominent))
            }
        }
    }
}

private struct SpaceSettingsRow: View {
    let owner: BrowserState
    @Bindable var space: Space
    let index: Int
    @State private var editingLook = false

    private let iconColumns = Array(repeating: GridItem(.fixed(30), spacing: 6), count: 8)

    var body: some View {
        let current = owner.currentSpace === space
        HStack(spacing: 12) {
            Button { editingLook = true } label: {
                Image(systemName: space.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(space.color.luminance > 0.55 ? Color.black.opacity(0.75) : .white)
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(nsColor: space.color)))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.primary.opacity(0.18), lineWidth: 0.5))
            }
            .buttonStyle(SquishButtonStyle())
            .help("Change icon and colour")
            .popover(isPresented: $editingLook, arrowEdge: .bottom) { lookEditor }

            TuffTextField(placeholder: "Space name", text: $space.name, width: 170)

            if current {
                Text("Showing")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.5))
                    .padding(.horizontal, 7)
                    .frame(height: 19)
                    .background(Capsule().fill(.primary.opacity(0.08)))
                    .fixedSize()
            }

            Spacer(minLength: 8)

            Text("\(space.allPinned.count + space.tabs.count) tabs")
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.primary.opacity(0.42))

            TuffMenu(
                selection: Binding(
                    get: { space.profileID },
                    set: { id in if let p = owner.profiles.first(where: { $0.id == id }) { owner.setProfile(p, for: space) } }
                ),
                options: owner.profiles.map(\.id),
                label: { id in owner.profiles.first { $0.id == id }?.name ?? "—" }
            )
            .help("Profile")

            HStack(spacing: 0) {
                IconButton(symbol: "chevron.up", size: 11, side: 24, help: "Move Up", disabled: index == 0) {
                    owner.moveSpace(from: index, to: index - 1)
                }
                IconButton(symbol: "chevron.down", size: 11, side: 24, help: "Move Down", disabled: index == owner.spaces.count - 1) {
                    owner.moveSpace(from: index, to: index + 1)
                }
                IconButton(symbol: "trash", size: 11, side: 24, help: "Delete Space and Its Tabs", disabled: owner.spaces.count < 2) {
                    owner.confirmDelete(space, from: .settings)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onChange(of: space.name) { _, _ in owner.scheduleSave() }
        .onChange(of: space.icon) { _, _ in owner.scheduleSave() }
        .onChange(of: space.colorHex) { _, _ in owner.scheduleSave() }
    }

    private var lookEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Icon").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            LazyVGrid(columns: iconColumns, spacing: 6) {
                ForEach(Space.icons, id: \.self) { icon in
                    Button {
                        withAnimation(Motion.snappy) { space.icon = icon }
                    } label: {
                        Image(systemName: icon)
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 30, height: 30)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(space.icon == icon ? 0.16 : 0.05)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SquishButtonStyle())
                }
            }
            SpaceColorPicker(hex: space.colorHex) { space.colorHex = $0 }
                .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 8 * 30 + 7 * 6 + 32)
    }
}

// MARK: - Search

struct SearchPage: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        let engine = settings.general.searchEngine
        let hasSuggestions = engine.suggestURL(for: "a") != nil
        SettingsPage(title: "Search", subtitle: "What happens when you type something that isn’t an address.") {
            SettingsGroup {
                SettingsRow(title: "Search engine") {
                    TuffMenu(selection: $settings.general.searchEngine, options: SearchEngine.allCases) { $0.label }
                }
                if engine == .custom {
                    let template = settings.search.customTemplate
                    let valid = SearchEngine.isValidTemplate(template)
                    SettingsRow(
                        title: "Search URL",
                        detail: template.isEmpty ? "Use %s where the search terms go." : (valid ? "Looks good." : "Needs to be an http(s) address containing %s. Google is used until then.")
                    ) {
                        TuffTextField(placeholder: "https://example.com/search?q=%s", text: $settings.search.customTemplate, width: 250, monospaced: true)
                    }
                }
            }

            SettingsGroup(
                title: "Suggestions in the command bar",
                footer: hasSuggestions ? "Search suggestions send what you type to \(engine.label) as you type." : "\(engine.label) doesn’t offer search suggestions."
            ) {
                SwitchRow(title: "Search suggestions", detail: "From \(engine.label).", isOn: $settings.general.searchSuggestions)
                    .disabled(!hasSuggestions)
                SwitchRow(title: "Pages from your history", isOn: $settings.search.historySuggestions)
                SwitchRow(title: "Open tabs", detail: "Jump to a tab that’s already open instead of opening it again.", isOn: $settings.search.openTabSuggestions)
                SwitchRow(title: "Bookmarks", isOn: $settings.search.bookmarkSuggestions)
            }

            SettingsGroup(title: "Bangs") {
                SettingsRow(
                    title: "DuckDuckGo Bangs",
                    detail: settings.mods.bangs ? "On. Type !yt, !w, !gh… to search that site directly." : "Off. Turn on to search sites directly with !yt, !w, !gh…",
                    symbol: "exclamationmark"
                ) {
                    SettingsLink(title: "Mods", tab: .mods, mod: .bangs)
                }
            }
        }
    }
}

// MARK: - Privacy & Security

struct PrivacyPage: View {
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserState.self) private var state
    @State private var historyCount = 0
    @State private var siteCount: Int?

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Privacy & Security", subtitle: "What Tuff remembers, and what it blocks.") {
            SettingsGroup(title: "History") {
                SwitchRow(title: "Save browsing history", detail: "Used for suggestions in the command bar.", isOn: $settings.privacy.saveHistory)
                SwitchRow(title: "Clear history when Tuff quits", isOn: $settings.privacy.clearHistoryOnQuit)
                SettingsRow(title: "History in \(state.currentProfile.name)", detail: historyCount == 1 ? "1 page" : "\(historyCount.formatted()) pages") {
                    Button("Show History") { AppDelegate.shared?.showHistory(nil) }
                        .buttonStyle(TuffButtonStyle())
                    ConfirmButton(title: "Clear History") {
                        let profileID = state.currentProfile.id
                        HistoryStore.shared.clear(profileID: profileID)
                        state.forgetClosedTabs(profileID: profileID)
                        historyCount = 0
                    }
                }
            }

            .onChange(of: state.currentProfile.id, initial: true) { _, id in
                historyCount = HistoryStore.shared.count(profileID: id)
            }

            SettingsGroup(title: "Website data", footer: "Removing website data signs you out of most sites, in every profile.") {
                SettingsRow(title: "Cookies and site data", detail: siteCountText) {
                    ConfirmButton(title: "Remove All") {
                        let group = DispatchGroup()
                        for store in DataStores.all {
                            group.enter()
                            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { group.leave() }
                        }
                        group.notify(queue: .main) {
                            // The saved sign-ins go too, or a crash before the next save would bring them back.
                            SessionCookies.save()
                            refreshSiteCount()
                        }
                    }
                }
                SettingsRow(title: "Remove recent data", detail: "Cookies and site data stored or changed in that time.") {
                    Menu {
                        ForEach(WebsiteData.Range.allCases.filter { $0 != .allTime }) { range in
                            Button("From \(range.label)…") { removeRecentData(range) }
                        }
                    } label: {
                        Text("Remove…")
                    }
                    .menuStyle(.button)
                    .fixedSize()
                }
                WebsiteDataSitesRow(onChange: refreshSiteCount)
                SettingsRow(title: "Cache", detail: "Copies of pages and images that make sites load faster.") {
                    ConfirmButton(title: "Empty Cache", confirmTitle: "Empty?") {
                        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache]
                        for store in DataStores.all { store.removeData(ofTypes: types, modifiedSince: .distantPast) {} }
                    }
                }
            }

            SettingsGroup(title: "Content blocking", footer: "Uses EasyList, EasyPrivacy, the uBlock filter lists and Peter Lowe’s list, updated every 12 hours. Turn it off for one site from the page menu.") {
                SwitchRow(title: "Block ads and trackers", detail: "Stops ad and tracking requests before they load, and hides empty ad spaces.", isOn: $settings.privacy.blockAds)
                if !settings.privacy.adBlockAllowlist.isEmpty {
                    SettingsRow(title: "Allowed sites", detail: settings.privacy.adBlockAllowlist.joined(separator: ", ")) {
                        ConfirmButton(title: "Clear", confirmTitle: "Clear?") { settings.privacy.adBlockAllowlist = [] }
                    }
                }
            }

            RegionalListsGroup()

            MyFiltersGroup()

            SettingsGroup(title: "Security") {
                SwitchRow(title: "Upgrade to HTTPS", detail: "Try a secure connection for every site, and use an insecure one only when the site has nothing else.", isOn: $settings.privacy.upgradeToHTTPS)
                SwitchRow(title: "Always use secure connections", detail: "Warn before opening a site that doesn’t support HTTPS.", isOn: $settings.privacy.httpsOnly)
                SwitchRow(title: "Warn about fraudulent websites", isOn: $settings.privacy.fraudWarnings)
            }

            SettingsGroup(title: "Tracking") {
                SwitchRow(
                    title: "Ask sites not to sell or share my data",
                    detail: "Sends Global Privacy Control with every request. Where the law backs it, as in California, sites must honour it. Applies to pages loaded from now on.",
                    isOn: $settings.privacy.globalPrivacyControl
                )
            }

            SettingsGroup(title: "Translation", footer: "Translating on this Mac is private, and works offline once a language is downloaded. Google Translate sends the page’s text to Google. Incognito windows always ask before using it.") {
                SettingsRow(title: "When a language isn’t on this Mac", detail: "Download it, or translate with Google Translate.") {
                    TuffMenu(selection: $settings.privacy.translationFallback, options: TranslationFallback.allCases, label: \.label)
                }
            }

            SettingsGroup(title: "Analytics", footer: "A count of how many people use Tuff each day: the app and macOS version, updates, and how settings like tab layout and search engine are set. Never the pages you visit, what you search for, or anything that identifies you.") {
                SwitchRow(title: "Share anonymous usage statistics", isOn: $settings.privacy.shareUsageStats)
            }

            SettingsGroup(title: "Websites") {
                SettingsRow(title: "Permissions, pop-ups, JavaScript and zoom", detail: "What each site may do, and how its pages are shown.", symbol: "globe") {
                    SettingsLink(title: "Websites", tab: .websites)
                }
            }
        }
        .onAppear(perform: refreshSiteCount)
    }

    /// Asks on a card, then removes the data from that stretch of time in every profile.
    private func removeRecentData(_ range: WebsiteData.Range) {
        Task { @MainActor in
            let confirmed = await PromptPresenter.present(Prompt(
                host: .settings,
                symbol: "clock.arrow.circlepath", symbolColor: .red,
                title: "Remove data from \(range.label.lowercased())?",
                message: "Cookies and site data stored or changed since then are removed in every profile. Sites you used in that time may sign you out.",
                confirmTitle: "Remove", destructive: true
            ))
            guard confirmed else { return }
            WebsiteData.remove(range) { refreshSiteCount() }
        }
    }

    private var siteCountText: String {
        guard let siteCount else { return "Counting…" }
        return siteCount == 1 ? "1 website stores data" : "\(siteCount) websites store data"
    }

    private func refreshSiteCount() {
        // The same site signed in on two profiles counts once.
        var sites = Set<String>()
        let group = DispatchGroup()
        for store in DataStores.all {
            group.enter()
            store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
                sites.formUnion(records.map(\.displayName))
                group.leave()
            }
        }
        group.notify(queue: .main) { siteCount = sites.count }
    }
}

// MARK: - Websites

/// Everything that's about what sites may do and how their pages are shown: permissions they've
/// asked for, pop-ups, JavaScript, autoplay, and zoom. Each site with settings of its own is
/// listed, and opens on its own page (`SiteDetailPage`).
struct WebsitesPage: View {
    @Environment(AppSettings.self) private var settings
    private var siteSettings = SiteSettings.shared
    private var siteZoom = SiteZoom.shared

    private static let zoomOptions: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2]
    private static let fontOptions: [Double] = [0, 9, 10, 11, 12, 14, 16, 18, 20, 24]

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Websites", subtitle: "What sites may do, and how their pages are shown.") {
            SettingsGroup(title: "Site permissions", footer: "Camera, microphone, location and notifications.") {
                SwitchRow(
                    title: "Remember my choice by default",
                    detail: "Starts the “Remember for this site” switch on when a site asks.",
                    isOn: $settings.privacy.rememberMediaPermissions
                )
                SwitchRow(
                    title: "Block location requests",
                    detail: "Sites asking for your location are refused without a prompt. A site you've set to Allow still gets it.",
                    isOn: $settings.privacy.blockLocationRequests
                )
            }

            SpeechMicrophonesGroup()

            SiteListGroup()

            OpenInAppAnswersGroup()

            WebAppsGroup()

            SettingsGroup(title: "Content", footer: "Pop-up and autoplay changes apply to tabs opened from now on.") {
                SwitchRow(title: "Block pop-ups", detail: "Pages can open new tabs only when you click something.", isOn: $settings.privacy.blockPopups)
                SwitchRow(title: "Block cross-site cookies", detail: "Stops sites tracking you through other sites. An embedded site can still ask to use its cookies.", isOn: $settings.privacy.blockCrossSiteCookies)
                SwitchRow(title: "Allow JavaScript", detail: "Most sites need it. Takes effect on the next page load.", isOn: $settings.privacy.javaScript)
                SettingsRow(title: "Autoplay video and audio") {
                    TuffSegmented(selection: $settings.privacy.autoplay, options: AutoplayPolicy.allCases) { $0.label }
                }
            }

            let access = siteSettings.storageAccess.keys.sorted()
            if !access.isEmpty {
                SettingsGroup(title: "Cross-site cookies", footer: "Embedded sites you let use, or stopped using, their cookies on another site.") {
                    ForEach(access, id: \.self) { key in
                        let parts = key.split(separator: "|").map(String.init)
                        let allowed = siteSettings.storageAccess[key] == true
                        SettingsRow(title: parts.first ?? key, detail: "Cookies on \(parts.last ?? "") · \(allowed ? "Allowed" : "Blocked")", symbol: "lock.open") {
                            IconButton(symbol: "xmark", size: 10, side: 24, help: "Forget") {
                                withAnimation(Motion.snappy) { siteSettings.removeStorageAccess(key) }
                            }
                        }
                    }
                }
            }

            SettingsGroup(title: "Zoom & text", footer: "Zoom is remembered for each site. Default zoom applies to the rest; " + (MenuShortcuts.keys(#selector(AppDelegate.zoomReset(_:))) ?? "View › Actual Size") + " puts a site back to it.") {
                SettingsRow(title: "Default zoom") {
                    TuffMenu(selection: $settings.advanced.defaultZoom, options: Self.zoomOptions) { "\(Int(($0 * 100).rounded()))%" }
                        .onChange(of: settings.advanced.defaultZoom) { siteZoom.refreshOpenTabs() }
                }
                SwitchRow(
                    title: "Zoom text only",
                    detail: "Scale text size without enlarging images or page layout.",
                    isOn: $settings.advanced.textOnlyZoom
                )
                .onChange(of: settings.advanced.textOnlyZoom) { siteZoom.refreshOpenTabs() }
                ForEach(siteZoom.saved.keys.sorted(), id: \.self) { site in
                    SettingsRow(title: site, symbol: "plus.magnifyingglass") {
                        Text("\(Int(((siteZoom.saved[site] ?? 1) * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary.opacity(0.7))
                        IconButton(symbol: "xmark", size: 10, side: 24, help: "Reset to default zoom") {
                            withAnimation(Motion.snappy) { siteZoom.remove(site) }
                        }
                    }
                }
                SettingsRow(title: "Never use font sizes smaller than") {
                    TuffMenu(selection: $settings.advanced.minimumFontSize, options: Self.fontOptions) { $0 == 0 ? "No minimum" : "\(Int($0)) pt" }
                }
            }
        }
    }
}

/// Settings → Websites → Speech to text: which microphone speech recognition listens with
/// (`PageSpeech`), as an order. The first one connected is used; System input follows the Mac.
private struct SpeechMicrophonesGroup: View {
    @Environment(AppSettings.self) private var settings
    private var microphones = MicrophoneList.shared

    var body: some View {
        let connected = microphones.connected
        let list = Microphones.displayOrder(saved: settings.privacy.speechMicrophones, connected: connected)
        let used = list.first { entry in entry.isSystem || connected.contains { $0.uid == entry.id } }
        SettingsGroup(
            title: "Speech to text",
            footer: "When a site or extension turns what you say into text, Tuff listens with the first microphone here that’s connected. "
                + "Put your Mac’s microphone above System input to keep AirPods playing normally instead of switching to call mode."
        ) {
            ForEach(Array(list.enumerated()), id: \.element.id) { index, microphone in
                let device = connected.first { $0.uid == microphone.id }
                SettingsRow(
                    title: microphone.isSystem ? "System input" : (device?.name ?? microphone.name),
                    detail: detail(microphone, connected: device != nil, used: used == microphone),
                    symbol: microphone.isSystem ? "gearshape" : "mic"
                ) {
                    if !microphone.isSystem, device == nil {
                        IconButton(symbol: "xmark", size: 10, side: 24, help: "Forget this microphone") {
                            withAnimation(Motion.snappy) { save(list.filter { $0 != microphone }) }
                        }
                    }
                    IconButton(symbol: "chevron.up", size: 10, side: 24, help: "Use before the one above", disabled: index == 0) {
                        move(list, from: index, by: -1)
                    }
                    IconButton(symbol: "chevron.down", size: 10, side: 24, help: "Use after the one below", disabled: index == list.count - 1) {
                        move(list, from: index, by: 1)
                    }
                }
            }
        }
        .onAppear { microphones.refresh() }
    }

    private func detail(_ microphone: SpeechMicrophone, connected: Bool, used: Bool) -> String? {
        var parts: [String] = []
        if microphone.isSystem {
            parts.append("The Mac’s input" + (microphones.systemDefault.map { ", now \($0.name)" } ?? ""))
        } else if !connected {
            parts.append("Not connected")
        }
        if used { parts.append("In use") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func move(_ list: [SpeechMicrophone], from index: Int, by offset: Int) {
        let target = index + offset
        guard list.indices.contains(target) else { return }
        var reordered = list
        reordered.swapAt(index, target)
        withAnimation(Motion.snappy) { save(reordered) }
    }

    /// Keeps each microphone's current name, so one that's unplugged later still shows it.
    private func save(_ list: [SpeechMicrophone]) {
        settings.privacy.speechMicrophones = list.map { microphone in
            guard let device = microphones.connected.first(where: { $0.uid == microphone.id }) else { return microphone }
            return SpeechMicrophone(id: microphone.id, name: device.name)
        }
    }
}

// MARK: - Downloads

struct DownloadsPage: View {
    @Environment(AppSettings.self) private var settings
    @Environment(DownloadManager.self) private var downloads

    var body: some View {
        @Bindable var settings = settings
        let folder = settings.downloads.folder
        SettingsPage(title: "Downloads", subtitle: "Where files go and what happens next.") {
            SettingsGroup(title: "Location") {
                SettingsRow(title: "Save files to", detail: (folder.path as NSString).abbreviatingWithTildeInPath, symbol: "folder.fill") {
                    Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                        .buttonStyle(TuffButtonStyle())
                    Button("Change…", action: chooseFolder)
                        .buttonStyle(TuffButtonStyle())
                }
                SwitchRow(title: "Ask where to save each file", isOn: $settings.downloads.askWhereToSave)
            }

            SettingsGroup(title: "During and after") {
                SwitchRow(title: "Show the downloads list when a download starts", isOn: $settings.downloads.showPanelOnStart)
                SwitchRow(title: "Open safe files after downloading", detail: "PDFs, pictures, audio, video and text files.", isOn: $settings.downloads.openSafeFiles)
            }

            SettingsGroup(title: "This session") {
                // Settings belongs to the normal windows: Incognito downloads aren't counted here.
                let list = downloads.items(isPrivate: false)
                let finished = list.filter { $0.state != .running }.count
                SettingsRow(
                    title: "Downloads list",
                    detail: list.isEmpty ? "Nothing downloaded yet." : "\(downloads.activeCount(isPrivate: false)) in progress, \(finished) finished"
                ) {
                    Button("Clear Finished") { withAnimation(Motion.snappy) { downloads.clearFinished(isPrivate: false) } }
                        .buttonStyle(TuffButtonStyle())
                        .disabled(finished == 0)
                }
            }

            if !settings.downloads.folderPath.isEmpty {
                HStack {
                    Spacer()
                    Button("Use Downloads Folder") { settings.downloads.folderPath = "" }
                        .buttonStyle(TuffButtonStyle())
                }
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.downloads.folder
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.downloads.folderPath = url.path
    }
}

// MARK: - Advanced

struct AdvancedPage: View {
    @Environment(AppSettings.self) private var settings
    @State private var importFailed = false

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Advanced", subtitle: "For tinkerers.") {
            SettingsGroup(title: "Developer") {
                SwitchRow(title: "Web Inspector", detail: MenuShortcuts.keys(#selector(AppDelegate.showInspector(_:))).map { "\($0), or right-click › Inspect Element." } ?? "Right-click › Inspect Element.", isOn: $settings.advanced.webInspector)
            }

            ControlSettings()

            SettingsGroup(title: "User agent", footer: "Some sites change what they show depending on the browser they think you use. Safari is the best match for Tuff’s engine.") {
                SettingsRow(title: "Identify as") {
                    TuffSegmented(selection: $settings.advanced.userAgent, options: UserAgentMode.allCases) { $0.label }
                }
                if settings.advanced.userAgent == .custom {
                    SettingsRow(title: "Custom string") {
                        TuffTextField(placeholder: "Mozilla/5.0 …", text: $settings.advanced.customUserAgent, width: 280, monospaced: true)
                    }
                }
            }

            SettingsGroup(title: "Backup & reset", footer: importFailed ? "That file isn’t a Tuff settings export." : "Exports include appearance and every setting on these pages, but not tabs, history or extensions.") {
                SettingsRow(title: "Back up or move your settings") {
                    Button("Import…", action: importSettings).buttonStyle(TuffButtonStyle())
                    Button("Export…", action: exportSettings).buttonStyle(TuffButtonStyle())
                }
                SettingsRow(title: "Back up everything", detail: "Tabs, spaces, profiles, bookmarks, passwords, extensions and more, in one file.") {
                    SettingsLink(title: "Backup & Restore", tab: .backup)
                }
                SettingsRow(title: "Reset all settings", detail: "Spaces, tabs and extensions are kept.") {
                    ConfirmButton(title: "Reset…", confirmTitle: "Reset everything?") {
                        withAnimation(Motion.smooth) { settings.resetAll() }
                    }
                }
            }
        }
    }

    private func exportSettings() {
        guard let data = settings.exportData() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Tuff Settings.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        withAnimation(Motion.smooth) { importFailed = !settings.importData(data) }
    }
}

// MARK: - Shortcuts

struct ShortcutsPage: View {
    private struct MenuGroup: Identifiable {
        var menu: String
        var commands: [MenuShortcuts.Command]
        var id: String { menu }
    }

    @Environment(AppSettings.self) private var settings
    @Environment(\.accent) private var accent
    @State private var query = ""
    /// The command whose new shortcut is being typed.
    @State private var recording: String?
    /// Why the last key typed for `recording` can't be used.
    @State private var problem: String?
    @State private var monitor: Any?
    #if DEBUG
    /// Set by the `shortcuts record` debug command: the page opens recording this command.
    static var debugRecord: String?
    #endif

    /// The menu bar's commands, grouped as it groups them, that the search matches.
    private var groups: [MenuGroup] {
        _ = settings.shortcuts
        let words = query.lowercased().split(separator: " ").map(String.init)
        var groups: [MenuGroup] = []
        for command in MenuShortcuts.commands {
            if !words.isEmpty {
                let keys = MenuShortcuts.table.effective(command.id).map(\.text).joined(separator: " ").lowercased()
                let haystack = command.title.lowercased() + " " + command.menu.lowercased() + " " + keys
                guard words.allSatisfy({ haystack.contains($0) }) else { continue }
            }
            if let i = groups.firstIndex(where: { $0.menu == command.menu }) {
                groups[i].commands.append(command)
            } else {
                groups.append(MenuGroup(menu: command.menu, commands: [command]))
            }
        }
        return groups
    }

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Shortcuts & Gestures", subtitle: "Trackpad gestures, and the keyboard shortcut of every menu command.") {
            SettingsGroup(title: "Gestures") {
                SwitchRow(title: "Swipe between pages", detail: "Two-finger swipe on the page to go back and forward.", symbol: "hand.point.left", isOn: $settings.advanced.swipeNavigation)
                SwitchRow(title: "Force-click link previews", detail: "Force click a link on a Force Touch trackpad to preview it.", symbol: "hand.tap", isOn: $settings.advanced.linkPreviews)
                SettingsRow(title: "Switch spaces", detail: "Swipe sideways with two fingers on the sidebar.", symbol: "hand.draw")
                SettingsRow(
                    title: "Show the hidden sidebar",
                    detail: "Move the pointer to the window’s \(settings.tabs.sidebarSide == .right ? "right" : "left") edge.",
                    symbol: settings.tabs.sidebarSide.symbol
                ) {
                    SettingsLink(title: "Layout", tab: .layout, anchor: "Show at the edge")
                }
            }
            SettingsGroup(
                title: "Keyboard shortcuts",
                footer: "Click a shortcut to type a new one. New tab, the address bar, closing, reopening and switching tabs, and new windows, spaces and folders work even while a page has the keyboard; other shortcuts go to the page first, so web apps can use them."
            ) {
                HStack(spacing: 8) {
                    TuffTextField(placeholder: "Search commands or keys", text: $query, width: nil)
                    Button("Restore All") {
                        stopRecording()
                        withAnimation(Motion.quick) { settings.shortcuts.overrides = [:] }
                    }
                    .buttonStyle(TuffButtonStyle())
                    .disabled(settings.shortcuts.overrides.isEmpty)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .settingsAnchor("Change a keyboard shortcut")
            }
            ForEach(groups) { group in
                SettingsGroup(title: group.menu) {
                    ForEach(group.commands) { command in row(command) }
                }
            }
            if groups.isEmpty {
                Text("No commands match “\(query)”.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary.opacity(0.5))
                    .padding(.horizontal, 6)
            }
        }
        .onDisappear(perform: stopRecording)
        #if DEBUG
        .onAppear {
            if let id = Self.debugRecord, let command = MenuShortcuts.commands.first(where: { $0.id == id }) {
                Self.debugRecord = nil
                query = command.title
                startRecording(id)
            }
        }
        #endif
    }

    private func row(_ command: MenuShortcuts.Command) -> some View {
        let combos = MenuShortcuts.table.effective(command.id)
        let changed = MenuShortcuts.table.isChanged(command.id)
        let isRecording = recording == command.id
        return SettingsRow(
            title: command.title,
            detail: isRecording ? (problem ?? "Type the new shortcut. Esc cancels, ⌫ removes it.") : (command.customizable ? nil : "Set by macOS")
        ) {
            HStack(spacing: 6) {
                if isRecording {
                    Text("Type shortcut…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.7))
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(Capsule().fill(.primary.opacity(0.1)))
                        .overlay(Capsule().strokeBorder(accent.opacity(0.8), lineWidth: 1.5))
                    IconButton(symbol: "xmark", size: 10, weight: .bold, side: 24, help: "Cancel", action: stopRecording)
                } else {
                    Button {
                        if command.customizable { startRecording(command.id) }
                    } label: {
                        HStack(spacing: 8) {
                            if combos.isEmpty {
                                Text(command.customizable ? "Add Shortcut" : "None")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.primary.opacity(0.45))
                            }
                            ForEach(Array(combos.enumerated()), id: \.offset) { index, combo in
                                if index > 0 {
                                    Text("or").font(.system(size: 11)).foregroundStyle(.primary.opacity(0.4))
                                }
                                HStack(spacing: 3) { ForEach(Array(combo.caps.enumerated()), id: \.offset) { KeyCap(text: $0.element) } }
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SquishButtonStyle(scale: 0.97))
                    .disabled(!command.customizable)
                    .help(command.customizable ? "Change Shortcut" : "")
                    if command.customizable {
                        IconButton(symbol: "arrow.uturn.backward", size: 11, weight: .semibold, side: 24, help: "Restore Default", disabled: !changed) {
                            withAnimation(Motion.quick) { settings.shortcuts.overrides[command.id] = nil }
                        }
                        .opacity(changed ? 1 : 0)
                        IconButton(symbol: "xmark", size: 10, weight: .bold, side: 24, help: "Remove Shortcut", disabled: combos.isEmpty) {
                            assign(.none, to: command)
                        }
                        .opacity(combos.isEmpty ? 0 : 1)
                    }
                }
            }
        }
    }

    // MARK: Recording

    private func startRecording(_ id: String) {
        stopRecording()
        recording = id
        problem = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            typed(event)
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
        problem = nil
    }

    private func typed(_ event: NSEvent) {
        guard let id = recording, let command = MenuShortcuts.commands.first(where: { $0.id == id }) else { return stopRecording() }
        let flags = event.modifierFlags.intersection(KeyCombo.mask)
        if flags.isEmpty, event.keyCode == 53 { return stopRecording() } // Esc
        if flags.isEmpty, event.keyCode == 51 || event.keyCode == 117 { // ⌫ ⌦
            stopRecording()
            return assign(.none, to: command)
        }
        guard let combo = KeyCombo(event: event) else {
            problem = "That key can’t be part of a shortcut."
            return
        }
        if let use = combo.systemUse {
            problem = use
            return
        }
        if let other = MenuShortcuts.command(using: combo, except: id) {
            guard other.customizable else {
                problem = "\(combo.text) is \(other.title), which can’t be changed."
                return
            }
            stopRecording()
            var after = MenuShortcuts.table
            after.assign(combo, to: id)
            let left = after.effective(other.id).first?.text
            Task { @MainActor in
                let move = await PromptPresenter.present(Prompt(
                    host: .settings,
                    symbol: "keyboard",
                    title: "\(combo.text) is already “\(other.title)”",
                    message: "Use it for “\(command.title)” instead? “\(other.title)” "
                        + (left.map { "keeps \($0)." } ?? "will have no shortcut."),
                    confirmTitle: "Move Shortcut"
                ))
                if move { assign(combo, to: command) }
            }
            return
        }
        if let owner = MenuShortcuts.extensionCommand(using: combo) {
            problem = "\(combo.text) is used by the extension \(owner)."
            return
        }
        stopRecording()
        assign(combo, to: command)
    }

    private func assign(_ combo: KeyCombo, to command: MenuShortcuts.Command) {
        var table = MenuShortcuts.table
        table.assign(combo, to: command.id)
        withAnimation(Motion.quick) { settings.shortcuts.overrides = table.overrides }
    }
}

// MARK: - Extensions

struct ExtensionsPage: View {
    @Environment(ExtensionManager.self) private var extensions
    @Environment(AppSettings.self) private var settings
    @Environment(BrowserState.self) private var state
    @State private var manualInput = ""
    @State private var detailID: String?
    #if DEBUG
    /// Set by the `extdetail` debug command: the page opens on this extension.
    static var debugDetailID: String?
    #endif

    var body: some View {
        if let detailID {
            ExtensionDetailPage(id: detailID) { self.detailID = nil }
        } else {
            list
            #if DEBUG
                .onAppear {
                    if let id = Self.debugDetailID {
                        Self.debugDetailID = nil
                        detailID = id
                    }
                }
            #endif
        }
    }

    private var list: some View {
        SettingsPage(title: "Extensions", subtitle: "Chrome, Edge and Firefox extensions, running on WebKit.") {
            SettingsGroup(
                title: "Add extensions",
                footer: "Open an extension’s page in any of these stores and click “Add to Tuff” where the store’s own install button usually is. Chrome and Edge (Manifest V2 and V3) and Firefox extensions run on WebKit’s WebExtensions engine; a few Chrome-only APIs are unavailable."
            ) {
                HStack(spacing: 8) {
                    StoreTile(title: "Chrome Web Store", image: "Store-chrome") { open("https://chromewebstore.google.com/category/extensions") }
                    StoreTile(title: "Edge Add-ons", image: "Store-edge") { open("https://microsoftedge.microsoft.com/addons/category/Edge-Extensions") }
                    StoreTile(title: "Firefox Add-ons", image: "Store-firefox") { open("https://addons.mozilla.org/firefox/extensions/") }
                    StoreTile(title: "Load Unpacked…", symbol: "shippingbox.fill") { loadUnpacked() }
                }
                .padding(10)
                HStack(spacing: 8) {
                    TuffTextField(placeholder: "Store link or Chrome extension ID", text: $manualInput, width: nil, onSubmit: installManual)
                    Button("Add", action: installManual)
                        .buttonStyle(TuffButtonStyle(kind: .prominent))
                        .disabled(ExtensionManager.source(from: manualInput) == nil)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                if let status = extensions.status {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(status).font(.system(size: 12)).foregroundStyle(.primary.opacity(0.6))
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }

            SettingsGroup(title: "Updates") {
                SwitchRow(
                    title: "Update extensions automatically",
                    detail: "Every few hours, install new versions of extensions from the Chrome Web Store, Edge Add-ons and Firefox Add-ons. When this is off, use “Check for Update” in an extension’s menu.",
                    isOn: Bindable(settings).general.autoUpdateExtensions
                )
            }

            SettingsGroup(title: "Installed") {
                if extensions.records.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.25))
                        Text("No extensions yet")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.45))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
                }
                ForEach(extensions.records) { record in
                    ExtensionRow(record: record) { detailID = record.id }
                }
            }
        }
    }

    private func open(_ string: String) {
        guard let url = URL(string: string) else { return }
        state.newTab(url: url)
        state.window?.makeKeyAndOrderFront(nil)
    }

    private func installManual() {
        guard let source = ExtensionManager.source(from: manualInput) else { return }
        manualInput = ""
        extensions.install(source)
    }

    private func loadUnpacked() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.folder, .zip, UTType(filenameExtension: "crx"), UTType(filenameExtension: "xpi")].compactMap { $0 }
        panel.message = "Choose an unpacked extension folder, or a .crx / .xpi / .zip package."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        extensions.install(isDirectory.boolValue ? .folder(url) : .archive(url))
    }
}

private struct StoreTile: View {
    let title: String
    var symbol: String?
    /// A one-colour logo from the asset catalog, drawn in the tile's text colour.
    var image: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Group {
                    if let image {
                        Image(image).resizable().scaledToFit().frame(width: 19, height: 19)
                    } else if let symbol {
                        Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                    }
                }
                .frame(height: 21)
                .foregroundStyle(.primary.opacity(0.75))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 68)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.primary.opacity(hovering ? 0.12 : 0.07)))
            .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle(scale: 0.97))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
    }
}

struct ExtensionRow: View {
    @Environment(ExtensionManager.self) private var extensions
    let record: ExtensionRecord
    let showDetails: () -> Void

    var body: some View {
        // Loading / unloading as spaces change bumps `revision`; the subtitle depends on it.
        let _ = extensions.revision
        HStack(spacing: 12) {
            Group {
                if let icon = extensions.icon(for: record) {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: "puzzlepiece.extension.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.primary.opacity(0.5))
                }
            }
            .frame(width: 28, height: 28)
            .opacity(record.enabled ? 1 : 0.45)

            VStack(alignment: .leading, spacing: 2) {
                Text(record.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary.opacity(record.enabled ? 0.92 : 0.55))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(record.lastError == nil ? AnyShapeStyle(.primary.opacity(0.48)) : AnyShapeStyle(Color.red))
                    .lineLimit(2)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: showDetails)
            Spacer(minLength: 8)

            Menu {
                ExtensionLinkMenuItems(id: record.id)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: extensions.linkSummary(record) == nil ? "square.stack.3d.up" : "link")
                        .font(.system(size: 10, weight: .semibold))
                    Text(extensions.linkSummary(record) ?? "All Spaces")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: 130)
                        .fixedSize()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.45))
                }
                .foregroundStyle(.primary.opacity(0.85))
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.primary.opacity(0.08)))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Where this extension runs")

            Menu {
                Button("Details…", action: showDetails)
                if extensions.hasOptions(id: record.id) {
                    Button("Options…") { extensions.openOptions(id: record.id) }
                }
                if record.enabled { Button("Reload") { extensions.reload(id: record.id) } }
                if record.source != .unpacked, record.storeID != nil {
                    Button("Check for Update") { extensions.updateFromStore(id: record.id) }
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([extensions.directory(for: record)])
                }
                Divider()
                Button("Remove", role: .destructive) { extensions.uninstall(id: record.id) }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.primary.opacity(0.6))
                    .frame(width: 26, height: 24)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.primary.opacity(0.08)))
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            TuffSwitch(isOn: Binding(
                get: { record.enabled },
                set: { extensions.setEnabled($0, id: record.id) }
            ))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var subtitle: String {
        if let error = record.lastError { return error }
        let source: String
        switch record.source {
        case .chrome: source = "Chrome Web Store"
        case .edge: source = "Edge Add-ons"
        case .firefox: source = "Firefox Add-ons"
        case .unpacked: source = "Unpacked"
        }
        var text = record.version.isEmpty ? source : "Version \(record.shownVersion) · \(source)"
        if record.enabled, extensions.linkSummary(record) != nil, extensions.contexts[record.id] == nil {
            text += " · Off in this space"
        }
        return text
    }
}

// MARK: - About

struct AboutPage: View {
    static var versionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "Tuff \(short) (\(build))"
    }

    @State private var appeared = false

    var body: some View {
        // Scrolls only when the crash reports don't leave room for it all.
        GeometryReader { geo in
            ScrollView {
                content
                    .frame(minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear { withAnimation(.spring(response: 0.5, dampingFraction: 0.7)) { appeared = true } }
    }

    private var content: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 112, height: 112)
                .shadow(color: .black.opacity(0.3), radius: 18, y: 8)
                .scaleEffect(appeared ? 1 : 0.88)
                .padding(.bottom, 18)
            Text("Tuff")
                .font(.system(size: 30, weight: .bold, design: .rounded))
            Text(Self.versionString.replacingOccurrences(of: "Tuff ", with: "Version "))
                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary.opacity(0.5))
                .padding(.top, 4)
            Text("A light, glassy browser built on WebKit.")
                .font(.system(size: 13.5))
                .foregroundStyle(.primary.opacity(0.65))
                .padding(.top, 14)
            UpdatesGroup()
                .frame(maxWidth: 440)
                .padding(.top, 30)
            CrashReportsGroup()
                .frame(maxWidth: 440)
                .padding(.top, 18)
            Spacer()
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
    }
}

/// Checking for updates, and which releases to take. Flint does the work and shows its own window
/// when there is something to install.
private struct UpdatesGroup: View {
    @ObservedObject private var updater = Updater.app

    var body: some View {
        SettingsGroup {
            SettingsRow(title: "Software update", detail: status) {
                Button("Check Now") { updater.checkForUpdates() }
                    .buttonStyle(TuffButtonStyle())
                    .disabled(busy)
            }
            SettingsRow(title: "Channel", detail: "Nightly builds have the newest changes, and the newest bugs.") {
                TuffSegmented(selection: $updater.channel, options: updater.channels) { $0.title }
            }
            SwitchRow(title: "Check automatically", detail: "Once a day.", isOn: $updater.automaticallyChecksForUpdates)
        }
    }

    private var busy: Bool {
        switch updater.phase {
        case .checking, .downloading, .installing: true
        default: false
        }
    }

    private var status: String {
        switch updater.phase {
        case .checking: return "Checking…"
        case .upToDate: return "Tuff is up to date."
        case .available(let release): return "Version \(release.version) is available."
        case .downloading(let release, _, _): return "Downloading version \(release.version)…"
        case .ready(let release): return "Version \(release.version) will install when Tuff restarts."
        case .installing(let release): return "Installing version \(release.version)…"
        case .failed(let title, _): return title
        case .idle:
            guard let date = updater.lastCheckDate else { return "Not checked yet." }
            return "Last checked " + date.formatted(.relative(presentation: .named)) + "."
        }
    }
}
