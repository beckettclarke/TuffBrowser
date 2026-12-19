import SwiftUI
import UniformTypeIdentifiers

// MARK: - Mods

/// Which mod's own section is open inside Settings → Mods.
enum ModSection: String, CaseIterable, Identifiable {
    case bangs
    case trackingParams
    case cookieBanners
    case mediaPlayer
    case siteMods
    case linkRouting

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bangs: "DuckDuckGo Bangs"
        case .trackingParams: "Strip Tracking Parameters"
        case .cookieBanners: "Hide Cookie Banners"
        case .mediaPlayer: "Media Player"
        case .siteMods: "Per-Site Mods & Zapped Elements"
        case .linkRouting: "Link Routing"
        }
    }

    var listTitle: String {
        switch self {
        case .siteMods: "Per-Site Mods"
        default: title
        }
    }

    var summary: String {
        switch self {
        case .bangs: "Type !yt, !w, !gh… before or after a search to search that site directly."
        case .trackingParams: "Clean tracking query parameters from links as you open or copy them."
        case .cookieBanners: "Hide cookie-consent pop-ups using uBO’s cookie notices filter list."
        case .mediaPlayer: "A card in the sidebar with the song, the artist and the cover."
        case .siteMods: "Inject custom CSS or JavaScript on specific sites, or zap page elements."
        case .linkRouting: "Route links from other apps or matching hosts into a specific space."
        }
    }
}

/// Optional extras that change how Tuff behaves. Lists every mod; clicking one opens its own section.
struct ModsPage: View {
    @Environment(AppSettings.self) private var settings
    @Environment(SettingsRouter.self) private var router: SettingsRouter?
    private let siteMods = SiteMods.shared
    private let linkRouter = LinkRouter.shared

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Mods", subtitle: "Small extras that change how Tuff works. Click a mod to configure it.") {
            SettingsGroup {
                ModListRow(mod: .bangs, isOn: $settings.mods.bangs) { router?.mod = .bangs }
                ModListRow(mod: .trackingParams, isOn: $settings.mods.stripTrackingParams) { router?.mod = .trackingParams }
                ModListRow(mod: .cookieBanners, isOn: $settings.mods.hideCookieBanners) { router?.mod = .cookieBanners }
                ModListRow(mod: .mediaPlayer, isOn: $settings.mods.mediaPlayer) { router?.mod = .mediaPlayer }
                ModListRow(
                    mod: .siteMods,
                    badge: siteMods.mods.isEmpty ? nil : "\(siteMods.mods.count) \(siteMods.mods.count == 1 ? "site" : "sites")"
                ) { router?.mod = .siteMods }
                ModListRow(
                    mod: .linkRouting,
                    badge: linkRouter.rules.isEmpty ? nil : "\(linkRouter.rules.count) \(linkRouter.rules.count == 1 ? "rule" : "rules")"
                ) { router?.mod = .linkRouting }
            }
        }
        .onAppear { if settings.mods.bangs { BangStore.shared.prepare() } }
        .onChange(of: settings.mods.bangs) { _, on in if on { BangStore.shared.prepare() } }
    }
}

/// One row in the Mods list: icon tile, title and summary, optional switch or count badge, and a chevron.
private struct ModListRow: View {
    let mod: ModSection
    var isOn: Binding<Bool>?
    var badge: String?
    let open: () -> Void
    @State private var hovering = false

    private var isActive: Bool { isOn?.wrappedValue ?? true }

    var body: some View {
        HStack(spacing: 12) {
            ModIconTile(mod: mod, active: isActive)
            VStack(alignment: .leading, spacing: 2) {
                Text(mod.listTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.92))
                Text(mod.summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.48))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if let isOn {
                TuffSwitch(isOn: isOn)
            } else if let badge {
                Text(badge)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.48))
                    .padding(.horizontal, 8)
                    .frame(height: 20)
                    .background(Capsule().fill(.primary.opacity(0.07)))
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.primary.opacity(hovering ? 0.6 : 0.35))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .settingsAnchor(mod.listTitle)
        .background(Rectangle().fill(.primary.opacity(hovering ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .animation(Motion.snappy, value: isActive)
    }
}

private struct ModIconTile: View {
    let mod: ModSection
    let active: Bool
    @Environment(\.accent) private var accent

    var body: some View {
        Group {
            switch mod {
            case .bangs:
                Text("!")
                    .font(.system(size: 18, weight: .heavy, design: .rounded))
            case .trackingParams:
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .semibold))
            case .cookieBanners:
                Image(systemName: "hand.raised.slash")
                    .font(.system(size: 16, weight: .semibold))
            case .mediaPlayer:
                Image(systemName: "music.note")
                    .font(.system(size: 16, weight: .semibold))
            case .siteMods:
                Image(systemName: "paintbrush.pointed")
                    .font(.system(size: 15, weight: .semibold))
            case .linkRouting:
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 15, weight: .semibold))
            }
        }
        .foregroundStyle(accent)
        .frame(width: 34, height: 34)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(accent.opacity(active ? 0.22 : 0.1)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(accent.opacity(active ? 0.45 : 0.15), lineWidth: 0.75))
        .saturation(active ? 1 : 0)
    }
}

// MARK: - Mod detail page

struct ModDetailPage: View {
    let mod: ModSection
    @Environment(AppSettings.self) private var settings
    @Environment(SettingsRouter.self) private var router: SettingsRouter?

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(
            title: mod.title,
            subtitle: mod.summary,
            back: SettingsBack(title: "Mods") { router?.mod = nil }
        ) {
            switch mod {
            case .bangs:
                BangsModDetail(isOn: $settings.mods.bangs)
            case .trackingParams:
                TrackingParamsModDetail(isOn: $settings.mods.stripTrackingParams)
            case .cookieBanners:
                CookieBannersModDetail(isOn: $settings.mods.hideCookieBanners, blockAds: settings.privacy.blockAds)
            case .mediaPlayer:
                MediaPlayerModDetail(mods: $settings.mods)
            case .siteMods:
                SiteModsDetail()
            case .linkRouting:
                LinkRoutingDetail()
            }
        }
    }
}

// MARK: Bangs

private struct BangsModDetail: View {
    @Binding var isOn: Bool
    @State private var lookup = ""
    private let store = BangStore.shared

    private static let examples = ["g", "yt", "w", "gh", "r", "a"]

    var body: some View {
        SettingsGroup(
            footer: "Bangs go straight to the site, without a stop at DuckDuckGo. Tuff downloads DuckDuckGo’s list of bangs once a week. Press ⌫ at the start of the bar to take a bang back out."
        ) {
            SwitchRow(title: "Enabled", isOn: $isOn)
        }

        SettingsGroup(title: "Bangs") {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Try it")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.92))
                    Text("Type one of these in the command bar, then a space.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.48))
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .leading), count: 3), alignment: .leading, spacing: 8) {
                    ForEach(Self.examples, id: \.self) { trigger in
                        if let bang = store.bang(for: trigger) {
                            HStack(spacing: 6) {
                                KeyCap(text: "!" + trigger)
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.primary.opacity(0.35))
                                BangChip(bang: bang, compact: true, animated: false)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            SettingsRow(title: "Look up a bang", detail: lookupDetail) {
                TuffTextField(placeholder: "!imdb", text: $lookup, width: 150, monospaced: true)
            }

            SettingsRow(title: "Bang list", detail: listDetail) {
                Button(store.isUpdating ? "Updating…" : "Update Now") { store.update() }
                    .buttonStyle(TuffButtonStyle())
                    .disabled(store.isUpdating)
            }
        }
        .disabled(!isOn)
        .opacity(isOn ? 1 : 0.55)
        .animation(Motion.snappy, value: isOn)
        .onAppear { store.prepare() }

        SettingsGroup(title: "Custom bangs") {
            SettingsRow(title: "Your bangs", detail: store.customBangs.isEmpty ? "Define your own !bangs or override built-in ones." : "\(store.customBangs.count) custom \(store.customBangs.count == 1 ? "bang" : "bangs").") {
                Button("Add Bang…") { addOrEditBang(nil) }
                    .buttonStyle(TuffButtonStyle())
            }

            ForEach(store.customBangs, id: \.trigger) { bang in
                SettingsRow(title: "!\(bang.trigger) · \(bang.name)", detail: bang.template) {
                    HStack(spacing: 6) {
                        Button("Edit") { addOrEditBang(bang) }
                            .buttonStyle(TuffButtonStyle())
                        Button("Remove") { store.removeCustomBang(trigger: bang.trigger) }
                            .buttonStyle(TuffButtonStyle(kind: .destructive))
                    }
                }
            }
        }
        .disabled(!isOn)
        .opacity(isOn ? 1 : 0.55)
        .animation(Motion.snappy, value: isOn)
    }

    private func addOrEditBang(_ existing: Bang?) {
        Task { @MainActor in
            let prompt = Prompt(
                host: .settings,
                symbol: "exclamationmark.magnifyingglass",
                title: existing == nil ? "Add Custom Bang" : "Edit !\(existing!.trigger)",
                message: "Use %s or {{{s}}} where the search query goes.",
                confirmTitle: existing == nil ? "Add" : "Save",
                fields: [
                    Prompt.Field(placeholder: "Trigger (e.g. jira)", text: existing?.trigger ?? ""),
                    Prompt.Field(placeholder: "Name (e.g. Jira)", text: existing?.name ?? ""),
                    Prompt.Field(placeholder: "Search URL (e.g. https://jira.example.com/search?q=%s)", text: existing?.template ?? ""),
                ]
            )
            let result = await PromptPresenter.ask(prompt)
            guard result.confirmed, result.fields.count >= 3 else { return }
            _ = store.saveCustomBang(
                trigger: result.fields[0],
                name: result.fields[1],
                template: result.fields[2],
                replacing: existing?.trigger
            )
        }
    }

    private var lookupDetail: String {
        let trigger = lookup.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "!"))
        guard !trigger.isEmpty else { return "See where a bang goes." }
        guard let bang = store.bang(for: trigger) else { return "No bang called !\(trigger)." }
        return "!\(bang.trigger) searches \(bang.name) (\(bang.domain))."
    }

    private var listDetail: String {
        if let error = store.lastError { return "Couldn’t update: \(error)" }
        let count = store.count.formatted()
        guard let updated = store.updated else {
            return store.isUpdating ? "Downloading DuckDuckGo’s list…" : "\(count) built in. DuckDuckGo’s full list hasn’t been downloaded yet."
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "\(count) bangs from DuckDuckGo, updated \(formatter.localizedString(for: updated, relativeTo: Date()))."
    }
}

// MARK: Strip tracking parameters

private struct TrackingParamsModDetail: View {
    @Binding var isOn: Bool

    var body: some View {
        SettingsGroup(
            footer: "Removes utm_*, fbclid, gclid, msclkid, igshid, and similar tracking parameters from clicked links. You can also use Edit → Copy Clean Link or right-click any link."
        ) {
            SwitchRow(title: "Enabled", isOn: $isOn)
        }
    }
}

// MARK: Cookie banners

private struct CookieBannersModDetail: View {
    @Binding var isOn: Bool
    let blockAds: Bool

    var body: some View {
        SettingsGroup(
            footer: isOn
                ? "Adds uBlock Origin’s Cookie Notices list to Tuff’s built-in blocker (routed through generic hiding). Turning this on adds extra selectors to pages."
                : "Off by default to keep every page as fast as possible. Requires the built-in ad blocker to be enabled."
        ) {
            SwitchRow(title: "Enabled", isOn: $isOn)
            if !blockAds {
                SettingsRow(
                    title: "Ad blocker is off",
                    detail: "Turn on “Block ads and trackers” in Privacy & Security for this mod to run.",
                    symbol: "hand.raised.fill"
                ) {
                    SettingsLink(title: "Privacy", tab: .privacy, anchor: "Block ads and trackers")
                }
            }
        }
        .animation(Motion.snappy, value: isOn)
    }
}

// MARK: Media player

private struct MediaPlayerModDetail: View {
    @Binding var mods: ModSettings

    var body: some View {
        SettingsGroup(
            footer: "Shows what’s playing in another tab at the bottom of the sidebar. Hover it for play / pause, previous / next and mute; click it to go to the tab."
        ) {
            SwitchRow(title: "Enabled", isOn: $mods.mediaPlayer)
        }

        SettingsGroup(title: "Options") {
            SwitchRow(
                title: "Show music on its own tab",
                detail: "Keep the card while you’re on Spotify or another music site. Never for a video you’re watching.",
                isOn: $mods.mediaPlayerOnItsTab
            )
            SwitchRow(title: "Album colours", detail: "Colour the card with a soft blend of the cover’s main colours.", isOn: $mods.mediaPlayerTint)
            SwitchRow(
                title: "Glass",
                detail: "Float the card over your tabs as frosted glass, so they show through it as you scroll.",
                isOn: $mods.mediaPlayerGlass
            )
            SwitchRow(title: "Visualizer", detail: "Three bars that bounce while it plays.", isOn: $mods.mediaPlayerVisualizer)
            SwitchRow(title: "Progress line", detail: "How far through the song it is, along the bottom.", isOn: $mods.mediaPlayerProgress)
        }
        .disabled(!mods.mediaPlayer)
        .opacity(mods.mediaPlayer ? 1 : 0.55)
        .animation(Motion.snappy, value: mods.mediaPlayer)
    }
}

// MARK: Per-site CSS / JS & Element Zapper

private struct SiteModsDetail: View {
    private let store = SiteMods.shared

    var body: some View {
        SettingsGroup(
            footer: "Inject custom CSS or JavaScript only on the sites you choose — other pages pay nothing. Use “Zap Element” in the page menu to click and permanently hide any element."
        ) {
            SettingsRow(
                title: "Site mods",
                detail: store.mods.isEmpty ? "No site mods yet." : "\(store.mods.count) \(store.mods.count == 1 ? "site" : "sites") customized."
            ) {
                Button("Add Site Mod…") { editMod(nil) }
                    .buttonStyle(TuffButtonStyle())
            }

            ForEach(store.mods) { mod in
                let detail = summary(for: mod)
                SettingsRow(title: mod.host, detail: detail) {
                    HStack(spacing: 6) {
                        Button(mod.enabled ? "Pause" : "Enable") { store.toggle(id: mod.id) }
                            .buttonStyle(TuffButtonStyle())
                        Button("Edit") { editMod(mod) }
                            .buttonStyle(TuffButtonStyle())
                        if !mod.zappedSelectors.isEmpty {
                            Button("Unzap") { store.clearZapped(for: mod.id) }
                                .buttonStyle(TuffButtonStyle())
                        }
                        Button("Remove") { store.remove(id: mod.id) }
                            .buttonStyle(TuffButtonStyle(kind: .destructive))
                    }
                }
            }
        }
    }

    private func summary(for mod: SiteMod) -> String {
        var parts: [String] = []
        if !mod.zappedSelectors.isEmpty {
            parts.append("\(mod.zappedSelectors.count) zapped")
        }
        if !mod.css.trimmed.isEmpty { parts.append("CSS") }
        if !mod.js.trimmed.isEmpty { parts.append("JS") }
        let base = parts.isEmpty ? "Empty" : parts.joined(separator: " · ")
        return mod.enabled ? base : "Paused · \(base)"
    }

    private func editMod(_ existing: SiteMod?) {
        Task { @MainActor in
            let prompt = Prompt(
                host: .settings,
                symbol: "paintbrush.pointed",
                title: existing == nil ? "Add Site Mod" : "Edit Mod for \(existing!.host)",
                message: "CSS and JS run only on matching sites in Tuff’s isolated world.",
                confirmTitle: existing == nil ? "Add" : "Save",
                fields: [
                    Prompt.Field(placeholder: "Site (e.g. news.ycombinator.com)", text: existing?.host ?? ""),
                    Prompt.Field(placeholder: "Custom CSS (optional)", text: existing?.css ?? ""),
                    Prompt.Field(placeholder: "Custom JS (optional)", text: existing?.js ?? ""),
                ]
            )
            let result = await PromptPresenter.ask(prompt)
            guard result.confirmed, result.fields.count >= 3 else { return }
            store.upsert(host: result.fields[0], css: result.fields[1], js: result.fields[2], enabled: existing?.enabled ?? true)
        }
    }
}

// MARK: Link routing

private struct LinkRoutingDetail: View {
    @Environment(SettingsRouter.self) private var settingsRouter: SettingsRouter?
    private let router = LinkRouter.shared

    @State private var apps: [RoutableApp] = []
    @State private var newApp = ""
    @State private var newHost = ""
    @State private var newSpaceID: UUID?
    @State private var editingID: UUID?

    @State private var testApp = ""
    @State private var testURL = ""

    private var allSpaces: [Space] {
        var seen = Set<UUID>()
        let windows = BrowserState.normalWindows.isEmpty ? [BrowserState.shared] : BrowserState.normalWindows
        return windows.flatMap(\.spaces).filter { seen.insert($0.id).inserted }
    }

    private var preferredWindow: BrowserState {
        settingsRouter?.preferredWindow ?? BrowserState.shared
    }

    private var effectiveNewSpaceID: UUID? {
        let spaces = allSpaces
        if let newSpaceID, spaces.contains(where: { $0.id == newSpaceID }) { return newSpaceID }
        return spaces.first(where: { $0.id == preferredWindow.currentSpace.id })?.id ?? spaces.first?.id
    }

    private var canAdd: Bool {
        (!newApp.trimmed.isEmpty || !newHost.trimmed.isEmpty) && effectiveNewSpaceID != nil
    }

    var body: some View {
        SettingsGroup(
            title: "New rule",
            footer: "Match by app, by website, or both. Domains like figma.com match subdomains too; add a path like github.com/org/* to narrow further."
        ) {
            SettingsRow(title: "From app", detail: "Which app the link is opened from.") {
                AppPickerMenu(selection: $newApp, apps: apps, onPickedExternalApp: registerApp)
            }
            SettingsRow(title: "Link matches", detail: "Host or path — leave blank for any link.") {
                TuffTextField(placeholder: "figma.com or github.com/org/*", text: $newHost, width: 250, monospaced: true, onSubmit: addRule)
            }
            SettingsRow(title: "Open in space") {
                HStack(spacing: 8) {
                    SpacePickerMenu(
                        selection: Binding(
                            get: { effectiveNewSpaceID },
                            set: { newSpaceID = $0 }
                        ),
                        spaces: allSpaces
                    )
                    Button("Add Rule", action: addRule)
                        .buttonStyle(TuffButtonStyle(kind: .prominent))
                        .disabled(!canAdd)
                }
            }
        }
        .onAppear {
            if newSpaceID == nil { newSpaceID = preferredWindow.currentSpace.id }
        }
        .task {
            if apps.isEmpty {
                apps = await Task.detached(priority: .userInitiated) { LinkRouter.discoverApps() }.value
            }
        }

        SettingsGroup(
            title: "Rules",
            footer: router.rules.isEmpty ? nil : "Checked from top to bottom — the first matching enabled rule wins. Click a rule to edit it."
        ) {
            if router.rules.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.28))
                    Text("No routing rules yet")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.55))
                    Text("Add a rule above to send links from apps like Slack or Mail, or sites like figma.com, straight to a space.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.4))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
                .padding(.horizontal, 16)
            } else {
                ForEach(Array(router.rules.enumerated()), id: \.element.id) { index, rule in
                    LinkRuleRow(
                        rule: rule,
                        index: index,
                        count: router.rules.count,
                        spaces: allSpaces,
                        apps: apps,
                        isEditing: editingID == rule.id,
                        onToggleEdit: {
                            withAnimation(Motion.snappy) {
                                editingID = editingID == rule.id ? nil : rule.id
                            }
                        },
                        onToggleEnabled: {
                            withAnimation(Motion.snappy) { router.toggle(id: rule.id) }
                        },
                        onMoveUp: {
                            withAnimation(Motion.snappy) { router.move(from: index, to: index - 1) }
                        },
                        onMoveDown: {
                            withAnimation(Motion.snappy) { router.move(from: index, to: index + 1) }
                        },
                        onSave: { updated in
                            withAnimation(Motion.snappy) {
                                router.update(updated)
                                editingID = nil
                            }
                        },
                        onDelete: {
                            withAnimation(Motion.snappy) {
                                if editingID == rule.id { editingID = nil }
                                router.remove(id: rule.id)
                            }
                        },
                        onPickedExternalApp: registerApp
                    )
                }
            }
        }

        if !router.rules.isEmpty {
            SettingsGroup(title: "Test a link") {
                HStack(spacing: 8) {
                    AppPickerMenu(selection: $testApp, apps: apps, allowCustom: false, onPickedExternalApp: registerApp)
                    TuffTextField(placeholder: "https://figma.com/file/123", text: $testURL, width: nil, monospaced: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if let testOutcome = evaluateTest() {
                    HStack(spacing: 8) {
                        if let matched = testOutcome.rule {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.green)
                            Text("Matches rule #\(testOutcome.ruleIndex + 1)")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.75))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.primary.opacity(0.35))
                            SpacePill(space: allSpaces.first { $0.id == matched.spaceID })
                        } else {
                            Image(systemName: "minus.circle")
                                .font(.system(size: 13))
                                .foregroundStyle(.primary.opacity(0.4))
                            Text("No rule matches — opens in your current space.")
                                .font(.system(size: 12))
                                .foregroundStyle(.primary.opacity(0.5))
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                }
            }
        }
    }

    private func addRule() {
        guard canAdd, let spaceID = effectiveNewSpaceID else { return }
        withAnimation(Motion.snappy) {
            router.add(LinkRouteRule(sourceApp: newApp, hostPattern: newHost, spaceID: spaceID))
            newApp = ""
            newHost = ""
        }
    }

    private func registerApp(_ app: RoutableApp) {
        if !apps.contains(where: { $0.id == app.id }) {
            apps.append(app)
            apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    private func evaluateTest() -> (rule: LinkRouteRule?, ruleIndex: Int)? {
        let rawURL = testURL.trimmed
        let rawApp = testApp.trimmed
        guard !rawURL.isEmpty || !rawApp.isEmpty else { return nil }
        let candidate = rawURL.isEmpty ? "https://example.com/" : (rawURL.contains("://") ? rawURL : "https://" + rawURL)
        guard let url = URL(string: candidate) else { return (nil, 0) }
        let matchedApp = apps.first { $0.name.caseInsensitiveCompare(rawApp) == .orderedSame || $0.bundleID.caseInsensitiveCompare(rawApp) == .orderedSame }
        let rule = router.matchingRule(
            for: url,
            sourceAppBundleID: matchedApp?.bundleID,
            sourceAppName: rawApp.isEmpty ? nil : rawApp
        )
        let idx = rule.flatMap { r in router.rules.firstIndex(where: { $0.id == r.id }) } ?? 0
        return (rule, idx)
    }
}

private struct LinkRuleRow: View {
    let rule: LinkRouteRule
    let index: Int
    let count: Int
    let spaces: [Space]
    let apps: [RoutableApp]
    let isEditing: Bool
    let onToggleEdit: () -> Void
    let onToggleEnabled: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSave: (LinkRouteRule) -> Void
    let onDelete: () -> Void
    let onPickedExternalApp: (RoutableApp) -> Void

    @State private var hovering = false
    @State private var draftApp = ""
    @State private var draftHost = ""
    @State private var draftSpaceID: UUID?

    private var destinationSpace: Space? {
        spaces.first { $0.id == rule.spaceID }
    }

    private var canSave: Bool {
        (!draftApp.trimmed.isEmpty || !draftHost.trimmed.isEmpty) && draftSpaceID != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                RuleSourceIcon(sourceApp: rule.sourceApp, apps: apps, enabled: rule.enabled)

                VStack(alignment: .leading, spacing: 4) {
                    conditionLine
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.primary.opacity(0.35))
                        SpacePill(space: destinationSpace)
                        if !rule.enabled {
                            Text("Paused")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.4))
                        }
                    }
                }
                .opacity(rule.enabled ? 1 : 0.55)

                Spacer(minLength: 8)

                if count > 1 {
                    HStack(spacing: 0) {
                        IconButton(symbol: "chevron.up", size: 10, side: 22, help: "Move Up", disabled: index == 0, action: onMoveUp)
                        IconButton(symbol: "chevron.down", size: 10, side: 22, help: "Move Down", disabled: index == count - 1, action: onMoveDown)
                    }
                }

                TuffSwitch(isOn: Binding(get: { rule.enabled }, set: { _ in onToggleEnabled() }))

                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.primary.opacity(hovering || isEditing ? 0.65 : 0.35))
                    .rotationEffect(.degrees(isEditing ? 180 : 0))
                    .frame(width: 14)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Rectangle().fill(.primary.opacity(hovering && !isEditing ? 0.05 : 0)))
            .contentShape(Rectangle())
            .onTapGesture {
                loadDraft()
                onToggleEdit()
            }
            .onHover { hovering = $0 }
            .animation(Motion.quick, value: hovering)

            if isEditing {
                VStack(spacing: 10) {
                    Rectangle().fill(.primary.opacity(0.07)).frame(height: 0.5)

                    HStack(spacing: 10) {
                        Text("From app")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.6))
                            .frame(width: 86, alignment: .leading)
                        AppPickerMenu(selection: $draftApp, apps: apps, onPickedExternalApp: onPickedExternalApp)
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 10) {
                        Text("Link matches")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.6))
                            .frame(width: 86, alignment: .leading)
                        TuffTextField(placeholder: "Any URL (e.g. figma.com)", text: $draftHost, width: nil, monospaced: true, onSubmit: commit)
                    }

                    HStack(spacing: 10) {
                        Text("Open in")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.6))
                            .frame(width: 86, alignment: .leading)
                        SpacePickerMenu(selection: $draftSpaceID, spaces: spaces)
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 8) {
                        Button("Delete", action: onDelete)
                            .buttonStyle(TuffButtonStyle(kind: .destructive))
                        Spacer()
                        Button("Cancel", action: onToggleEdit)
                            .buttonStyle(TuffButtonStyle())
                        Button("Save", action: commit)
                            .buttonStyle(TuffButtonStyle(kind: .prominent))
                            .disabled(!canSave)
                    }
                    .padding(.top, 2)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
                .background(.primary.opacity(0.025))
                .transition(.opacity)
            }
        }
        .onChange(of: isEditing) { _, editing in
            if editing { loadDraft() }
        }
    }

    @ViewBuilder
    private var conditionLine: some View {
        let app = rule.sourceApp.trimmed
        let host = rule.hostPattern.trimmed
        HStack(spacing: 6) {
            if !app.isEmpty {
                Text(app)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.92))
                    .lineLimit(1)
            }
            if !app.isEmpty && !host.isEmpty {
                Text("·")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.primary.opacity(0.35))
            }
            if !host.isEmpty {
                Text(host)
                    .font(.system(size: 12.5, weight: app.isEmpty ? .semibold : .medium, design: .monospaced))
                    .foregroundStyle(.primary.opacity(app.isEmpty ? 0.92 : 0.72))
                    .lineLimit(1)
            } else if !app.isEmpty {
                Text("any link")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.42))
            }
        }
    }

    private func loadDraft() {
        draftApp = rule.sourceApp
        draftHost = rule.hostPattern
        draftSpaceID = spaces.contains(where: { $0.id == rule.spaceID }) ? rule.spaceID : spaces.first?.id
    }

    private func commit() {
        guard canSave, let spaceID = draftSpaceID else { return }
        var updated = rule
        updated.sourceApp = draftApp
        updated.hostPattern = draftHost
        updated.spaceID = spaceID
        onSave(updated)
    }
}

private struct RuleSourceIcon: View {
    let sourceApp: String
    let apps: [RoutableApp]
    let enabled: Bool
    @Environment(\.accent) private var accent

    var body: some View {
        Group {
            if let icon = LinkRouter.appIcon(for: sourceApp, in: apps, side: 24) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: sourceApp.trimmed.isEmpty ? "globe" : "app.dashed")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accent)
            }
        }
        .frame(width: 32, height: 32)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.primary.opacity(0.07), lineWidth: 0.5))
        .saturation(enabled ? 1 : 0)
        .opacity(enabled ? 1 : 0.55)
    }
}

private struct AppPickerMenu: View {
    @Binding var selection: String
    let apps: [RoutableApp]
    var allowCustom = true
    let onPickedExternalApp: (RoutableApp) -> Void

    @State private var hovering = false
    @State private var customMode = false

    private var runningApps: [RoutableApp] { apps.filter(\.isRunning) }

    var body: some View {
        if customMode {
            HStack(spacing: 6) {
                TuffTextField(placeholder: "App name or bundle ID", text: $selection, width: 175)
                IconButton(symbol: "list.bullet", size: 11, side: 26, help: "Choose from installed apps") {
                    customMode = false
                }
            }
        } else {
            Menu {
                Button {
                    selection = ""
                } label: {
                    Label("Any app", systemImage: "app.dashed")
                }

                if !runningApps.isEmpty {
                    Divider()
                    Section("Running") {
                        ForEach(runningApps) { app in
                            Button {
                                selection = app.name
                            } label: {
                                Label {
                                    Text(app.name)
                                } icon: {
                                    Image(nsImage: app.menuIcon)
                                }
                            }
                        }
                    }
                }

                if !apps.isEmpty {
                    Divider()
                    Menu("Applications") {
                        ForEach(apps) { app in
                            Button {
                                selection = app.name
                            } label: {
                                Label {
                                    Text(app.name)
                                } icon: {
                                    Image(nsImage: app.menuIcon)
                                }
                            }
                        }
                    }
                }

                Divider()
                Button("Choose App…", action: browseForApp)
                if allowCustom {
                    Button("Type App Name…") { customMode = true }
                }
            } label: {
                HStack(spacing: 6) {
                    if let icon = LinkRouter.appIcon(for: selection, in: apps, side: 16) {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 16, height: 16)
                    } else {
                        Image(systemName: selection.trimmed.isEmpty ? "app.dashed" : "app.fill")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(selection.trimmed.isEmpty ? 0.45 : 0.75))
                            .frame(width: 16, height: 16)
                    }
                    Text(selection.trimmed.isEmpty ? "Any app" : selection.trimmed)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(selection.trimmed.isEmpty ? 0.65 : 0.9))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.45))
                }
                .padding(.leading, 8)
                .padding(.trailing, 8)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(hovering ? 0.13 : 0.08)))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .onHover { hovering = $0 }
            .animation(Motion.quick, value: hovering)
        }
    }

    private func browseForApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the app links are opened from."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let bundle = Bundle(url: url)
        let bundleID = bundle?.bundleIdentifier ?? ""
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        onPickedExternalApp(RoutableApp(name: name, bundleID: bundleID, path: url.path, isRunning: false))
        selection = name
    }
}

private struct SpacePickerMenu: View {
    @Binding var selection: UUID?
    let spaces: [Space]
    @State private var hovering = false

    private var selectedSpace: Space? {
        spaces.first { $0.id == selection }
    }

    var body: some View {
        Menu {
            ForEach(spaces) { space in
                Button {
                    selection = space.id
                } label: {
                    Label(space.name, systemImage: space.icon)
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let space = selectedSpace {
                    SpaceColorBadge(space: space, side: 16)
                    Text(space.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.9))
                        .lineLimit(1)
                } else {
                    Text(spaces.isEmpty ? "No spaces" : "Choose space")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.55))
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.primary.opacity(0.45))
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(hovering ? 0.13 : 0.08)))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(spaces.isEmpty)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
    }
}

private struct SpaceColorBadge: View {
    let space: Space
    var side: CGFloat = 15

    var body: some View {
        Image(systemName: space.icon)
            .font(.system(size: side * 0.56, weight: .semibold))
            .foregroundStyle(space.color.luminance > 0.55 ? Color.black.opacity(0.75) : .white)
            .frame(width: side, height: side)
            .background(RoundedRectangle(cornerRadius: side * 0.28, style: .continuous).fill(Color(nsColor: space.color)))
    }
}

private struct SpacePill: View {
    let space: Space?

    var body: some View {
        if let space {
            HStack(spacing: 5) {
                SpaceColorBadge(space: space, side: 14)
                Text(space.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.78))
                    .lineLimit(1)
            }
            .padding(.leading, 3)
            .padding(.trailing, 7)
            .frame(height: 20)
            .background(Capsule().fill(.primary.opacity(0.07)))
        } else {
            Text("Deleted space")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.red.opacity(0.85))
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Capsule().fill(Color.red.opacity(0.14)))
        }
    }
}
