import SwiftUI

// MARK: - Mods

/// Optional extras that change how Tuff behaves. Each mod is a group: a header with its switch,
/// and its own options under it while it is on.
struct ModsPage: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        SettingsPage(title: "Mods", subtitle: "Small extras that change how Tuff works. Switch off any you don’t want.") {
            BangsMod(isOn: $settings.mods.bangs)
            TrackingParamsMod(isOn: $settings.mods.stripTrackingParams)
            CookieBannersMod(isOn: $settings.mods.hideCookieBanners)
            MediaPlayerMod(mods: $settings.mods)
            SiteModsSection()
            LinkRoutingSection()
        }
    }
}

/// The header row of a mod: an icon tile, what it does, and its switch.
private struct ModHeader<Icon: View>: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    @ViewBuilder var icon: Icon
    @Environment(\.accent) private var accent

    var body: some View {
        HStack(spacing: 12) {
            icon
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(accent.opacity(isOn ? 0.22 : 0.1)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(accent.opacity(isOn ? 0.45 : 0.15), lineWidth: 0.75))
                .saturation(isOn ? 1 : 0)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.92))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.48))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            TuffSwitch(isOn: $isOn)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .settingsAnchor(title)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(Motion.snappy) { isOn.toggle() } }
    }
}

// MARK: Bangs

private struct BangsMod: View {
    @Binding var isOn: Bool
    @Environment(\.accent) private var accent
    @State private var lookup = ""
    private let store = BangStore.shared

    private static let examples = ["g", "yt", "w", "gh", "r", "a"]

    var body: some View {
        SettingsGroup(
            footer: isOn
                ? "Bangs go straight to the site, without a stop at DuckDuckGo. Tuff downloads DuckDuckGo’s list of bangs once a week. Press ⌫ at the start of the bar to take a bang back out."
                : nil
        ) {
            ModHeader(
                title: "DuckDuckGo Bangs",
                detail: "Type !yt, !w, !gh… before or after a search to search that site directly.",
                isOn: $isOn
            ) {
                Text("!")
                    .font(.system(size: 18, weight: .heavy, design: .rounded))
                    .foregroundStyle(accent)
            }

            if isOn {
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
        }
        .animation(Motion.snappy, value: isOn)
        .onAppear { if isOn { store.prepare() } }
        .onChange(of: isOn) { _, on in if on { store.prepare() } }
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

private struct TrackingParamsMod: View {
    @Binding var isOn: Bool
    @Environment(\.accent) private var accent

    var body: some View {
        SettingsGroup(
            footer: isOn
                ? "Removes utm_*, fbclid, gclid, msclkid, igshid, and similar tracking parameters from clicked links. You can also use Edit → Copy Clean Link or right-click any link."
                : nil
        ) {
            ModHeader(
                title: "Strip Tracking Parameters",
                detail: "Clean tracking query parameters from links as you open or copy them.",
                isOn: $isOn
            ) {
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
            }
        }
        .animation(Motion.snappy, value: isOn)
    }
}

// MARK: Cookie banners

private struct CookieBannersMod: View {
    @Binding var isOn: Bool
    @Environment(\.accent) private var accent

    var body: some View {
        SettingsGroup(
            footer: isOn
                ? "Adds uBlock Origin’s Cookie Notices list to Tuff’s built-in blocker (routed through generic hiding). Turning this on adds extra selectors to pages."
                : "Off by default to keep every page as fast as possible. Requires the built-in ad blocker to be enabled."
        ) {
            ModHeader(
                title: "Hide Cookie Banners",
                detail: "Hide cookie-consent pop-ups using uBO’s cookie notices filter list.",
                isOn: $isOn
            ) {
                Image(systemName: "hand.raised.slash")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
            }
        }
        .animation(Motion.snappy, value: isOn)
    }
}

// MARK: Media player

private struct MediaPlayerMod: View {
    @Binding var mods: ModSettings
    @Environment(\.accent) private var accent

    var body: some View {
        SettingsGroup(
            footer: mods.mediaPlayer
                ? "Shows what’s playing in another tab at the bottom of the sidebar. Hover it for play / pause, previous / next and mute; click it to go to the tab."
                : nil
        ) {
            ModHeader(
                title: "Media Player",
                detail: "A card in the sidebar with the song, the artist and the cover.",
                isOn: $mods.mediaPlayer
            ) {
                Image(systemName: "music.note")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
            }

            if mods.mediaPlayer {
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
        }
        .animation(Motion.snappy, value: mods.mediaPlayer)
    }
}

// MARK: Per-site CSS / JS & Element Zapper

private struct SiteModsSection: View {
    private let store = SiteMods.shared

    var body: some View {
        SettingsGroup(
            title: "Per-Site Mods & Zapped Elements",
            footer: "Inject custom CSS or JavaScript only on the sites you choose — other pages pay nothing. Use “Zap Element” in the page menu to click and permanently hide any element."
        ) {
            SettingsRow(
                title: "Site mods",
                detail: store.mods.isEmpty ? "No site mods yet." : "\(store.mods.count) \(store.mods.count == 1 ? "site" : "sites") customized."
            ) {
                Button("Add Site Mod…") { editMod(nil) }
                    .buttonStyle(TuffButtonStyle())
            }
            .settingsAnchor("Per-Site Mods")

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

private struct LinkRoutingSection: View {
    @Environment(\.accent) private var accent
    private let router = LinkRouter.shared
    private let browser = BrowserState.shared

    var body: some View {
        SettingsGroup(
            title: "Link Routing",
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
            .settingsAnchor("Link Routing")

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
