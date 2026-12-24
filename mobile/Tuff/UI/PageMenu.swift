import SwiftUI

/// The page menu (^), from the left sketch in mobile/PLAN.md: getting around (`NavigationRow`), and
/// under that what to do with the page and how this site is shown (`PageMenuBody`). They're two views
/// because `BarPanelController`, which places and moves them, puts the row in the capsule that grows out
/// of the bar's + (the search panel's field is the same one).
struct PageMenuBody: View {
    @Environment(Browser.self) private var browser
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        if let tab = browser.selectedTab {
            // On its side a phone is only just tall enough.
            let short = verticalSizeClass == .compact
            VStack(spacing: short ? 10 : 16) {
                if !browser.settings.menuTiles.isEmpty { tiles(tab) }
                if browser.settings.menuShowsSiteOptions { options(tab) }
                ExtensionRow(tab: tab)
                let last = short ? AnyLayout(HStackLayout(spacing: 10)) : AnyLayout(VStackLayout(spacing: 16))
                last {
                    if tab.video.hasPlayed, tab.reader == nil {
                        wideButton(tab.video.isFloating ? "Leave Picture in Picture" : "Picture in Picture", symbol: tab.video.isFloating ? "pip.exit" : "pip.enter") {
                            browser.closePanel()
                            tab.togglePictureInPicture()
                        }
                    }
                    // Wide windows have these in the menu beside this one.
                    if browser.isWide { splitButtons } else if browser.settings.menuShowsShortcuts { shortcuts }
                }
            }
        }
    }

    /// Tuff's own pages, as icons alone.
    private var shortcuts: some View {
        HStack(spacing: 8) {
            shortcut("Passwords", symbol: "key") { browser.openSettings(to: .passwords) }
            shortcut("Downloads", symbol: "arrow.down.circle") { browser.openSettings(to: .downloads) }
            shortcut("Bookmarks", symbol: "bookmark") { browser.openSettings(to: .bookmarks(nil)) }
            shortcut("History", symbol: "clock") { browser.openSettings(to: .history) }
            shortcut("Archived Tabs", symbol: "archivebox") { browser.showsArchive = true }
            shortcut("Settings", symbol: "gearshape") { browser.openSettings() }
        }
    }

    private func shortcut(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            browser.closePanel()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .menuControl(in: controlShape)
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(title)
    }

    private var splitButtons: some View {
        HStack(spacing: 10) {
            if browser.shownSplit == nil {
                wideButton("Split View", symbol: "rectangle.split.2x1") { AppCommand.split.run(in: browser) }
            } else {
                wideButton("Swap Sides", symbol: "arrow.left.arrow.right") { browser.swapSplit() }
                wideButton("Leave Split View", symbol: "rectangle") {
                    browser.closePanel()
                    browser.leaveSplit()
                }
            }
        }
    }

    private func wideButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .menuControl(in: controlShape)
        }
        .buttonStyle(PressScale(scale: 0.97))
    }

    private func tiles(_ tab: WebTab) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(browser.settings.menuTiles) { tile($0, tab) }
        }
    }

    @ViewBuilder
    private func tile(_ action: PageAction, _ tab: WebTab) -> some View {
        switch action {
        case .pin: PinTile(tab: tab)
        case .share:
            if let url = tab.url {
                share(url, title: tab.displayTitle)
                    .buttonStyle(PressScale())
            }
        default:
            let enabled = action.isEnabled(in: browser)
            ActionTile(title: action == .translate && tab.translation != nil ? "Original" : action.title, symbol: action.symbol(in: browser),
                       on: action.isOn(in: browser)) {
                browser.closePanel()
                action.run(in: browser)
            }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.35)
        }
    }

    /// With other devices to send the page to, sharing is one choice of a few.
    @ViewBuilder
    private func share(_ url: URL, title: String) -> some View {
        let label = TileLabel(title: "Share", symbol: "square.and.arrow.up"), targets = Sync.sendTargets
        if targets.isEmpty {
            ShareLink(item: url) { label }
        } else {
            Menu {
                ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") }
                Section("Send to") {
                    ForEach(targets) { target in
                        Button(target.name, systemImage: target.symbol) {
                            Haptics.tap()
                            browser.closePanel()
                            Sync.send(url, title: title, to: target)
                        }
                    }
                }
            } label: { label }
        }
    }

    private func options(_ tab: WebTab) -> some View {
        Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                let desktop = tab.siteOptions.wantsDesktop(tab.url)
                OptionSwitch(title: "Desktop", symbol: "laptopcomputer", on: desktop) {
                    tab.siteOptions.setDesktop(!desktop, for: tab.url)
                    tab.reloadFromOrigin()
                }
                ZoomControl(tab: tab)
            }
            GridRow {
                blocking("Adblock", symbol: "shield", .ads, enabled: browser.settings.blockAds, tab)
                blocking("Block Trackers", symbol: "eyeglasses", .trackers, enabled: browser.settings.blockTrackers, tab)
            }
        }
    }

    /// On or off for this site. With it off in Settings there's nothing to choose.
    @ViewBuilder
    private func blocking(_ title: String, symbol: String, _ kind: SiteOptions.Blocking, enabled: Bool, _ tab: WebTab) -> some View {
        let on = enabled && tab.siteOptions.blocks(kind, on: tab.url)
        OptionSwitch(title: title, symbol: symbol, on: on, hint: enabled ? nil : "Off in Settings", action: enabled ? {
            tab.siteOptions.setBlocks(kind, !on, for: tab.url)
            tab.loadedWebView?.reload()
        } : nil)
    }
}

extension View {
    /// The menu's buttons: a faint fill, no edge.
    func menuControl(in shape: some Shape) -> some View {
        background(Color.primary.opacity(0.1), in: shape).contentShape(shape)
    }
}

let controlShape = RoundedRectangle(cornerRadius: 18, style: .continuous)

/// Back, forward, the page, copy its link, reload. Tapping the page's address turns the menu into the
/// search panel, with the address in it to edit or replace.
struct NavigationRow: View {
    @Environment(Browser.self) private var browser
    /// Counts the copies: each shows a tick for a moment.
    @State private var copies = 0
    @State private var justCopied = false

    var body: some View {
        HStack(spacing: 0) {
            if let tab = browser.selectedTab {
                roundButton("chevron.left", label: "Back", enabled: tab.canGoBack) { tab.loadedWebView?.goBack() }
                roundButton("chevron.right", label: "Forward", enabled: tab.canGoForward) { tab.loadedWebView?.goForward() }
                HStack(spacing: 0) {
                    lock(tab)
                    Button {
                        Haptics.tap()
                        browser.editAddress()
                    } label: { pageLabel(tab) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Address, \(tab.url?.absoluteString ?? "")")
                        .accessibilityHint("Edit")
                }
                .frame(maxWidth: .infinity)
                roundButton(justCopied ? "checkmark" : "link", label: "Copy Link", enabled: tab.url != nil,
                            haptic: Haptics.success) {
                    UIPasteboard.general.url = tab.url
                    copies += 1
                }
                .contentTransition(.symbolEffect(.replace))
                roundButton(tab.isLoading ? "xmark" : "arrow.clockwise", label: tab.isLoading ? "Stop" : "Reload", enabled: true) {
                    tab.reloadOrStop()
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: SearchField.height)
        .task(id: copies) {
            guard copies > 0 else { return }
            justCopied = true
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { justCopied = false }
        }
    }

    /// The search on a results page, the site anywhere else.
    private func pageLabel(_ tab: WebTab) -> some View {
        Text(tab.url.map { SuggestionList.searchQuery(in: $0) ?? ExtensionManager.shared.owner(of: $0) } ?? tab.displayTitle)
            .font(.system(size: 16, weight: .medium))
            .lineLimit(1)
            .frame(minHeight: 44)
            .padding(.trailing, 10)
            .contentShape(Rectangle())
    }

    /// Opens what there is to know about the site (`SiteInfo`).
    @ViewBuilder
    private func lock(_ tab: WebTab) -> some View {
        if let url = tab.url, url.scheme?.hasPrefix("http") == true {
            Button {
                Haptics.tap()
                browser.closePanel()
                browser.siteInfoTab = tab
            } label: {
                Image(systemName: tab.isSecure ? "lock.fill" : "lock.open.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tab.isSecure ? AnyShapeStyle(PanelInk.icon) : AnyShapeStyle(.orange))
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScale())
            .accessibilityLabel(tab.isSecure ? "Secure. Site information" : "Not secure. Site information")
        }
    }

    private func roundButton(_ symbol: String, label: String, enabled: Bool,
                             haptic: @escaping @MainActor () -> Void = Haptics.tap, action: @escaping () -> Void) -> some View {
        Button {
            haptic()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 42, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(PressScale())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.3)
        .accessibilityLabel(label)
    }
}

/// A square button with its name under it. Without an action it's a feature still to come: dimmed.
private struct ActionTile: View {
    let title: String
    let symbol: String
    var on = false
    var action: (() -> Void)?

    var body: some View {
        Button {
            Haptics.tap()
            action?()
        } label: {
            TileLabel(title: title, symbol: symbol, on: on)
        }
        .buttonStyle(PressScale())
        .modifier(ComingSoon(active: action == nil))
    }
}

/// Keeps the page: pinned in this space, or a favourite in all of the profile's; or on a phone among its own pins, which are
/// apart from the spaces'. Its tab can go to another space too.
private struct PinTile: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab

    var body: some View {
        let place = browser.place(of: tab.savedID)
        Menu {
            if browser.pinPlace(of: tab) == .own {
                if place == nil {
                    Button("Pin on This iPhone", systemImage: "pin") { save(in: .own) }
                    Menu("Keep in \(browser.space.name)", systemImage: browser.space.icon) { spaceChoices(place) }
                }
            } else {
                spaceChoices(place)
            }
            if browser.bookmark(of: tab) != nil {
                Button("Edit Bookmark…", systemImage: "bookmark.fill") {
                    browser.closePanel()
                    browser.editBookmark(of: tab)
                }
            } else {
                Button("Add Bookmark", systemImage: "bookmark") {
                    Haptics.success()
                    browser.closePanel()
                    browser.addBookmark(of: tab)
                }
            }
            if let place, let id = tab.savedID {
                Button(place == .favourites ? "Remove from Favourites" : "Unpin", systemImage: place == .favourites ? "star.slash" : "pin.slash") {
                    Haptics.thud()
                    browser.unsave(id)
                }
            }
            MoveTabItems(tab: tab)
        } label: {
            switch place {
            case .pinned, .own: TileLabel(title: "Pinned", symbol: "pin.fill")
            case .favourites: TileLabel(title: "Favourite", symbol: "star.fill")
            case nil: TileLabel(title: "Pin", symbol: "pin")
            }
        }
        .buttonStyle(PressScale())
        // Keeping it would leave a trace of it.
        .disabled(tab.isPrivate)
        .opacity(tab.isPrivate ? 0.35 : 1)
    }

    @ViewBuilder
    private func spaceChoices(_ place: SavedPlace?) -> some View {
        if place != .pinned {
            Button("Pin to \(browser.space.name)", systemImage: "pin") { save(in: .pinned) }
        }
        if place != .favourites {
            Button("Add to Favourites", systemImage: "star") { save(in: .favourites) }
        }
    }

    private func save(in place: SavedPlace) {
        Haptics.success()
        browser.save(tab, in: place)
    }
}

private struct TileLabel: View {
    let title: String
    let symbol: String
    var on = false

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
                .frame(maxWidth: .infinity)
                .frame(height: 62)
                .menuControl(in: controlShape)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(PanelInk.icon)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .contentShape(Rectangle())
    }
}

/// A choice for this site, on or off, ticked in a circle; the whole of it takes the tap. Without an
/// action it's a feature still to come: dimmed.
private struct OptionSwitch: View {
    let title: String
    let symbol: String
    var on = false
    var hint: String?
    var action: (() -> Void)?

    var body: some View {
        Button {
            Haptics.select()
            action?()
        } label: {
            HStack(spacing: 5) {
                // On a narrow screen the name matters more than the icon.
                ViewThatFits(in: .horizontal) {
                    withIcon(textSize: 14)
                    withIcon(textSize: 13)
                    name(size: 14).minimumScaleFactor(0.65)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 21))
                    .foregroundStyle(on ? AnyShapeStyle(.primary) : AnyShapeStyle(PanelInk.typed))
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 10)
            .frame(height: 50)
            .menuControl(in: controlShape)
        }
        .buttonStyle(PressScale(scale: 0.97))
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(on ? "On" : "Off")
        .modifier(ComingSoon(active: action == nil, hint: hint ?? "Coming soon"))
    }

    private func withIcon(textSize: CGFloat) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 22)
            name(size: textSize)
        }
    }

    private func name(size: CGFloat) -> some View {
        Text(title)
            .font(.system(size: size, weight: .medium))
            .lineLimit(1)
    }
}

private struct ComingSoon: ViewModifier {
    let active: Bool
    var hint = "Coming soon"

    func body(content: Content) -> some View {
        content
            .disabled(active)
            .opacity(active ? 0.35 : 1)
            .accessibilityHint(active ? hint : "")
    }
}

/// This site's zoom, a step at a time (remembered per site). Tapping the percentage asks for one, holding it goes back to what sites start at.
private struct ZoomControl: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab
    @State private var pressed = false

    var body: some View {
        HStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                    percent
                }
                percent.minimumScaleFactor(0.65)
            }
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .scaleEffect(pressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.18), value: pressed)
            // Not a button: that would also take the tap when a hold ends.
            .onTapGesture { enter() }
            .onLongPressGesture { reset() } onPressingChanged: { pressed = $0 }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Zoom")
            .accessibilityValue(zoom.formatted(Self.format))
            .accessibilityHint("Enter a percentage")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { enter() }
            .accessibilityAction(named: "Reset Zoom") { reset() }
            Divider().frame(height: 24)
            step("minus", zoomIn: false)
            Divider().frame(height: 24)
            step("plus", zoomIn: true)
        }
        .frame(height: 50)
        .menuControl(in: controlShape)
    }

    private var percent: some View {
        Text(zoom, format: Self.format)
            .monospacedDigit()
            .lineLimit(1)
    }

    private static let format = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
    private var zoom: Double { tab.siteOptions.zoom(for: tab.url) }

    private func reset() {
        Haptics.thud()
        tab.siteOptions.resetZoom(for: tab.url)
        tab.applyZoom()
    }

    private func enter() {
        Haptics.tap()
        browser.closePanel()
        let tab = tab, url = tab.url, steps = SiteOptions.zoomSteps
        Task {
            let result = await PromptPresenter.ask(Prompt(
                symbol: "magnifyingglass", title: "Zoom", message: "From \(steps.first!.formatted(Self.format)) to \(steps.last!.formatted(Self.format)), for every page of this site.",
                confirmTitle: "Set", fields: [Prompt.Field(placeholder: zoom.formatted(Self.format), keyboard: .numberPad)]))
            guard result.confirmed, let value = result.fields.first.flatMap(SiteOptions.typedZoom) else { return }
            tab.siteOptions.setZoom(value, for: url)
            tab.applyZoom()
        }
    }

    private func step(_ symbol: String, zoomIn: Bool) -> some View {
        Button {
            Haptics.select()
            _ = tab.siteOptions.stepZoom(for: tab.url, in: zoomIn)
            tab.applyZoom()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 42, height: 50)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(zoomIn ? "Zoom In" : "Zoom Out")
    }
}
