import AppKit
import SwiftUI

/// The page menu that hangs off the address bar, as in Arc and Zen: quick actions for the page
/// (screenshot, share, reader mode, picture in picture), the extensions that aren't pinned to the
/// sidebar, and the site's zoom and connection.
struct PageMenu: View {
    @Environment(BrowserState.self) private var state
    @Environment(ExtensionManager.self) private var extensions

    /// What the menu holds. The vertical layout has it all off the address bar; the horizontal
    /// one keeps only the extensions there and puts the rest in the toolbar's ⋯ menu.
    enum Kind { case full, extensions, toolbar }
    var kind: Kind = .full

    enum Page { case main, screenshot, site }
    @State private var page: Page = .main
    /// The tile tip being shown: `.help` tooltips never show in a popover.
    @State private var tip = PageMenuTip()

    /// Wider as the toolbar's menu, so its rows ("New Incognito Window  ⇧⌘N") fit.
    private var width: CGFloat { kind == .toolbar ? 268 : 248 }
    /// The page the menu opens on next (tests open it straight on the screenshot options).
    static var openOn: Page = .main

    var body: some View {
        ZStack(alignment: .top) {
            switch page {
            case .main:
                main
                    .transition(.asymmetric(insertion: .move(edge: .leading), removal: .move(edge: .leading)).combined(with: .opacity))
            case .screenshot:
                ScreenshotOptions(back: { withAnimation(Motion.snappy) { page = .main } }, pick: capture)
                    .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .trailing)).combined(with: .opacity))
            case .site:
                SiteSettingsPanel(back: { withAnimation(Motion.snappy) { page = .main } })
                    .transition(.asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .trailing)).combined(with: .opacity))
            }
        }
        .padding(12)
        .frame(width: width)
        .clipped()
        .onChange(of: page) { tip.clear() }
        .onAppear {
            page = Self.openOn
            Self.openOn = .main
        }
    }

    // MARK: Main page

    private var main: some View {
        let tab = state.selectedTab
        let canCapture = tab?.isAwake == true && tab?.webView != nil && tab?.pdf == nil
        let tileWidth = ((width - 24) - 6 * 3) / 4
        return VStack(alignment: .leading, spacing: 14) {
            if kind != .extensions {
                pageActions(tab: tab, canCapture: canCapture, tileWidth: tileWidth)
            }

            if kind != .toolbar, !state.isPrivate || extensions.hasIncognitoExtensions {
                PageMenuExtensions(tileWidth: (width - 24 - 6 * 5) / 6, anchor: kind == .extensions ? Self.extensionsAnchor : Self.anchor, close: closeThen)
            }

            if kind != .extensions {
                PageMenuFooter(tab: tab, openSite: { withAnimation(Motion.snappy) { page = .site } })
            }

            if kind == .toolbar {
                ToolbarMenuRows(close: closeThen)
            }
        }
        .coordinateSpace(.named(PageMenuTip.space))
        .overlay { PageMenuTipBubble(tip: tip) }
        .environment(tip)
    }

    private func pageActions(tab: Tab?, canCapture: Bool, tileWidth: CGFloat) -> some View {
        let columns = Array(repeating: GridItem(.fixed(tileWidth), spacing: 6), count: 4)
        let tileHeight: CGFloat = 36
        return LazyVGrid(columns: columns, spacing: 6) {
            PageMenuTile(width: tileWidth, height: tileHeight, symbol: "camera", help: MenuShortcuts.help("Screenshot", #selector(AppDelegate.takeScreenshot(_:))), disabled: !canCapture) {
                withAnimation(Motion.snappy) { page = .screenshot }
            }
            let reading = tab?.reader != nil
            PageMenuTile(
                width: tileWidth, height: tileHeight,
                symbol: reading ? "doc.plaintext.fill" : "doc.plaintext",
                help: MenuShortcuts.help(reading ? "Exit Reader Mode" : "Reader Mode", #selector(AppDelegate.toggleReader(_:))),
                disabled: !reading && tab?.canUseReader != true,
                active: reading
            ) {
                closeThen { tab?.toggleReader() }
            }
            let translated = tab?.translation != nil
            PageMenuTile(
                width: tileWidth, height: tileHeight,
                symbol: "translate",
                help: translated ? "Show Original" : "Translate to \(PageTranslation.name(of: PageTranslation.preferredTarget))",
                disabled: !(tab?.isAwake ?? false) || tab?.pdf != nil || tab?.url == nil,
                active: translated
            ) {
                closeThen { tab?.toggleTranslation() }
            }
            let assistantOpen = tab?.pageAssistant != nil
            PageMenuTile(
                width: tileWidth, height: tileHeight,
                symbol: "text.line.2.summary",
                help: assistantOpen ? "Close Page Summary" : "Summarize & Ask About This Page",
                disabled: !(tab?.isAwake ?? false) || tab?.pdf != nil || tab?.url == nil,
                active: assistantOpen
            ) {
                closeThen {
                    if tab?.pageAssistant != nil { tab?.closePageAssistant() } else { tab?.openPageAssistant() }
                }
            }
            if AppSettings.shared.privacy.blockAds {
                let host = tab?.url?.host
                let allowed = ContentBlocker.shared.isAllowed(host: host)
                PageMenuTile(
                    width: tileWidth, height: tileHeight,
                    symbol: allowed ? "shield.slash" : "shield.lefthalf.filled",
                    help: allowed ? "Block Ads on This Site" : "Allow Ads on This Site",
                    disabled: host == nil || tab?.pdf != nil
                ) {
                    closeThen {
                        guard let host else { return }
                        ContentBlocker.shared.toggleAllowed(host: host, reloading: tab)
                        state.show(Toast(symbol: allowed ? "shield.lefthalf.filled" : "shield.slash",
                                         text: allowed ? "Blocking ads on \(host)" : "Allowing ads on \(host)"))
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if let tab, !allowed { BlockedCountBadge(tab: tab) }
                }
            }
            PageMenuTile(
                width: tileWidth, height: tileHeight,
                symbol: "dot.circle.and.pointer.arrow",
                help: "Zap Element on This Site",
                disabled: !(tab?.isAwake ?? false) || tab?.pdf != nil || tab?.url?.host == nil
            ) {
                closeThen {
                    if let tab { SiteMods.shared.startZapper(in: tab) }
                }
            }
            PageMenuTile(
                width: tileWidth, height: tileHeight,
                symbol: tab?.isInPictureInPicture == true ? "pip.exit" : "pip.enter",
                help: tab?.isInPictureInPicture == true ? "Exit Picture in Picture" : "Picture in Picture",
                disabled: !(tab?.isAwake ?? false)
            ) {
                closeThen {
                    tab?.togglePictureInPicture { outcome in
                        if outcome == .none { state.show(Toast(symbol: "pip", text: "No video to play in Picture in Picture")) }
                    }
                }
            }
            PageMenuTile(
                width: tileWidth, height: tileHeight,
                symbol: "square.and.arrow.up",
                help: "Share Page",
                disabled: tab?.url == nil
            ) {
                closeThen { state.shareCurrentPage() }
            }
        }
    }

    // MARK: Actions

    /// Closes the menu, then runs `action` once the popover is gone (so whatever it opens —
    /// a share sheet, an extension's popup, the area picker — isn't fighting the popover).
    private func closeThen(_ action: @escaping () -> Void) {
        state.pageMenuVisible = false
        state.toolbarMenuVisible = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: action)
    }

    private func capture(_ mode: ScreenshotMode) {
        closeThen { Screenshotter.start(mode, in: state) }
    }

    /// The anchor popups opened from the menu hang off: the address bar it came from.
    static weak var anchor: NSView?
    /// The horizontal toolbar's extensions button, which extension popups opened from its menu
    /// hang off instead.
    static weak var extensionsAnchor: NSView?

}

/// How many requests the blocker stopped on the page, on the shield's corner. It reads the count
/// itself, so only it changes as the count goes up.
private struct BlockedCountBadge: View {
    @Environment(\.accent) private var accent
    let tab: Tab

    var body: some View {
        let count = tab.blockedRequests
        if count > 0 {
            Text(count > 999 ? "999+" : "\(count)")
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 16, minHeight: 15)
                .background(Capsule().fill(accent))
                .offset(x: 4, y: -5)
                .help(count == 1 ? "1 request blocked on this page" : "\(count) requests blocked on this page")
                .accessibilityLabel(count == 1 ? "1 request blocked" : "\(count) requests blocked")
        }
    }
}

/// An action tile in the menu's top grid.
private struct PageMenuTile: View {
    @Environment(\.accent) private var accent
    let width: CGFloat
    let height: CGFloat
    let symbol: String
    let help: String
    var disabled = false
    /// What it turns on is on (reader mode): lit in the accent colour.
    var active = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.primary.opacity(disabled ? 0.28 : 0.88))
                .frame(width: width, height: height)
                .background(
                    shape.fill(active
                        ? AnyShapeStyle(accent.opacity(hovering ? 0.34 : 0.26))
                        : AnyShapeStyle(.primary.opacity(hovering && !disabled ? 0.15 : 0.08)))
                )
                .overlay(shape.strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
                .contentShape(shape)
        }
        .buttonStyle(SquishButtonStyle(scale: 0.94))
        .disabled(disabled)
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .pageMenuTip(help)
        .accessibilityLabel(Text(IconButton.accessibleName(help: help, symbol: symbol)))
    }
}

// MARK: - Extensions

private struct PageMenuExtensions: View {
    @Environment(BrowserState.self) private var state
    @Environment(ExtensionManager.self) private var extensions
    let tileWidth: CGFloat
    /// What an extension's popup hangs off.
    weak var anchor: NSView?
    let close: (@escaping () -> Void) -> Void

    /// Six square tiles to a row.
    private var columns: [GridItem] { Array(repeating: GridItem(.fixed(tileWidth), spacing: 6), count: 6) }

    var body: some View {
        let _ = extensions.revision
        let _ = SidePanelManager.shared.revision
        let unpinned = extensions.actions(for: state.selectedTab).filter { !$0.pinned }
        VStack(alignment: .leading, spacing: 8) {
            PageMenuHeading("Extensions")
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(unpinned) { action in
                    PageMenuExtensionTile(action: action, size: tileWidth) {
                        close { [anchor] in extensions.performAction(id: action.id, anchoredTo: anchor) }
                    }
                }
                PageMenuAddTile(size: tileWidth) {
                    close { AppDelegate.shared?.showSettings(tab: .extensions) }
                }
            }
        }
    }
}

private struct PageMenuHeading: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.primary.opacity(0.55))
            .padding(.leading, 2)
    }
}

private struct PageMenuExtensionTile: View {
    @Environment(ExtensionManager.self) private var extensions
    @Environment(\.accent) private var accent
    let action: ExtensionActionInfo
    let size: CGFloat
    let perform: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: perform) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let icon = action.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "puzzlepiece.extension.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.primary.opacity(0.7))
                    }
                }
                .opacity(action.enabled ? 1 : 0.4)
                .frame(width: size, height: size)

                if !action.badge.isEmpty {
                    Text(action.badge)
                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                        .foregroundStyle(action.badgeTextColor.map { Color(nsColor: $0) } ?? .white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(action.badgeColor.map { Color(nsColor: $0) } ?? .red))
                        .offset(x: 3, y: -3)
                }
            }
            .background(
                shape.fill(action.panelOpen
                    ? AnyShapeStyle(accent.opacity(hovering ? 0.34 : 0.26))
                    : AnyShapeStyle(.primary.opacity(hovering ? 0.15 : 0.08)))
            )
            .overlay(shape.strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
            .overlay(alignment: .bottom) { if action.panelWorking { PanelWorkingDot() } }
            .contentShape(shape)
        }
        .buttonStyle(SquishButtonStyle(scale: 0.94))
        .overlay(alignment: .topLeading) {
            if hovering {
                // Pin it back to the sidebar.
                Button {
                    withAnimation(Motion.snappy) { extensions.setPinned(true, id: action.id) }
                } label: {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.8))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(.regularMaterial))
                        .overlay(Circle().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
                        .contentShape(Circle())
                }
                .buttonStyle(SquishButtonStyle())
                .help("Pin to Sidebar")
                .offset(x: -6, y: -6)
                .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .pageMenuTip(action.name)
        .accessibilityLabel(action.name)
        .contextMenu {
            Button("Pin to Sidebar") { extensions.setPinned(true, id: action.id) }
            if action.hasPanel {
                Button(action.panelOpen ? "Close Side Panel" : "Open Side Panel") { SidePanelManager.shared.toggle(action.id) }
                if SidePanelManager.shared.page(of: action.id) != nil, SidePanelManager.shared.keepsWorking(action.id) {
                    Button("Quit Side Panel") { SidePanelManager.shared.quit(action.id) }
                }
            }
            if extensions.hasOptions(id: action.id) {
                Button("Options…") { extensions.openOptions(id: action.id) }
            }
            Divider()
            Button("Manage Extensions…") { AppDelegate.shared?.showSettings(tab: .extensions) }
        }
    }
}

private struct PageMenuAddTile: View {
    let size: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary.opacity(hovering ? 0.85 : 0.6))
                .frame(width: size, height: size)
                .background(shape.fill(.primary.opacity(hovering ? 0.15 : 0.08)))
                .overlay(shape.strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
                .contentShape(shape)
        }
        .buttonStyle(SquishButtonStyle(scale: 0.94))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .pageMenuTip("Add Extensions…")
        .accessibilityLabel("Add Extensions…")
    }
}

// MARK: - Toolbar menu

/// What the toolbar's ⋯ menu always had, under the page actions.
private struct ToolbarMenuRows: View {
    @Environment(BrowserState.self) private var state
    let close: (@escaping () -> Void) -> Void

    var body: some View {
        VStack(spacing: 2) {
            StripMenuDivider()
                .padding(.top, -6)
            StripMenuRow(title: "New Tab", symbol: "plus", shortcut: MenuShortcuts.keys(#selector(AppDelegate.newTab(_:)))) {
                close { state.openNewTab() }
            }
            StripMenuRow(title: "New Window", symbol: "macwindow.badge.plus", shortcut: MenuShortcuts.keys(#selector(AppDelegate.newWindow(_:)))) {
                close { AppDelegate.shared?.newWindow(nil) }
            }
            StripMenuRow(title: "New Incognito Window", symbol: "eyeglasses", shortcut: MenuShortcuts.keys(#selector(AppDelegate.newIncognitoWindow(_:)))) {
                close { AppDelegate.shared?.openIncognitoWindow() }
            }
            if !state.isPrivate {
                StripMenuRow(title: "New Space", symbol: "square.stack", shortcut: MenuShortcuts.keys(#selector(AppDelegate.newSpace(_:)))) {
                    close { state.addSpace() }
                }
                StripMenuRow(title: "New Folder", symbol: "folder.badge.plus", shortcut: MenuShortcuts.keys(#selector(AppDelegate.newFolder(_:)))) {
                    close { state.addFolder() }
                }
            }
            StripMenuDivider()
            if !state.isPrivate {
                StripMenuRow(title: "Extensions…", symbol: "puzzlepiece.extension") {
                    close { AppDelegate.shared?.showSettings(tab: .extensions) }
                }
            }
            StripMenuRow(title: "Settings…", symbol: "gearshape", shortcut: MenuShortcuts.keys(#selector(AppDelegate.showSettingsWindow(_:)))) {
                close { AppDelegate.shared?.showSettings() }
            }
        }
        .padding(.horizontal, -6)
        .padding(.bottom, -6)
    }
}

// MARK: - Footer

/// The connection (which opens the site's settings and permissions) and the page's zoom.
private struct PageMenuFooter: View {
    let tab: Tab?
    let openSite: () -> Void
    /// `Tab.pageZoom` isn't observed, so the label keeps its own copy.
    @State private var zoom: CGFloat = 1
    @State private var hoveringSite = false

    var body: some View {
        let insecure = tab?.isNotSecure == true
        let web = tab?.url.map { $0.scheme == "http" || $0.scheme == "https" } ?? false
        let hasSite = SiteSettings.key(for: tab?.url) != nil
        HStack(spacing: 8) {
            Button(action: openSite) {
                HStack(spacing: 6) {
                    Image(systemName: insecure ? "lock.open.fill" : (web ? "lock.fill" : "info.circle"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(insecure ? Color(red: 0.93, green: 0.36, blue: 0.30) : .primary.opacity(0.7))
                    Text(insecure ? "Not Secure" : (web ? "Secure" : "Tuff Page"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.85))
                    if hasSite {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.primary.opacity(0.4))
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.primary.opacity(hoveringSite && hasSite ? 0.14 : 0.08)))
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(SquishButtonStyle(scale: 0.97))
            .disabled(!hasSite)
            .onHover { hoveringSite = $0 }
            .animation(Motion.quick, value: hoveringSite)
            .help(hasSite
                  ? (insecure ? "Your connection to this site isn’t encrypted. Site settings and permissions" : "Your connection to this site is encrypted. Site settings and permissions")
                  : "")

            Spacer(minLength: 0)

            if tab?.pdf == nil, tab?.webView != nil {
                HStack(spacing: 0) {
                    ZoomStep(symbol: "minus", help: MenuShortcuts.help("Zoom Out", #selector(AppDelegate.zoomOut(_:)))) { change { AppDelegate.shared?.zoomOut(nil) } }
                    Button {
                        change { AppDelegate.shared?.zoomReset(nil) }
                    } label: {
                        Text("\(Int((zoom * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary.opacity(0.8))
                            .frame(minWidth: 40)
                            .contentTransition(.numericText())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(MenuShortcuts.help("Actual Size", #selector(AppDelegate.zoomReset(_:))))
                    ZoomStep(symbol: "plus", help: MenuShortcuts.help("Zoom In", #selector(AppDelegate.zoomIn(_:)))) { change { AppDelegate.shared?.zoomIn(nil) } }
                }
                .padding(.horizontal, 3)
                .frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.primary.opacity(0.08)))
            }
        }
        .onAppear { zoom = tab?.pageZoom ?? 1 }
    }

    private func change(_ action: () -> Void) {
        action()
        withAnimation(Motion.quick) { zoom = tab?.pageZoom ?? 1 }
    }
}

private struct ZoomStep: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.primary.opacity(hovering ? 0.9 : 0.6))
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.primary.opacity(hovering ? 0.1 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
        .help(help)
    }
}

// MARK: - Screenshot options

private struct ScreenshotOptions: View {
    let back: () -> Void
    let pick: (ScreenshotMode) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                IconButton(symbol: "chevron.left", size: 11, weight: .bold, side: 24, help: "Back", action: back)
                Text("Screenshot")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
            }
            .padding(.leading, -4)

            VStack(spacing: 6) {
                ScreenshotOptionRow(mode: .area, pick: pick)
                ScreenshotOptionRow(mode: .visible, pick: pick)
                ScreenshotOptionRow(mode: .fullPage, pick: pick)
            }

            Text("Annotate, then copy it or save it to Downloads.")
                .font(.system(size: 11))
                .foregroundStyle(.primary.opacity(0.45))
                .padding(.leading, 2)
        }
    }
}

private struct ScreenshotOptionRow: View {
    @Environment(\.accent) private var accent
    let mode: ScreenshotMode
    let pick: (ScreenshotMode) -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button { pick(mode) } label: {
            HStack(spacing: 12) {
                ScreenshotModeGlyph(mode: mode, highlight: hovering ? accent : .primary.opacity(0.6))
                    .frame(width: 40, height: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(mode.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.92))
                    Text(mode.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary.opacity(0.5))
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.primary.opacity(hovering ? 0.6 : 0.25))
            }
            .padding(.horizontal, 10)
            .frame(height: 52)
            .background(shape.fill(.primary.opacity(hovering ? 0.14 : 0.07)))
            .overlay(shape.strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
            .contentShape(shape)
        }
        .buttonStyle(SquishButtonStyle(scale: 0.97))
        .onHover { hovering = $0 }
        .animation(Motion.quick, value: hovering)
    }
}

/// A little drawing of what each mode captures: a browser window with the captured part lit.
struct ScreenshotModeGlyph: View {
    let mode: ScreenshotMode
    let highlight: Color

    var body: some View {
        let frame = RoundedRectangle(cornerRadius: 5, style: .continuous)
        ZStack {
            frame.fill(.primary.opacity(0.06))
            frame.strokeBorder(.primary.opacity(0.35), lineWidth: 1.2)
            switch mode {
            case .area:
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .strokeBorder(highlight, style: StrokeStyle(lineWidth: 1.4, dash: [2.5, 2]))
                    .background(RoundedRectangle(cornerRadius: 2).fill(highlight.opacity(0.18)))
                    .frame(width: 20, height: 13)
                    .offset(x: 3, y: 2)
            case .visible:
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(highlight.opacity(0.3))
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(highlight, lineWidth: 1.4))
                    .padding(4)
            case .fullPage:
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(highlight.opacity(0.3))
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(highlight, lineWidth: 1.4))
                    .frame(width: 22)
                    .padding(.vertical, -5)
                    .mask(Rectangle().padding(.vertical, -8))
                Image(systemName: "arrow.up.and.down")
                    .font(.system(size: 8, weight: .heavy))
                    .foregroundStyle(highlight)
            }
        }
        .animation(Motion.quick, value: highlight)
    }
}

// MARK: - Tips

/// What a tile in the menu does, shown in a small bubble beside it while the pointer rests on it.
/// SwiftUI's `.help` tooltips don't show inside a popover, so the menu draws its own. The first
/// waits a moment, as a tooltip does; moving on to the next tile switches straight over.
@MainActor @Observable
final class PageMenuTip {
    nonisolated static let space = "pageMenu"

    private(set) var text: String?
    /// The tile's frame in the menu's coordinate space.
    private(set) var anchor: CGRect = .zero

    @ObservationIgnored private var owner: UUID?
    @ObservationIgnored private var pending: DispatchWorkItem?

    func hover(_ inside: Bool, id: UUID, text: String, frame: CGRect) {
        pending?.cancel()
        pending = nil
        if inside {
            owner = id
            if self.text != nil {
                show(text, at: frame)
            } else {
                schedule(after: 0.45) { [weak self] in self?.show(text, at: frame) }
            }
        } else if owner == id {
            owner = nil
            // A short grace, so crossing the gap to the next tile doesn't start the wait again.
            schedule(after: 0.12) { [weak self] in self?.clear() }
        }
    }

    func clear() {
        pending?.cancel()
        pending = nil
        owner = nil
        if text != nil { withAnimation(.easeOut(duration: 0.1)) { text = nil } }
    }

    private func show(_ text: String, at frame: CGRect) {
        anchor = frame
        if self.text == nil {
            withAnimation(.easeOut(duration: 0.12)) { self.text = text }
        } else {
            self.text = text
        }
    }

    #if DEBUG
    /// The open menu's tips and their tiles, in order, for `pagemenutip` in a debug script.
    static weak var live: PageMenuTip?
    @ObservationIgnored var tiles: [UUID: (text: String, frame: CGRect)] = [:]

    func debugShow(_ index: Int) -> String? {
        let sorted = tiles.values.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
        guard sorted.indices.contains(index) else { return nil }
        show(sorted[index].text, at: sorted[index].frame)
        return sorted[index].text
    }
    #endif

    private func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
        let item = DispatchWorkItem(block: work)
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

private struct PageMenuTipModifier: ViewModifier {
    @Environment(PageMenuTip.self) private var tip: PageMenuTip?
    let text: String
    @State private var id = UUID()
    @State private var frame: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PageMenuTip.space)) } action: {
                frame = $0
                #if DEBUG
                tip?.tiles[id] = (text, $0)
                PageMenuTip.live = tip
                #endif
            }
            .onHover { tip?.hover($0, id: id, text: text, frame: frame) }
            .onDisappear { tip?.hover(false, id: id, text: text, frame: frame) }
    }
}

private extension View {
    func pageMenuTip(_ text: String) -> some View { modifier(PageMenuTipModifier(text: text)) }
}

/// The bubble, under its tile, or over it where there's no room below. Kept inside the menu,
/// which a popover clips to.
private struct PageMenuTipBubble: View {
    let tip: PageMenuTip

    var body: some View {
        TipPlacement(anchor: tip.anchor) {
            if let text = tip.text {
                let parts = text.components(separatedBy: "  ")
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                HStack(spacing: 6) {
                    Text(parts[0])
                        .foregroundStyle(.primary)
                    if parts.count > 1 {
                        Text(parts.dropFirst().joined(separator: " ").trimmed)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(shape.fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(shape.strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
                .modifier(CardShadow(cornerRadius: 6, opacity: 0.18, radius: 4, y: 1))
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Puts its one subview just below `anchor` (above it when that would run out of the menu),
/// centred on it but kept within the menu's width.
private struct TipPlacement: Layout {
    var anchor: CGRect
    /// How far the bubble may reach into the menu's padding.
    private let margin: CGFloat = 8
    private let gap: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let fitsBelow = anchor.maxY + gap + size.height <= bounds.height + margin
            let y = fitsBelow ? anchor.maxY + gap : anchor.minY - gap - size.height
            let x = min(max(anchor.midX - size.width / 2, -margin), bounds.width + margin - size.width)
            subview.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(size))
        }
    }
}
