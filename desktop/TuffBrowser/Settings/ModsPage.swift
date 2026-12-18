import SwiftUI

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
    private let router = LinkRouter.shared
    private let browser = BrowserState.shared

    var body: some View {
        SettingsGroup(
            footer: "Route external links from other apps (like Slack or Mail) or matching hosts (like *.figma.com) into a specific space automatically."
        ) {
            SettingsRow(
                title: "Routing rules",
                detail: router.rules.isEmpty ? "No rules yet. Add a rule for any space." : "\(router.rules.count) \(router.rules.count == 1 ? "rule" : "rules") active."
            ) {
                Menu("Add Rule…") {
                    ForEach(browser.spaces) { space in
                        Button {
                            addRule(for: space)
                        } label: {
                            Label("Open in \(space.name)", systemImage: space.icon)
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(browser.spaces.isEmpty)
            }

            ForEach(router.rules) { rule in
                let spaceName = browser.spaces.first(where: { $0.id == rule.spaceID })?.name ?? "Deleted Space"
                SettingsRow(title: "\(rule.summary) → \(spaceName)", detail: rule.enabled ? "Active" : "Paused") {
                    HStack(spacing: 6) {
                        Button(rule.enabled ? "Pause" : "Enable") { router.toggle(id: rule.id) }
                            .buttonStyle(TuffButtonStyle())
                        Button("Remove") { router.remove(id: rule.id) }
                            .buttonStyle(TuffButtonStyle(kind: .destructive))
                    }
                }
            }
        }
    }

    private func addRule(for space: Space) {
        Task { @MainActor in
            let prompt = Prompt(
                host: .settings,
                symbol: "arrow.triangle.branch",
                title: "Route links to \(space.name)",
                message: "Fill in a sending app, a host pattern, or both.",
                confirmTitle: "Add Rule",
                fields: [
                    Prompt.Field(placeholder: "Sending app (optional, e.g. Slack)", text: ""),
                    Prompt.Field(placeholder: "Host pattern (optional, e.g. *.figma.com)", text: ""),
                ]
            )
            let result = await PromptPresenter.ask(prompt)
            guard result.confirmed, result.fields.count >= 2 else { return }
            router.add(LinkRouteRule(sourceApp: result.fields[0].trimmed, hostPattern: result.fields[1].trimmed, spaceID: space.id))
        }
    }
}
